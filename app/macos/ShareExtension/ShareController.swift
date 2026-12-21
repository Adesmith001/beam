import SwiftUI
import Defaults
import UniformTypeIdentifiers

final class ShareController: ExtensionController {
    override func run(_ context: NSExtensionContext) async throws -> [NSExtensionItem] {
        var urls: [URL] = []
        var string: String?

        for attachment in context.attachments {
            if attachment.hasItemConforming(to: UTType.fileURL) {
                if let url = try? await attachment.loadItem(ofClass: NSURL.self) as URL, url.isFileURL {
                    urls.append(url)
                }
            } else if attachment.hasItemConforming(to: UTType.url) {
                if let url = try? await attachment.loadItem(ofClass: NSURL.self) as URL, !url.isFileURL {
                    string = url.absoluteString
                }
            } else if attachment.hasItemConforming(to: UTType.plainText) {
                if let text = try? await attachment.loadItem(ofClass: NSString.self) {
                    string = text as String
                }
            }
        }

        if let text = context.textContent.body, !text.isEmpty {
            string = text
        }

        if urls.isEmpty && string == nil {
            throw NSError.userCancelled
        }

        /// - SeeAlso: [``Shared/createBookmarkForFile(at:)``](x-source-tag://create-bookmark-func)
        let bookmarks: [Data] = urls.compactMap { createBookmarkForFile(at: $0) }

        // Save the file bookmarks to a shared UserDefaults
        // This is Apple's recommended way to share data from App Extension to the Containing App
        // See: https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/ExtensionScenarios.html#//apple_ref/doc/uid/TP40014214-CH21-SW6
        Defaults[.pendingFiles].append(contentsOf: bookmarks)

        if let string {
            Defaults[.pendingStrings].append(string)
        }

        // Launch Beam if it's not running (or bring it to the front to consume shared items).
        let beamAppURL = getParentAppURL()
        launchAppIfNeeded(appURL: beamAppURL)

        // ExtensionController.loadView() completes the request exactly once with these items.
        return []
    }
}
