import Flutter
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

private enum BeamSourceError: String, Error {
  case reauthorizeFolder, photoPermission, cloudOnly, compoundAsset, iosVersion, unavailable
}

final class BeamFileSources: NSObject, UIDocumentPickerDelegate {
  private enum DocumentSelection {
    case folder(replacingID: String?)
    case files
  }

  private let worker = DispatchQueue(label: "beam.ios.file-sources", qos: .userInitiated)
  private let bookmarkKey = "beam.authorized-folders"
  private let fileManager = FileManager.default
  private var pendingPicker: FlutterResult?
  private var documentSelection: DocumentSelection?
  private var sessionFolders: [String: URL] = [:]
  /// Folders whose security-scoped access is kept open while Beam receives
  /// files into them (writing happens on background isolates in Rust/Dart).
  private var activeReceiveScopes: [URL] = []
  /// Maps filesystem destination path -> bookmark root id so access can be
  /// restored when receiving later without re-picking.
  private let receivePathsKey = "beam.receive-folder-paths"

  deinit {
    for url in activeReceiveScopes { url.stopAccessingSecurityScopedResource() }
  }

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "beam-ios-file-source", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let id = call.arguments as? String
    switch call.method {
    case "pickFolder": presentDocumentPicker(.folder(replacingID: id), result: result)
    case "pickDocuments": presentDocumentPicker(.files, result: result)
    case "listDocuments": run(result) { try self.listDocuments(id) }
    case "activateReceiveFolder":
      run(result) {
        guard let value = id else { throw BeamSourceError.unavailable }
        return try self.activateReceiveFolder(value)
      }
    case "stageDocument":
      run(result) {
        guard let id = id else { throw BeamSourceError.unavailable }
        return try self.withFolder(id) { url in try self.stageDocument(url) }
      }
    case "authorizePhotos": authorizePhotos(result)
    case "photoAuthorizationStatus": result(photoPermissionLabel(photoAuthorization))
    case "managePhotoAccess": managePhotoAccess(result)
    case "listPhotos": run(result) { try self.listPhotos() }
    case "photoThumbnail": worker.async { self.loadPhotoThumbnail(id, result: result) }
    case "stagePhoto":
      worker.async {
        guard let id = id, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
          self.finish(result, failure: BeamSourceError.unavailable)
          return
        }
        self.stagePhoto(asset, allowNetwork: false, multiple: false, result: result)
      }
    case "pickPhotos": presentPhotoPicker(result)
    default: result(FlutterMethodNotImplemented)
    }
  }

  private var presenter: UIViewController? {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .first { $0.activationState == .foregroundActive }
    var controller = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
    while let presented = controller?.presentedViewController {
      controller = presented
    }
    return controller
  }

  private func run(_ result: @escaping FlutterResult, operation: @escaping () throws -> Any?) {
    worker.async {
      do {
        self.finish(result, value: try operation())
      } catch {
        self.finish(result, failure: error)
      }
    }
  }

  private func finish(_ result: @escaping FlutterResult, value: Any? = nil, failure: Error? = nil) {
    DispatchQueue.main.async {
      if let failure = failure {
        let code = (failure as? BeamSourceError ?? .unavailable).rawValue
        result(FlutterError(code: code, message: nil, details: nil))
      } else {
        result(value)
      }
    }
  }

  private func presentDocumentPicker(_ selection: DocumentSelection, result: @escaping FlutterResult) {
    guard pendingPicker == nil, let presenter = presenter else {
      finish(result, failure: BeamSourceError.unavailable)
      return
    }
    let folder: Bool
    switch selection {
    case .folder: folder = true
    case .files: folder = false
    }
    let picker: UIDocumentPickerViewController
    if #available(iOS 14, *) {
      picker = UIDocumentPickerViewController(forOpeningContentTypes: folder ? [.folder] : [.data], asCopy: false)
    } else {
      picker = UIDocumentPickerViewController(documentTypes: [folder ? "public.folder" : "public.data"], in: .open)
    }
    pendingPicker = result
    documentSelection = selection
    picker.delegate = self
    picker.allowsMultipleSelection = !folder
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pendingPicker, let selection = documentSelection else { return }
    pendingPicker = nil
    documentSelection = nil
    run(result) {
      switch selection {
      case .folder(let replacingID):
        guard let folder = urls.first else { return nil }
        return try self.saveFolder(folder, replacingID: replacingID)
      case .files:
        var staged: [[String: Any]] = []
        for url in urls {
          do {
            staged.append(try self.withScope(url) { try self.stageDocument(url, allowCloud: true) })
          } catch {
            staged.append(["error": (error as? BeamSourceError ?? .unavailable).rawValue])
          }
        }
        return staged
      }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = pendingPicker
    pendingPicker = nil
    documentSelection = nil
    result?(nil)
  }

  private var bookmarks: [String: [String: Any]] {
    UserDefaults.standard.dictionary(forKey: bookmarkKey) as? [String: [String: Any]] ?? [:]
  }

  private func saveFolder(_ url: URL, replacingID: String?) throws -> [String: Any] {
    return try withScope(url) {
      var saved = bookmarks
      let replacement = replacingID?.split(separator: "/", maxSplits: 1).first.map(String.init)
      let existing = sessionFolders.first { $0.value == url }?.key
        ?? saved.first { (_, record) in (try? resolveBookmark(record)) == url }?.key
      let id = replacement.flatMap { saved[$0] != nil || sessionFolders[$0] != nil ? $0 : nil } ?? existing ?? UUID().uuidString
      let name = url.lastPathComponent
      if let bookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
        saved[id] = ["bookmark": bookmark, "name": name]
      } else {
        saved.removeValue(forKey: id)
      }
      // A provider may offer an in-place grant without a restorable bookmark.
      sessionFolders[id] = url
      UserDefaults.standard.set(saved, forKey: bookmarkKey)
      return ["id": id, "name": name, "isDirectory": true]
    }
  }

  private func resolveBookmark(_ record: [String: Any]) throws -> URL {
    guard let bookmark = record["bookmark"] as? Data else { throw BeamSourceError.reauthorizeFolder }
    var stale = false
    guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale), !stale else {
      throw BeamSourceError.reauthorizeFolder
    }
    return url
  }

  private func withScope<T>(_ url: URL, operation: () throws -> T) throws -> T {
    guard url.startAccessingSecurityScopedResource() else { throw BeamSourceError.reauthorizeFolder }
    defer { url.stopAccessingSecurityScopedResource() }
    return try operation()
  }

  private func resolveFolder(_ id: String, record: [String: Any]?) throws -> URL {
    if let url = sessionFolders[id] { return url }
    guard let record = record else { throw BeamSourceError.reauthorizeFolder }
    return try resolveBookmark(record)
  }

  private func withFolder<T>(_ id: String, operation: (URL) throws -> T) throws -> T {
    let components = id.components(separatedBy: "/")
    guard let rootID = components.first else { throw BeamSourceError.reauthorizeFolder }
    let root = try resolveFolder(rootID, record: bookmarks[rootID])
    return try withScope(root) {
      var url = root
      for component in components.dropFirst() {
        guard !component.isEmpty, component != ".", component != "..", !component.contains("\0") else {
          throw BeamSourceError.unavailable
        }
        url.appendPathComponent(component)
      }
      let resolvedRoot = root.resolvingSymlinksInPath().path
      let resolvedTarget = url.resolvingSymlinksInPath().path
      guard resolvedTarget == resolvedRoot || resolvedTarget.hasPrefix(resolvedRoot + "/") else {
        throw BeamSourceError.unavailable
      }
      return try operation(url)
    }
  }

  /// Accepts either a bookmarked folder id (or subfolder id `rootId/sub/...`) or a
  /// previously resolved destination path and returns a filesystem path usable
  /// as a receive destination while keeping security-scoped access open.
  private func activateReceiveFolder(_ value: String) throws -> String {
    let home = NSHomeDirectory()
    if value == home || value.hasPrefix(home + "/") {
      return value
    }
    let defaults = UserDefaults.standard
    var pathToRoot = defaults.dictionary(forKey: receivePathsKey) as? [String: String] ?? [:]
    let saved = bookmarks
    let rootId: String
    let suffix: String
    if let savedRoot = pathToRoot[value] {
      rootId = savedRoot
      suffix = ""
    } else if saved[value] != nil || sessionFolders[value] != nil {
      rootId = value
      suffix = ""
    } else {
      let parts = value.components(separatedBy: "/")
      guard let first = parts.first, !first.isEmpty, saved[first] != nil || sessionFolders[first] != nil else {
        throw BeamSourceError.reauthorizeFolder
      }
      rootId = first
      suffix = parts.dropFirst().joined(separator: "/")
    }

    let rootURL: URL
    if let url = sessionFolders[rootId] {
      rootURL = url
    } else if let record = saved[rootId] {
      rootURL = try resolveBookmark(record)
    } else {
      throw BeamSourceError.reauthorizeFolder
    }

    let isSandboxed = rootURL.path.hasPrefix(NSHomeDirectory() + "/") || rootURL.path == NSHomeDirectory()
    if !isSandboxed, !activeReceiveScopes.contains(where: { $0.path == rootURL.path }) {
      guard rootURL.startAccessingSecurityScopedResource() else { throw BeamSourceError.reauthorizeFolder }
      activeReceiveScopes.append(rootURL)
    }

    var target = rootURL
    if !suffix.isEmpty {
      for component in suffix.components(separatedBy: "/") where !component.isEmpty {
        guard component != ".", component != "..", !component.contains("\u{0}") else { throw BeamSourceError.unavailable }
        target = target.appendingPathComponent(component, isDirectory: true)
      }
      try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
    }
    pathToRoot[target.path] = rootId
    defaults.set(pathToRoot, forKey: receivePathsKey)
    return target.path
  }

  private func listDocuments(_ id: String?) throws -> [[String: Any]] {
    guard let id = id else {
      let saved = bookmarks
      return Set(saved.keys).union(sessionFolders.keys).map { id in
        let record = saved[id]
        let name = record?["name"] as? String ?? sessionFolders[id]?.lastPathComponent ?? id
        var item: [String: Any] = ["id": id, "name": name, "isDirectory": true]
        do {
          let root = try resolveFolder(id, record: record)
          try withScope(root) { item["name"] = root.lastPathComponent }
        } catch {
          item["reason"] = BeamSourceError.reauthorizeFolder.rawValue
        }
        return item
      }.sorted(by: documentOrder)
    }
    return try withFolder(id) { url in
      try coordinatedRead(url) { directory in
        let keys: Set<URLResourceKey> = [
          .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey,
          .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
        ]
        return try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [])
          .map { child -> [String: Any] in
            let name = child.lastPathComponent
            var item: [String: Any] = ["id": id + "/" + name, "name": name, "isDirectory": false]
            guard let values = try? child.resourceValues(forKeys: keys) else {
              item["reason"] = BeamSourceError.unavailable.rawValue
              return item
            }
            if values.isSymbolicLink == true {
              item["reason"] = BeamSourceError.unavailable.rawValue
              return item
            }
            item["isDirectory"] = values.isDirectory == true && values.isPackage != true
            if values.isPackage == true || (values.isDirectory != true && values.isRegularFile != true) {
              item["reason"] = BeamSourceError.unavailable.rawValue
            } else if values.isDirectory != true {
              item["size"] = values.fileSize
              if isCloudOnly(values) { item["reason"] = BeamSourceError.cloudOnly.rawValue }
            }
            item["modified"] = milliseconds(values.contentModificationDate)
            return item
          }.sorted(by: documentOrder)
      }
    }
  }

  private func documentOrder(_ first: [String: Any], _ second: [String: Any]) -> Bool {
    let firstIsDirectory = first["isDirectory"] as? Bool == true
    let secondIsDirectory = second["isDirectory"] as? Bool == true
    if firstIsDirectory != secondIsDirectory { return firstIsDirectory }
    return (first["name"] as? String ?? "").localizedStandardCompare(second["name"] as? String ?? "") == .orderedAscending
  }

  private func coordinatedRead<T>(
    _ url: URL,
    options: NSFileCoordinator.ReadingOptions = .withoutChanges,
    operation: (URL) throws -> T
  ) throws -> T {
    var coordinationError: NSError?
    var outcome: Result<T, Error>?
    NSFileCoordinator().coordinate(readingItemAt: url, options: options, error: &coordinationError) { coordinated in
      outcome = Result { try operation(coordinated) }
    }
    if let error = coordinationError { throw error }
    guard let outcome = outcome else { throw BeamSourceError.unavailable }
    return try outcome.get()
  }

  private func isCloudOnly(_ values: URLResourceValues) -> Bool {
    values.isUbiquitousItem == true && values.ubiquitousItemDownloadingStatus == .notDownloaded
  }

  private func stageDocument(_ url: URL, allowCloud: Bool = false) throws -> [String: Any] {
    let keys: Set<URLResourceKey> = [
      .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
    ]
    if !allowCloud {
      let values = try coordinatedRead(url, options: [.withoutChanges, .immediatelyAvailableMetadataOnly]) {
        try $0.resourceValues(forKeys: keys)
      }
      if isCloudOnly(values) { throw BeamSourceError.cloudOnly }
    }
    return try coordinatedRead(url) { file in
      let values = try file.resourceValues(forKeys: keys)
      guard values.isRegularFile == true, values.isSymbolicLink != true else { throw BeamSourceError.unavailable }
      let destination = try stagingURL(for: url.lastPathComponent)
      do {
        try fileManager.copyItem(at: file, to: destination)
        return stagedFile(destination, name: url.lastPathComponent, modified: values.contentModificationDate)
      } catch {
        try? fileManager.removeItem(at: destination)
        throw error
      }
    }
  }

  private func stagingURL(for filename: String) throws -> URL {
    let support = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    var staging = support.appendingPathComponent("beam-ios-staging", isDirectory: true)
    try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try staging.setResourceValues(values)
    let base = staging.appendingPathComponent("beam-" + UUID().uuidString)
    let fileExtension = (filename as NSString).pathExtension
    return fileExtension.isEmpty ? base : base.appendingPathExtension(fileExtension)
  }

  private func milliseconds(_ date: Date?) -> Double? {
    date.map { $0.timeIntervalSince1970 * 1_000 }
  }

  private func stagedFile(_ url: URL, name: String, modified: Date?) -> [String: Any] {
    var file: [String: Any] = ["path": url.path, "name": name]
    file["modified"] = milliseconds(modified)
    return file
  }
}

