import Darwin
import Foundation

/// Snapshot the markers that affect Git discovery. Directory events are only a
/// wake-up signal: editing unrelated files must not launch another Git process.
struct WorkspaceGitWatch {
    private var markers: [String: Marker] = [:]
    private var registration: URL?
    var hasRegistration: Bool { registration != nil }

    init(directory: URL) {
        var folder = directory.resolvingSymlinksInPath()
        while true {
            track(folder)
            let candidate = folder.appendingPathComponent(".git", isDirectory: false)
            if track(candidate).exists {
                registration = candidate
                break
            }
            let parent = folder.deletingLastPathComponent()
            guard parent.path != folder.path else { break }
            folder = parent
        }
    }

    // Invalid HEAD or config prevents rev-parse itself from discovering the
    // checkout. Watch the metadata needed for recovery without validating or
    // reading the contents of the broken checkout.
    mutating func watchForRepair() {
        guard let registration else { return }
        if track(registration).isDirectory {
            include(git: registration, common: registration)
            return
        }
        guard let git = WorkspaceCheckoutIdentity.registeredDirectory(at: registration) else { return }
        let registrations = git.deletingLastPathComponent()
        guard registrations.lastPathComponent == "worktrees" else { return }
        if track(git).isDirectory {
            include(git: git, common: registrations.deletingLastPathComponent())
            return
        }
        // The main checkout may have moved. Its return doesn't touch the
        // linked worktree, so listen at the closest remaining ancestor.
        var parent = registrations
        while !track(parent).exists {
            let ancestor = parent.deletingLastPathComponent()
            guard ancestor.path != parent.path else { break }
            parent = ancestor
        }
    }

    mutating func include(git: URL, common: URL) {
        track(git)
        track(common)
        track(common.deletingLastPathComponent())
        track(common.appendingPathComponent("config"))
        track(git.appendingPathComponent("config.worktree"))
        track(git.appendingPathComponent("commondir"))
        track(git.appendingPathComponent("HEAD"))
        // In reftable repositories HEAD is a static compatibility placeholder.
        // Each linked checkout has its own table stack.
        let tables = git.appendingPathComponent("reftable", isDirectory: true)
        track(tables)
        track(tables.appendingPathComponent("tables.list"))
    }

    @discardableResult
    private mutating func track(_ url: URL) -> Marker {
        let path = url.path
        if let existing = markers[path] { return existing }
        let marker = Marker(path)
        markers[path] = marker
        return marker
    }

    var changed: Bool {
        markers.contains { Marker($0.key) != $0.value }
    }

    func waitForChange() async {
        let paths = markers.compactMap { $0.value.exists ? $0.key : nil }
        guard paths.count <= 24 else { return await waitForMetadata() }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var sources: [DispatchSourceFileSystemObject] = []
        for path in paths {
            guard let source = Self.source(for: path, notify: { continuation.yield() }) else {
                sources.forEach { $0.cancel() }
                continuation.finish()
                return await waitForMetadata()
            }
            sources.append(source)
        }
        defer {
            sources.forEach { $0.cancel() }
            continuation.finish()
        }
        // Cover atomic replacement between discovery and opening the watches.
        guard !changed else { return }
        for await _ in events {
            try? await Task.sleep(for: .milliseconds(75))
            if Task.isCancelled || changed { return }
        }
    }

    // Deep trees or files we cannot open must not exhaust descriptors or
    // prevent an initial read. Only recheck marker metadata in that case.
    private func waitForMetadata() async {
        while !Task.isCancelled && !changed {
            try? await Task.sleep(for: .milliseconds(350))
        }
    }

    private static func source(for path: String, notify: @escaping @Sendable () -> Void) -> DispatchSourceFileSystemObject? {
        let descriptor = open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.rename, .delete, .write, .attrib, .revoke],
            queue: .global(qos: .utility)
        )
        source.setEventHandler(handler: notify)
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private struct Marker: Equatable {
        let exists: Bool
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let seconds: Int
        let nanoseconds: Int
        var isDirectory: Bool { mode & S_IFMT == S_IFDIR }

        init(_ path: String) {
            var info = stat()
            exists = lstat(path, &info) == 0
            device = info.st_dev
            inode = info.st_ino
            mode = info.st_mode
            let directory = mode & S_IFMT == S_IFDIR
            seconds = directory ? 0 : info.st_mtimespec.tv_sec
            nanoseconds = directory ? 0 : info.st_mtimespec.tv_nsec
        }
    }
}
