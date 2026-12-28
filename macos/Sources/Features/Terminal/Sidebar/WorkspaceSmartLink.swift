import AppKit
import Foundation

/// Resolves developer-centric links detected in terminal output (`path:line:col`,
/// bare `localhost:port`, and Git commit hashes) while preserving `UntrustedURL`
/// safety checks.
enum WorkspaceSmartLink {
    enum Target: Equatable, Sendable {
        case localWeb(URL)
        case fileLocation(path: String, line: Int?, column: Int?)
        case commitHash(String)
    }

    static func parse(_ raw: String) -> Target? {
        guard !raw.isEmpty, !UntrustedURL.containsUnsafeCharacters(raw) else { return nil }

        if let prefixLength = localHostPrefixLength(raw) {
            return parseLocalWeb(raw, prefixLength: prefixLength).map(Target.localWeb)
        }

        if isCommitHash(raw) {
            return .commitHash(raw)
        }

        if let fileLoc = parseFileLocation(raw) {
            return fileLoc
        }

        return nil
    }

    static func parseLocalWeb(_ raw: String) -> URL? {
        guard let length = localHostPrefixLength(raw) else { return nil }
        return parseLocalWeb(raw, prefixLength: length)
    }

    private static func localHostPrefixLength(_ raw: String) -> Int? {
        let lower = raw.lowercased()
        return ["localhost:", "127.0.0.1:", "[::1]:"].first(where: lower.hasPrefix)?.count
    }

