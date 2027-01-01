import Darwin
import Foundation

/// A path may be reused after Git removes a registration. Neither the branch
/// nor the commit identifies a checkout, and both can change while it is open.
struct WorkspaceCheckoutIdentity: Codable, Equatable, Sendable {
    struct Directory: Codable, Equatable, Sendable {
        let volume: String
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int

        func matches(_ info: stat) -> Bool {
            info.st_ino == inode && info.st_birthtimespec.tv_sec == birthSeconds &&
                info.st_birthtimespec.tv_nsec == birthNanoseconds
        }

        init(_ url: URL) throws {
            var info = stat()
            let physical = WorkspaceRestoreDirectory.physicalPath(url.path)
            guard url.isFileURL, url.resolvingSymlinksInPath().path == url.path,
                  lstat(physical, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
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
        } else if let registration = Self.registeredDirectory(at: metadata) {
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
        let paths = try await WorkspaceGit.worktreePaths(in: directory)
        guard paths.root.path == directory.path, paths.git.path == gitDirectory.path,
              paths.common.path == commonDirectory.path else {
            throw WorkspaceGitError.invalidWorktree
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

    /// The recorded directory can be missing during a move. It is not proof
    /// of a valid checkout until the registration has been checked both ways.
    static func registeredDirectory(at file: URL) -> URL? {
        link(at: file, prefix: "gitdir: ")
    }

    private static func link(at file: URL, prefix: String = "") -> URL? {
        guard let text = line(at: file), text.hasPrefix(prefix), text.count > prefix.count else { return nil }
        let path = String(text.dropFirst(prefix.count))
        return URL(fileURLWithPath: path, relativeTo: file.deletingLastPathComponent())
            .standardizedFileURL.resolvingSymlinksInPath()
    }
}
