import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension WorkspaceGitChanges {
    static func content(
        of file: GitChangeFile, in snapshot: GitChangeSnapshot, expanded: Bool
    ) async throws -> GitChangeContent {
        try Task.checkCancellation()
        let root = snapshot.root
        async let previous = Side.object(file.oldBlob, mode: file.oldMode, in: root)
        let new: Side
        if !file.readsWorkingFile {
            new = try await Side.object(file.newBlob, mode: file.newMode, in: root)
        } else if file.newMode == "160000" {
            let id = try await workingGitlinkID(file.path, in: root)
            new = try await Side.object(id, mode: file.newMode, in: root)
        } else {
            new = try Side.working(file.path, in: root)
        }
        let old = try await previous
        let largest = max(old.size, new.size)
        if !expanded, largest > 1_024 * 1_024 { return .large(oldSize: old.size, newSize: new.size) }
        guard largest <= 8 * 1_024 * 1_024 else {
            throw WorkspaceGitError.gitMessage("Cannot preview files larger than 8 MiB.")
        }
        async let before = old.read(in: root)
        async let after = new.read(in: root)
        let (left, right) = try await (before, after)
        try Task.checkCancellation()
        let nonempty = [left, right].compactMap { $0 }.filter { !$0.isEmpty }
        if !nonempty.isEmpty, nonempty.allSatisfy(isImage) {
            return .image(old: left?.isEmpty == false ? left : nil, new: right?.isEmpty == false ? right : nil)
        }
        let original = left ?? Data()
        var changed = right ?? Data()
        if case .file = new {
            changed = try await normalized(changed, comparedTo: original, path: file.path, in: snapshot)
        }
        guard let beforeText = text(original), let afterText = text(changed) else {
            return .binary(oldSize: old.size, newSize: new.size)
        }
        return .text(old: beforeText, new: afterText)
    }

    // Foundation can consume a leading BOM in a blob or a filename during strict UTF-8 decoding.
    // Restore it only when those three bytes are missing from the result.
    static func text(_ data: Data) -> String? {
        guard !data.contains(0), let value = String(data: data, encoding: .utf8) else { return nil }
        if data.count == value.utf8.count { return value }
        let marker = "\u{feff}"
        guard data.starts(with: marker.utf8), data.count == value.utf8.count + marker.utf8.count else { return nil }
        return marker + value
    }

    private static func isImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true else {
            return false
        }
        return CGImageSourceGetCount(source) > 0
    }

    // Porcelain reports that the checked-out commit changed but omits its
    // ID. Ask the superproject for just this gitlink, never list its files.
    static func workingGitlinkID(_ path: String, in root: URL) async throws -> String {
        let overrides = try await disabledFilters(in: root)
        let data = try await WorkspaceGit.preview(
            in: root, checkout + ["--literal-pathspecs", "diff-files", "--patch", "--no-color", "--text",
                                  "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty",
                                  "--submodule=short", "--", path],
            maxBytes: 32 * 1_024, overrides: overrides
        )
        let prefix = "+Subproject commit "
        guard let line = String(data: data, encoding: .utf8)?.split(separator: "\n").last,
              line.hasPrefix(prefix) else { throw GitChangeReadError.indexChanged }
        let id = String(line.dropFirst(prefix.count))
        guard [40, 64].contains(id.utf8.count), GitRevisionComparison.isCommitID(id) else {
            throw GitChangeReadError.indexChanged
        }
        return id
    }

    // Check both sizes before requesting either blob or reading the working file.
    private enum Side: Sendable {
        case empty
        case blob(String, Int)
        case gitlink(Data)
        case file(FileHandle, Int)

        var size: Int {
            switch self {
            case .empty: return 0
            case .gitlink(let data): return data.count
            case .blob(_, let size), .file(_, let size): return size
            }
        }

        static func object(_ id: String?, mode: String?, in root: URL) async throws -> Side {
            guard let id else { return .empty }
            guard [40, 64].contains(id.utf8.count), id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw WorkspaceGitError.gitMessage("Invalid Git object ID.")
            }
            if mode == "160000" { return .gitlink(Data("Subproject commit \(id)\n".utf8)) }
            let output = try await WorkspaceGit.preview(in: root, checkout + ["cat-file", "-s", id], maxBytes: 64)
            guard output.last == UInt8(ascii: "\n"), let digits = String(data: output.dropLast(), encoding: .utf8),
                  let size = Int(digits), size >= 0 else {
                throw WorkspaceGitError.gitMessage("Cannot read file size.")
            }
            return .blob(id, size)
        }

        static func working(_ path: String, in root: URL) throws -> Side {
            let invalid = WorkspaceGitError.gitMessage("Only regular files in the worktree can be previewed. Links, directories, and moved files are not supported.")
            let parts = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            guard root.isFileURL, root.resolvingSymlinksInPath().path == root.path, !path.utf8.contains(0),
                  parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual("..".utf8) && !$0.elementsEqual(".".utf8) }) else {
                throw invalid
            }
            // Foundation canonicalizes /private/var to /var. Open the root first
            // so O_NOFOLLOW_ANY applies to every component inside the checkout.
            let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw invalid }
            defer { close(directory) }
            // Don't block if the file was replaced by a FIFO after status.
            let descriptor = openat(directory, path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
            guard descriptor >= 0 else { throw invalid }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var info = stat()
            var volume = statfs()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
                throw invalid
            }
            return .file(handle, Int(info.st_size))
        }

        func read(in root: URL) async throws -> Data? {
            try Task.checkCancellation()
            let data: Data
            switch self {
            case .empty: return nil
            case .gitlink(let value): return value
            case .blob(let id, let count):
                data = try await WorkspaceGit.preview(in: root, checkout + ["cat-file", "blob", id], maxBytes: count)
            case .file(let handle, let count):
                data = try handle.read(upToCount: count + 1) ?? Data()
            }
            guard data.count == size else { throw WorkspaceGitError.gitMessage("The file changed. Refresh and try again.") }
            return data
        }
    }
}