    private static func parseLocalWeb(_ raw: String, prefixLength: Int) -> URL? {
        let afterColon = raw.dropFirst(prefixLength)
        let portSlice = afterColon.prefix(while: { $0.isASCII && $0.isNumber })
        guard portSlice.count <= 5, let port = Int(portSlice), (1...65_535).contains(port) else { return nil }

        if let next = afterColon.dropFirst(portSlice.count).first, !"/?#".contains(next) { return nil }

        guard let url = URL(string: "http://\(raw)"),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    static func isCommitHash(_ raw: String) -> Bool {
        let count = raw.count
        guard (7...40).contains(count) else { return false }
        var hasDigit = false
        var hasHexLetter = false
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 48...57: // '0'...'9'
                hasDigit = true
            case 97...102: // 'a'...'f'
                hasHexLetter = true
            default:
                return false
            }
        }
        return hasDigit && hasHexLetter
    }

    static func parseFileLocation(_ raw: String) -> Target? {
        // Explicit URI schemes (https://, mailto:, file://, etc.) are not plain paths.
        if let schemeRange = raw.range(of: "://"),
           raw[..<schemeRange.lowerBound].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }),
           !raw[..<schemeRange.lowerBound].isEmpty {
            return nil
        }

        // Form 1: path/to/file.ext(line,col) or path/to/file.ext(line)
        if raw.hasSuffix(")"), let openParen = raw.lastIndex(of: "("), openParen > raw.startIndex {
            let inside = raw[raw.index(after: openParen)..<raw.index(before: raw.endIndex)]
            let parts = inside.split(separator: ",", omittingEmptySubsequences: false)
            if (1...2).contains(parts.count),
               let line = Int(parts[0]), line >= 1 {
                let col: Int?
                if parts.count == 2 {
                    guard let parsedCol = Int(parts[1]), parsedCol >= 1 else { return nil }
                    col = parsedCol
                } else {
                    col = nil
                }
                let path = String(raw[..<openParen])
                if looksLikeFilePath(path) {
                    return .fileLocation(path: path, line: line, column: col)
                }
            }
        }

        // Form 2: path/to/file.ext:line:col or path/to/file.ext:line
        let components = raw.split(separator: ":", omittingEmptySubsequences: false)
        if components.count >= 3,
           let col = Int(components[components.count - 1]), col >= 1,
           let line = Int(components[components.count - 2]), line >= 1 {
            let path = components.dropLast(2).joined(separator: ":")
            if looksLikeFilePath(path) {
                return .fileLocation(path: path, line: line, column: col)
            }
        }
        if components.count >= 2,
           let line = Int(components[components.count - 1]), line >= 1 {
            let path = components.dropLast(1).joined(separator: ":")
            if looksLikeFilePath(path) {
                return .fileLocation(path: path, line: line, column: nil)
            }
        }

        // Plain path without line/column (resolved relative to surface pwd if needed).
        if looksLikeFilePath(raw) {
            return .fileLocation(path: raw, line: nil, column: nil)
        }
        return nil
    }

    private static func looksLikeFilePath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        if path.hasPrefix("/") || path.hasPrefix("./") || path.hasPrefix("../") || path.hasPrefix("~/") {
            return true
        }
        return path.contains("/")
    }

    /// The editor scheme can be registered to a different app than the
    /// file association. Apply the terminal URL policy to that final target.
    static func externalEditorTarget(
        bundleIdentifier: String, filePath: String, line: Int, column: Int?
    ) -> UntrustedURL? {
        externalEditorURL(bundleIdentifier: bundleIdentifier, filePath: filePath, line: line, column: column)
            .map { UntrustedURL($0.absoluteString) }
    }

    /// Build a line-aware external editor URL when the default app supports one.
    static func externalEditorURL(
        bundleIdentifier: String,
        filePath: String,
        line: Int,
        column: Int?
    ) -> URL? {
        let scheme: String
        switch bundleIdentifier {
        case "com.microsoft.VSCode":
            scheme = "vscode"
        case "com.microsoft.VSCodeInsiders":
            scheme = "vscode-insiders"
        case "com.todesktop.230313mzl4w4u92":
            scheme = "cursor"
        case "com.exafunction.windsurf":
            scheme = "windsurf"
        case "dev.zed.Zed", "dev.zed.Zed-Preview":
            scheme = "zed"
        case "com.google.antigravity":
            scheme = "antigravity"
        default:
            return nil
        }

        var components = URLComponents()
        components.scheme = scheme
        components.host = "file"
        let suffix = column.map { ":\(line):\($0)" } ?? ":\(line)"
        components.path = filePath + suffix
        return components.url
    }

    @MainActor
    static func open(_ raw: String, from surfaceView: Ghostty.SurfaceView?) -> Bool {
        guard let target = parse(raw) else { return false }

        switch target {
        case .localWeb(let url):
            let untrusted = UntrustedURL(url.absoluteString)
            guard case .allow(let safeURL) = untrusted.decision else { return false }
            return NSWorkspace.shared.open(safeURL)

        case .fileLocation(let path, let line, let column):
            return openFileLocation(
                raw: raw,
                path: path,
                line: line,
                column: column,
                from: surfaceView
            )

        case .commitHash(let sha):
            return openCommitHash(sha, from: surfaceView)
        }
    }

    @MainActor
    private static func openFileLocation(
        raw: String,
        path: String,
        line: Int?,
        column: Int?,
        from surfaceView: Ghostty.SurfaceView?
    ) -> Bool {
        let candidates = candidateFileURLs(for: path, from: surfaceView)
        let resolved = candidates.first { FileManager.default.fileExists(atPath: $0.path) }

        guard let fileURL = resolved else {
            // If there was no line/column suffix, let Ghostty's standard path
            // handling report or process it.
            return false
        }

        let untrusted = UntrustedURL(fileURL.absoluteString)
        guard case .allow(let canonicalURL) = untrusted.decision else {
            // Preserve UntrustedURL confirmation / block UI for unsafe targets.
            return false
        }

        let isDirectory = (try? canonicalURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        let optionHeld = NSEvent.modifierFlags.contains(.option)

        // Option+Cmd+Click explicitly opens the built-in read-only preview for files.
        if optionHeld, !isDirectory, openBuiltInFilePreview(canonicalURL, line: line, from: surfaceView) {
            return true
        }

        if let line, !isDirectory {
            if openInExternalEditor(canonicalURL, line: line, column: column) {
                return true
            }
            // Fall back to built-in read-only preview at the exact line when
            // the default app does not accept line navigation.
            if openBuiltInFilePreview(canonicalURL, line: line, from: surfaceView) {
                return true
            }
        }

        return NSWorkspace.shared.open(canonicalURL)
    }

    @MainActor
    private static func candidateFileURLs(
        for path: String,
        from surfaceView: Ghostty.SurfaceView?
    ) -> [URL] {
        let expanded = NSString(string: path).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return [URL(filePath: (expanded as NSString).standardizingPath)]
        }

        var bases: [String] = []
        if let pwd = surfaceView?.pwd, pwd.hasPrefix("/") {
            bases.append(pwd)
        }
        if let checkoutDir = surfaceView?.workspaceCheckout?.worktree.directory.path,
           !bases.contains(checkoutDir) {
            bases.append(checkoutDir)
        }
        if let projectDir = surfaceView?.resolveWorkspaceProject(in: .shared)?.directory.path,
           !bases.contains(projectDir) {
            bases.append(projectDir)
        }

        return bases.map { base in
            URL(filePath: base, directoryHint: .isDirectory)
                .appending(path: expanded)
                .standardizedFileURL
        }
    }

    @MainActor
    private static func openInExternalEditor(_ canonicalURL: URL, line: Int, column: Int?) -> Bool {
        guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: canonicalURL),
              let bundleID = Bundle(url: appURL)?.bundleIdentifier else {
            return false
        }

        if let target = externalEditorTarget(
            bundleIdentifier: bundleID,
            filePath: canonicalURL.path,
            line: line,
            column: column
        ) {
            return Ghostty.App.openUntrustedURL(target)
        }

        if bundleID == "com.apple.dt.Xcode" {
            let xed = URL(filePath: "/usr/bin/xed")
            guard FileManager.default.isExecutableFile(atPath: xed.path) else { return false }
            return launchEditorCLI(xed, arguments: ["--line", "\(line)", canonicalURL.path])
        }

        if bundleID == "com.sublimetext.4" || bundleID == "com.sublimetext.3" {
            let subl = appURL.appending(path: "Contents/SharedSupport/bin/subl")
            guard FileManager.default.isExecutableFile(atPath: subl.path) else { return false }
            let target = column.map { "\(canonicalURL.path):\(line):\($0)" } ?? "\(canonicalURL.path):\(line)"
            return launchEditorCLI(subl, arguments: [target])
        }

        return false
    }

    private static func launchEditorCLI(_ executable: URL, arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }

    @MainActor
    private static func openBuiltInFilePreview(
        _ canonicalURL: URL,
        line: Int?,
        from surfaceView: Ghostty.SurfaceView?
    ) -> Bool {
        guard let surfaceView,
              let owner = BaseTerminalController.controller(owning: surfaceView) as? TerminalController,
              owner.window?.attachedSheet == nil else {
            return false
        }
        owner.sidebar.toolRequest = .init(page: .filePreview(canonicalURL, line: line))
        return true
    }

    @MainActor
    private static func openCommitHash(_ sha: String, from surfaceView: Ghostty.SurfaceView?) -> Bool {
        guard let surfaceView,
              let owner = BaseTerminalController.controller(owning: surfaceView) as? TerminalController else {
            // Silently ignore hex words outside a terminal controller so we never
            // pop a bogus UntrustedURL error alert for random hashes.
            return true
        }

        let directoryPath = surfaceView.pwd
            ?? surfaceView.workspaceCheckout?.worktree.directory.path
            ?? surfaceView.resolveWorkspaceProject(in: .shared)?.directory.path
        guard let directoryPath, directoryPath.hasPrefix("/") else { return true }
        let directory = URL(filePath: directoryPath, directoryHint: .isDirectory)

        Task { @MainActor [weak owner, weak surfaceView] in
            do {
                let paths = try await WorkspaceGit.worktreePaths(in: directory)
                let resolved = try await WorkspaceGit.read(
                    in: paths.root,
                    "rev-parse", "--verify", "--quiet", "\(sha)^{commit}"
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                guard GitRevisionComparison.isCommitID(resolved),
                      let owner, let surfaceView else { return }
                owner.openGitCommitPreview(sha: resolved, in: paths.root, for: surfaceView)
            } catch {
                // Not inside a Git repository or not a valid commit in this repo.
            }
        }
        return true
    }
}