extension BeamFileSources {
  private var photoAuthorization: PHAuthorizationStatus {
    if #available(iOS 14, *) { return PHPhotoLibrary.authorizationStatus(for: .readWrite) }
    return PHPhotoLibrary.authorizationStatus()
  }

  private func photoPermissionLabel(_ status: PHAuthorizationStatus) -> String? {
    if #available(iOS 14, *), status == .limited { return "limited" }
    return status == .authorized ? "authorized" : nil
  }

  private func loadPhotoThumbnail(_ id: String?, result: @escaping FlutterResult) {
    guard let id = id, photoPermissionLabel(photoAuthorization) != nil,
          let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
      finish(result)
      return
    }
    let maxSide: CGFloat = 256
    let options = PHImageRequestOptions()
    options.isNetworkAccessAllowed = false
    options.deliveryMode = .fastFormat
    options.resizeMode = .fast
    PHImageManager.default().requestImage(
      for: asset, targetSize: CGSize(width: maxSide, height: maxSide), contentMode: .aspectFit, options: options
    ) { image, _ in
      guard let image = image, image.size.width > 0, image.size.height > 0 else {
        self.finish(result)
        return
      }
      // Photos can reuse a cached image larger than the requested target size.
      self.worker.async {
        let scale = min(image.scale, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: max(1, floor(image.size.width * scale)), height: max(1, floor(image.size.height * scale)))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.75) { _ in
          image.draw(in: CGRect(origin: .zero, size: size))
        }
        self.finish(result, value: FlutterStandardTypedData(bytes: jpeg))
      }
    }
  }

  private func authorizePhotos(_ result: @escaping FlutterResult) {
    let report: (PHAuthorizationStatus) -> Void = { status in
      if let permission = self.photoPermissionLabel(status) {
        self.finish(result, value: permission)
      } else {
        self.finish(result, failure: BeamSourceError.photoPermission)
      }
    }
    let status = photoAuthorization
    guard status == .notDetermined else {
      report(status)
      return
    }
    if #available(iOS 14, *) {
      PHPhotoLibrary.requestAuthorization(for: .readWrite, handler: report)
    } else {
      PHPhotoLibrary.requestAuthorization(report)
    }
  }

  private func managePhotoAccess(_ result: @escaping FlutterResult) {
    if #available(iOS 14, *), photoAuthorization == .limited, let presenter = presenter {
      if #available(iOS 15, *) {
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter) { _ in self.finish(result) }
      } else {
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter)
        finish(result)
      }
      return
    }
    guard let settings = URL(string: UIApplication.openSettingsURLString) else {
      finish(result, failure: BeamSourceError.photoPermission)
      return
    }
    UIApplication.shared.open(settings) { opened in
      self.finish(result, failure: opened ? nil : BeamSourceError.photoPermission)
    }
  }

  private func listPhotos() throws -> [[String: Any]] {
    guard photoPermissionLabel(photoAuthorization) != nil else { throw BeamSourceError.photoPermission }
    let options = PHFetchOptions()
    options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    let assets = PHAsset.fetchAssets(with: options)
    var entries: [[String: Any]] = []
    assets.enumerateObjects { asset, _, _ in
      let resources = PHAssetResource.assetResources(for: asset)
      let original = self.originalResource(for: asset, from: resources)
      var item: [String: Any] = [
        "id": asset.localIdentifier,
        "name": original?.originalFilename ?? resources.first?.originalFilename ?? asset.localIdentifier,
        "isDirectory": false,
      ]
      item["modified"] = self.milliseconds(asset.modificationDate ?? asset.creationDate)
      if self.isCompound(asset, resources: resources) {
        item["reason"] = BeamSourceError.compoundAsset.rawValue
      } else if original == nil {
        item["reason"] = BeamSourceError.unavailable.rawValue
      }
      entries.append(item)
    }
    return entries
  }

  private func originalResource(for asset: PHAsset, from resources: [PHAssetResource]) -> PHAssetResource? {
    let type: PHAssetResourceType = asset.mediaType == .video ? .video : .photo
    return resources.first { $0.type == type }
  }

  private func isCompound(_ asset: PHAsset, resources: [PHAssetResource]) -> Bool {
    asset.mediaSubtypes.contains(.photoLive) || resources.contains { resource in
      switch resource.type {
      case .alternatePhoto, .audio, .pairedVideo, .fullSizePairedVideo, .adjustmentBasePairedVideo: return true
      default: return false
      }
    }
  }

  private func stagePhoto(_ asset: PHAsset, allowNetwork: Bool, multiple: Bool, result: @escaping FlutterResult) {
    let resources = PHAssetResource.assetResources(for: asset)
    guard !isCompound(asset, resources: resources) else {
      finish(result, failure: BeamSourceError.compoundAsset)
      return
    }
    guard let original = originalResource(for: asset, from: resources) else {
      finish(result, failure: BeamSourceError.unavailable)
      return
    }
    let destination: URL
    do {
      destination = try stagingURL(for: original.originalFilename)
    } catch {
      finish(result, failure: error)
      return
    }
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = allowNetwork
    PHAssetResourceManager.default().writeData(for: original, toFile: destination, options: options) { error in
      if let error = error {
        try? self.fileManager.removeItem(at: destination)
        let photoError = error as NSError
        if #available(iOS 15, *), photoError.domain == PHPhotosErrorDomain,
           photoError.code == PHPhotosError.networkAccessRequired.rawValue {
          self.finish(result, failure: BeamSourceError.cloudOnly)
        } else {
          self.finish(result, failure: error)
        }
        return
      }
      let file = self.stagedFile(destination, name: original.originalFilename, modified: asset.modificationDate ?? asset.creationDate)
      if multiple {
        self.finish(result, value: [file])
      } else {
        self.finish(result, value: file)
      }
    }
  }

  private func presentPhotoPicker(_ result: @escaping FlutterResult) {
    guard #available(iOS 14, *) else {
      finish(result, failure: BeamSourceError.iosVersion)
      return
    }
    guard pendingPicker == nil, let presenter = presenter else {
      finish(result, failure: BeamSourceError.unavailable)
      return
    }
    var config = PHPickerConfiguration(photoLibrary: .shared())
    config.filter = .any(of: [.images, .videos])
    config.preferredAssetRepresentationMode = .current
    config.selectionLimit = 0
    let picker = PHPickerViewController(configuration: config)
    pendingPicker = result
    picker.delegate = self
    presenter.present(picker, animated: true)
  }
}

