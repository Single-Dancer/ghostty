import Darwin
import Foundation

/// A path may be reused after Git removes a registration. Neither the branch
/// nor the commit identifies a checkout, and both can change while it is open.
struct WorkspaceCheckoutIdentity: Codable, Equatable, Sendable {
    private struct Directory: Codable, Equatable, Sendable {
        let volume: String
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(_ url: URL) throws {
            var info = stat()
            guard url.isFileURL, url.resolvingSymlinksInPath().path == url.path,
                  lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  let volume = try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else {
                throw WorkspaceGitError.invalidWorktree
            }
            self.volume = volume
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    private let root: Directory
    private let administration: Directory
    private let common: Directory
    let gitDirectory: URL
    let commonDirectory: URL

    // Launch, undo and split validation can run synchronously on the UI thread.
    // Verify the on-disk Git layout here without starting a child process.
    init(_ directory: URL) throws {
        root = try Directory(directory)
        let metadata = directory.appendingPathComponent(".git")
        if Self.isDirectory(metadata) {
            gitDirectory = metadata
        } else if let registration = Self.link(at: metadata, prefix: "gitdir: ") {
            gitDirectory = registration
        } else {
            throw WorkspaceGitError.invalidWorktree
        }
        administration = try Directory(gitDirectory)
        let pointer = gitDirectory.appendingPathComponent("commondir")
        if FileManager.default.fileExists(atPath: pointer.path) {
            guard let shared = Self.link(at: pointer),
                  gitDirectory.deletingLastPathComponent().path == shared.appendingPathComponent("worktrees").path,
                  Self.link(at: gitDirectory.appendingPathComponent("gitdir"))?.path == metadata.path else {
                throw WorkspaceGitError.invalidWorktree
            }
            commonDirectory = shared
            common = try Directory(shared)
        } else {
            // The main checkout may have a separate Git directory.
            commonDirectory = gitDirectory
            common = administration
        }
        guard Self.isDirectory(commonDirectory.appendingPathComponent("objects")),
              Self.isDirectory(commonDirectory.appendingPathComponent("refs")),
              let head = Self.line(at: gitDirectory.appendingPathComponent("HEAD")),
              head.hasPrefix("ref: refs/") && head.count > "ref: refs/".count
                || [40, 64].contains(head.count) && head.allSatisfy(\.isHexDigit) else {
            throw WorkspaceGitError.invalidWorktree
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    // Git's effective root can change through core.worktree or core.bare
    // without changing any of the registration files or their identities.
    func verifyGit(at directory: URL) async throws {
        let result = try await WorkspaceGit.read(
            in: directory, "rev-parse", "--is-inside-work-tree", "--show-toplevel",
            "--absolute-git-dir", "--path-format=absolute", "--git-common-dir"
        )
        let fields = result.components(separatedBy: "\n")
        guard fields.count == 4, fields.first == "true" else { throw WorkspaceGitError.invalidWorktree }
        let expected = [directory, gitDirectory, commonDirectory]
        for (path, location) in zip(fields.dropFirst(), expected) {
            guard path.hasPrefix("/"), URL(fileURLWithPath: path).resolvingSymlinksInPath().path == location.path else {
                throw WorkspaceGitError.invalidWorktree
            }
        }
    }

    private static func line(at file: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, size < 8192,
              var text = try? String(contentsOf: file, encoding: .utf8), !text.contains("\0") else { return nil }
        if text.last == "\n" || text.last == "\r\n" { text.removeLast() }
        guard !text.contains(where: \.isNewline) else { return nil }
        return text
    }

    private static func link(at file: URL, prefix: String = "") -> URL? {
        guard let text = line(at: file), text.hasPrefix(prefix), text.count > prefix.count else { return nil }
        let path = String(text.dropFirst(prefix.count))
        return URL(fileURLWithPath: path, relativeTo: file.deletingLastPathComponent())
            .standardizedFileURL.resolvingSymlinksInPath()
    }
}
