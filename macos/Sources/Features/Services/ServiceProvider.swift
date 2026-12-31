import Foundation
import AppKit

@MainActor
class ServiceProvider: NSObject {
    private static var errorNoString: NSString { localized("Could not load any text from the clipboard.") as NSString }

    /// The target for an open operation
    private enum OpenTarget {
        case tab
        case window
        case little
    }

    @objc func openTab(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        openTerminal(from: pasteboard, target: .tab, error: error)
    }

    @objc func openLittleTerminal(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        openTerminal(from: pasteboard, target: .little, error: error)
    }

    @objc func openWindow(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        openTerminal(from: pasteboard, target: .window, error: error)
    }

    private func openTerminal(
        from pasteboard: NSPasteboard,
        target: OpenTarget,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        guard let delegate = NSApp.delegate as? AppDelegate else { return }

        guard let pathURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else {
            error.pointee = Self.errorNoString
            return
        }

        // Only the normal window and tab services accept a file's parent.
        // A missing Finder directory must not silently open a different path.
        let directoryURLs = Set(
            pathURLs.map { url -> URL in
                if target == .little { return url }
                /// We check file system resources here because
                /// NSURL doesn't append `/` when reading string contents from pasteboard
                ///     ```
                ///     NSURL(pasteboardPropertyList: "/System/Library".propertyList(), ofType: .fileURL)?.hasDirectoryPath
                ///     ```
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? url.hasDirectoryPath
                return isDirectory ? url : url.deletingLastPathComponent()
            }
        )

        guard !directoryURLs.isEmpty else {
            error.pointee = Self.errorNoString
            return
        }

        for url in directoryURLs {
            var config = Ghostty.SurfaceConfiguration()
            config.workingDirectory = url.pathWithoutTrailingSlash

            switch target {
            case .little:
                do {
                    let directory = try WorkspaceCatalog.checkedDirectory(url)
                    LittleTasks.shared.create(delegate.ghostty, directory: directory.path).animateIn()
                } catch let issue {
                    error.pointee = issue.localizedDescription as NSString
                    return
                }

            case .window:
                _ = TerminalController.newWindow(delegate.ghostty, withBaseConfig: config)

            case .tab:
                _ = TerminalController.newTab(
                    delegate.ghostty,
                    from: TerminalController.preferredParent?.window,
                    withBaseConfig: config)
            }
        }

    }
}
