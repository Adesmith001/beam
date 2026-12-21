import UIKit
import Flutter

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let beamFileSources = BeamFileSources()
  private static var pendingBeamLinks = [String]()
  private static var beamLinkChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any]
  ) -> Bool {
    if url.scheme?.lowercased() == "beam" {
      AppDelegate.pendingBeamLinks.append(url.absoluteString)
      AppDelegate.beamLinkChannel?.invokeMethod("onBeamLinks", arguments: [url.absoluteString])
      return true
    }
    return super.application(application, open: url, options: options)
  }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    let channel = FlutterMethodChannel(
        name: "ios-delegate-channel",
        binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { (call: FlutterMethodCall, result: @escaping FlutterResult) in
        switch call.method {
        case "isReduceMotionEnabled":
          result(UIAccessibility.isReduceMotionEnabled)
        case "getPendingBeamLinks":
          let links = AppDelegate.pendingBeamLinks
          AppDelegate.pendingBeamLinks.removeAll()
          result(links)
        case "availableReceiveBytes":
          guard let arguments = call.arguments as? [String: Any],
                let path = arguments["path"] as? String else {
            result(nil)
            return
          }
          let url = URL(fileURLWithPath: path, isDirectory: true)
          let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
          result(values?.volumeAvailableCapacity)
        case "receiveStorageInfo":
          guard let arguments = call.arguments as? [String: Any],
                let path = arguments["path"] as? String,
                let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path),
                let available = attributes[.systemFreeSize] as? NSNumber,
                let volume = attributes[.systemNumber] as? NSNumber else {
            result(nil)
            return
          }
          result(["available": available, "volume": volume.stringValue])
        default:
          result(FlutterMethodNotImplemented)
        }
    }
    AppDelegate.beamLinkChannel = channel
    beamFileSources.register(with: engineBridge.applicationRegistrar.messenger())
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
  }
}
