import Darwin
import Foundation

/// Tie both the file picker and command results to the directory originally
/// selected. Recreating a checkout at the same path must not reuse either.
struct WorkspaceFilesRoot: Hashable, Sendable {
    let directory: URL
    private let volume: dev_t
    private let inode: ino_t
    private let birthSeconds: Int
    private let birthNanoseconds: Int

    private var fileIdentity: String {
        "\(inode):\(birthSeconds)." + String(format: "%09ld", birthNanoseconds)
    }

    /// Match Darwin stat(1)'s device, inode and exact birth timestamp in the child.
    var statIdentity: String { "\(volume):\(fileIdentity)" }

    /// Device numbers can change across mounts. A saved directory must also
    /// distinguish different volumes mounted at the same path.
    var persistentIdentity: String {
        get throws {
            guard let uuid = try directory.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
                  !uuid.isEmpty else { throw WorkspaceLaunchError.directoryChanged }
            return "\(uuid):\(fileIdentity)"
        }
    }

    var isCurrent: Bool { (try? Self(directory)) == self }

    init(_ directory: URL) throws {
        var info = stat()
        guard directory.isFileURL, directory.resolvingSymlinksInPath().path == directory.path,
              lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw WorkspaceLaunchError.directoryChanged
        }
        self.directory = URL(fileURLWithPath: directory.path, isDirectory: true)
        volume = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }

    func openItem(_ path: String, directoryOnly: Bool = false) throws -> Int32 {
        let parts = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard !path.utf8.contains(0), path.isEmpty || parts.allSatisfy({
            !$0.isEmpty && !$0.elementsEqual("..".utf8) && !$0.elementsEqual(".".utf8)
        }) else { throw WorkspaceLaunchError.outsideProject }
        let root = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard root >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_dev == volume, info.st_ino == inode,
              info.st_birthtimespec.tv_sec == birthSeconds, info.st_birthtimespec.tv_nsec == birthNanoseconds,
              directory.resolvingSymlinksInPath().path == directory.path else {
            close(root)
            throw WorkspaceLaunchError.directoryChanged
        }
        if path.isEmpty { return root }
        defer { close(root) }
        // Refuse links in *every* component, even if a folder was swapped
        // after expansion. A FIFO replacing a source file must not block us.
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_NOCTTY
        let item = openat(root, path, directoryOnly ? flags | O_DIRECTORY : flags)
        guard item >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return item
    }
}

struct WorkspaceFilesEntry: Identifiable, Equatable, Sendable {
    let path: String
    let folder: Bool
    var id: Data { Data(path.utf8) }
    var name: String { (path as NSString).lastPathComponent }
    var isMarkdown: Bool { ["md", "markdown", "mdown"].contains((name as NSString).pathExtension.lowercased()) }
}

enum WorkspaceFilesError: LocalizedError {
    case unsupported, tooLarge, changed, unsafePath, sessionChanged, clipboard

    var errorDescription: String? {
        switch self {
        case .unsupported: return localized("Only UTF-8 text files can be previewed.")
        case .tooLarge: return localized("This file is larger than the 1 MiB preview limit.")
        case .changed: return localized("The file changed. Refresh and try again.")
        case .unsafePath: return localized("Paths containing control characters cannot be inserted.")
        case .sessionChanged: return localized("The original terminal is no longer available for input.")
        case .clipboard: return localized("Cannot copy the path to the clipboard.")
        }
    }
}

extension WorkspaceFilesRoot {
    struct Listing: Sendable {
        var entries: [WorkspaceFilesEntry] = []
        var partial = false
    }

    func list(_ parent: String, query: String = "", limit: Int = 300) async throws -> Listing {
        let searching = !query.isEmpty
        var budget = searching ? 40_000 : 4_000
        var result = Listing()
        var pending = [parent]
        var index = 0
        while index < pending.count {
            try Task.checkCancellation()
            let folder = pending[index]
            index += 1
            do {
                try enumerate(folder, budget: &budget) { item in
                    if !searching {
                        result.entries.append(item)
                    } else if item.folder {
                        pending.append(item.path)
                    } else if item.path.localizedCaseInsensitiveContains(query) {
                        result.entries.append(item)
                    }
                    return !searching || result.entries.count < limit
                }
            } catch let error as POSIXError {
                guard folder != parent else { throw error }
                // Permissions can differ between sibling directories.
                result.partial = true
            }
            if budget == 0 {
                result.partial = true
                break
            }
        }
        try Task.checkCancellation()
        result.entries.sort {
            if $0.folder != $1.folder { return $0.folder }
            return $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
        return result
    }

    private func enumerate(
        _ folder: String, budget: inout Int, accept: (WorkspaceFilesEntry) -> Bool
    ) throws {
        let descriptor = try openItem(folder, directoryOnly: true)
        guard let stream = fdopendir(descriptor) else {
            let failure = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(descriptor)
            throw failure
        }
        defer { closedir(stream) }
        while budget > 0 {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                return
            }
            let count = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: &item.pointee.d_name) {
                String(bytes: $0.prefix(count), encoding: .utf8)
            }
            guard let name, name != ".", name != "..", name != ".git" else { continue }
            budget -= 1
            var kind = Int32(item.pointee.d_type)
            // Some mounted filesystems return DT_UNKNOWN even for ordinary files.
            if kind == DT_UNKNOWN {
                var info = stat()
                guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
                if info.st_mode & S_IFMT == S_IFDIR { kind = DT_DIR }
                if info.st_mode & S_IFMT == S_IFREG { kind = DT_REG }
            }
            guard kind == DT_DIR || kind == DT_REG else { continue }
            let path = folder.isEmpty ? name : folder + "/" + name
            if !accept(.init(path: path, folder: kind == DT_DIR)) { budget = 0 }
        }
    }

    func preview(_ path: String) async throws -> String {
        try Task.checkCancellation()
        let descriptor = try openItem(path)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw WorkspaceFilesError.unsupported
        }
        guard info.st_size <= 1_024 * 1_024 else { throw WorkspaceFilesError.tooLarge }
        let data = try handle.read(upToCount: Int(info.st_size) + 1) ?? Data()
        try Task.checkCancellation()
        guard data.count == info.st_size else { throw WorkspaceFilesError.changed }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw WorkspaceFilesError.unsupported
        }
        return text
    }

    func checkedPath(_ entry: WorkspaceFilesEntry) throws -> String {
        let descriptor = try openItem(entry.path)
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw WorkspaceFilesError.changed
        }
        let path = directory.appendingPathComponent(entry.path, isDirectory: false).path
        guard !Ghostty.Shell.containsControlCharacters(path) else { throw WorkspaceFilesError.unsafePath }
        return path
    }
}