@available(iOS 14, *)
extension BeamFileSources: PHPickerViewControllerDelegate {
  func picker(_ picker: PHPickerViewController, didFinishPicking selections: [PHPickerResult]) {
    let result = pendingPicker
    pendingPicker = nil
    picker.dismiss(animated: true) {
      guard let result = result else { return }
      guard !selections.isEmpty else {
        result([])
        return
      }
      self.worker.async {
        var rows: [[String: Any]] = []
        func stageNext(_ index: Int) {
          guard index < selections.count else {
            self.finish(result, value: rows)
            return
          }
          let selection = selections[index]
          let completed: FlutterResult = { value in
            self.worker.async {
              if let staged = value as? [[String: Any]] {
                rows.append(contentsOf: staged)
              } else {
                rows.append(["error": (value as? FlutterError)?.code ?? BeamSourceError.unavailable.rawValue])
              }
              stageNext(index + 1)
            }
          }
          if let id = selection.assetIdentifier,
             self.photoPermissionLabel(self.photoAuthorization) != nil,
             let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject {
            self.stagePhoto(asset, allowNetwork: true, multiple: true, result: completed)
          } else {
            self.stagePickerItem(selection.itemProvider, result: completed)
          }
        }
        stageNext(0)
      }
    }
  }

  private func stagePickerItem(_ provider: NSItemProvider, result: @escaping FlutterResult) {
    guard !provider.canLoadObject(ofClass: PHLivePhoto.self) else {
      finish(result, failure: BeamSourceError.compoundAsset)
      return
    }
    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
    guard let type = types.first(where: { $0.conforms(to: .movie) }) ?? types.first(where: { $0.conforms(to: .image) }) else {
      finish(result, failure: BeamSourceError.unavailable)
      return
    }
    provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
      guard let url = url else {
        self.finish(result, failure: error ?? BeamSourceError.unavailable)
        return
      }
      let name = provider.suggestedName.map { ($0 as NSString).lastPathComponent } ?? url.lastPathComponent
      let fileExtension = url.pathExtension.isEmpty ? type.preferredFilenameExtension : url.pathExtension
      let filename = fileExtension.map { (name as NSString).deletingPathExtension + "." + $0 } ?? name
      var destination: URL?
      do {
        let stagedURL = try self.stagingURL(for: filename)
        destination = stagedURL
        // The item provider removes its temporary file as soon as this callback returns.
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
        try self.fileManager.copyItem(at: url, to: stagedURL)
        let file = self.stagedFile(stagedURL, name: filename, modified: values.contentModificationDate)
        self.finish(result, value: [file])
      } catch {
        if let destination = destination { try? self.fileManager.removeItem(at: destination) }
        self.finish(result, failure: error)
      }
    }
  }
}
