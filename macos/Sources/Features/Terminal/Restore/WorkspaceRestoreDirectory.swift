import Foundation
import Combine
import os

/// Filesystem evidence belongs to a verified location, never to a path that
/// merely happens to be reachable during the next launch.
struct WorkspaceRestoreDirectory: Codable, Equatable, Sendable {
    let path: String
    let identity: WorkspaceCheckoutIdentity.Directory
    let repository: WorkspaceSnapshot.Repository?

    // Accept only the standard macOS aliases, and only when realpath
    // confirms the entire spelling. A user-created symlink is never followed.
    static func physicalPath(_ path: String) -> String {
        for prefix in ["/tmp", "/var", "/etc"] where path == prefix || path.hasPrefix(prefix + "/") {
            return "/private" + path
        }
        return path
    }

    static func inspect(_ path: String) async throws -> Self {
        try await observe(path).directory
    }

    struct Observation: Sendable {
        let directory: WorkspaceRestoreDirectory
        let watch: WorkspaceGitWatch
    }

    static func observe(_ path: String) async throws -> Observation {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw WorkspaceLaunchError.directoryChanged }
        guard let physical = realpath(path, nil) else {
            if errno == EACCES || errno == EPERM { throw Failure.permissionDenied }
            if errno == ELOOP { throw Failure.symlinkReplaced }
            throw Failure.missing
        }
        defer { free(physical) }
        let path = physicalPath(path)
        guard String(cString: physical) == path else { throw WorkspaceLaunchError.directoryChanged }
        // Foundation uses /tmp for URL comparisons even when the descriptor
        // must be opened through /private/tmp with O_NOFOLLOW_ANY.
        let canonical = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        let identity = try WorkspaceCheckoutIdentity.Directory(canonical)
        var watch = WorkspaceGitWatch(directory: canonical)
        let context = try await WorkspaceGitContext.read(in: canonical, watch: &watch)
        let repository = try context.map {
            WorkspaceSnapshot.Repository(root: $0.root, identity: try WorkspaceCheckoutIdentity($0.root), head: $0.head.label)
        }
        guard !watch.changed, try WorkspaceCheckoutIdentity.Directory(canonical) == identity else {
            throw WorkspaceLaunchError.directoryChanged
        }
        return Observation(directory: Self(path: path, identity: identity, repository: repository), watch: watch)
    }

    // A branch switch is a metadata update. Replacing the directory or
    // worktree under a running shell must never silently rebind it.
    func canReplace(_ previous: Self?) -> Bool {
        guard let previous else { return true }
        return path == previous.path && identity == previous.identity &&
            repository?.identity == previous.repository?.identity
    }

    struct BranchChange: LocalizedError, Equatable {
        let previous: String
        let current: WorkspaceRestoreDirectory

        var errorDescription: String? {
            guard let repository = current.repository else { return nil }
            return "\(previous) → \(repository.head)"
        }
    }

    enum Failure: LocalizedError, Equatable {
        case volumeOffline(volumeName: String), volumeReplaced(volumeName: String)
        case permissionDenied, missing, symlinkReplaced, directoryReplaced, worktreeReplaced

        var isPermanent: Bool {
            switch self {
            case .symlinkReplaced, .directoryReplaced, .worktreeReplaced: return true
            case .volumeOffline, .volumeReplaced, .permissionDenied, .missing: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .volumeOffline(let name): return localized("Connect the volume “\(name)” and retry.")
            case .volumeReplaced(let name): return localized("A different volume is mounted at “\(name)”.")
            case .permissionDenied: return localized("Permission to access the directory was denied.")
            case .missing: return localized("The saved directory is missing.")
            case .symlinkReplaced: return localized("A symbolic link replaced the saved path.")
            case .directoryReplaced: return localized("The saved directory was replaced.")
            case .worktreeReplaced: return localized("The saved Git worktree was replaced.")
            }
        }
    }

    private var volumeName: String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        return path.dropFirst("/Volumes/".count).split(separator: "/").first.map(String.init)
    }

    func isOnVolume(at mount: URL) -> Bool {
        let root = Self.physicalPath(mount.path)
        return path == root || path.hasPrefix(root + "/")
    }

    func volumeFailure(current: String) -> Failure? {
        guard current != identity.volume else { return nil }
        return .volumeReplaced(volumeName: volumeName ?? "/")
    }

    func pathFailure(_ code: Int32) -> Failure {
        switch code {
        case EPERM, EACCES: return .permissionDenied
        case ELOOP: return .symlinkReplaced
        case ENOTDIR:
            var info = stat()
            if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK { return .symlinkReplaced }
            return .directoryReplaced
        default: return .missing
        }
    }

    private func verifyMount() throws {
        guard let volumeName else { return }
        let mount = URL(fileURLWithPath: "/Volumes/" + volumeName, isDirectory: true)
        var mounted = stat()
        guard lstat(mount.path, &mounted) == 0 else {
            if errno == ENOENT { throw Failure.volumeOffline(volumeName: volumeName) }
            throw pathFailure(errno)
        }
        guard mounted.st_mode & S_IFMT != S_IFLNK else { throw Failure.symlinkReplaced }
        var parent = stat()
        // An empty mount point can outlive the disk.
        if lstat("/Volumes", &parent) == 0, mounted.st_dev == parent.st_dev {
            throw Failure.volumeOffline(volumeName: volumeName)
        }
        if let uuid = try mount.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
           let failure = volumeFailure(current: uuid) { throw failure }
    }

    func openVerified(accepting change: BranchChange? = nil) async throws -> FileHandle {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw Failure.missing }
        try verifyMount()
        // Pin the directory before Git inspection so a replaced checkout cannot redirect a launch.
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw pathFailure(errno) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw pathFailure(errno) }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let volume = try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else {
            throw Failure.missing
        }
        if let failure = volumeFailure(current: volume) { throw failure }
        guard identity.matches(info) else { throw Failure.directoryReplaced }
        let current = try await Self.inspect(path)
        if let failure = volumeFailure(current: current.identity.volume) { throw failure }
        guard current.identity == identity else { throw Failure.directoryReplaced }
        guard current.repository?.identity == repository?.identity else { throw Failure.worktreeReplaced }
        if let before = repository?.head, current.repository?.head != before {
            let actual = BranchChange(previous: before, current: current)
            guard change == actual else { throw actual }
        }
        var named = stat()
        guard lstat(path, &named) == 0 else { throw pathFailure(errno) }
        guard named.st_mode & S_IFMT != S_IFLNK else { throw Failure.symlinkReplaced }
        guard named.st_dev == info.st_dev, named.st_ino == info.st_ino,
              try WorkspaceCheckoutIdentity.Directory(url.resolvingSymlinksInPath()) == identity else {
            throw Failure.directoryReplaced
        }
        return handle
    }
}

extension WorkspacePaneRecord {
    @MainActor
    func verifyUnconfirmedShell(
        mounted: Bool, path: String?, accepting change: WorkspaceRestoreDirectory.BranchChange? = nil
    ) async throws {
        guard !mounted, kind == .shell, workspacePersistent == nil else { throw WorkspaceRestoreError.uncertain }
        guard let directory, directory.path == path else { throw WorkspaceRestoreDirectory.Failure.missing }
        _ = try await directory.openVerified(accepting: change)
        // The old IO thread may already have forked. Neither a vacant
        // view nor a valid directory proves that the command was never sent.
        throw WorkspaceRestoreError.uncertain
    }
}

extension WorkspaceRestoreDirectory {
    @MainActor
    static func verifyProcess(_ model: Ghostty.Surface, path: String) async throws -> WorkspaceProcessID {
        // Most local shells are ready within the first few milliseconds.
        // Only use the longer polling interval for slower launch scripts.
        for attempt in 0..<53 {
            if let foreground = model.foregroundPID, let pid = pid_t(exactly: foreground), pid > 1 {
                var buffer = [CChar](repeating: 0, count: 4096)
                if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0,
                   ["/bin/zsh", "/bin/bash", "/opt/homebrew/bin/zsh", "/usr/local/bin/zsh",
                    "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"].contains(String(cString: buffer)),
                   WorkspaceServiceProbe.directory(of: pid) == path, let process = WorkspaceProcessID.read(pid) {
                    return process
                }
            }
            try await Task.sleep(for: .milliseconds(attempt < 3 ? 2 << attempt : 20))
        }
        throw WorkspaceRestoreError.uncertain
    }
}

/// Coalesce observations only. Launch always obtains a fresh descriptor
/// independently, so a queued slow disk cannot delay the selected pane.
actor WorkspaceDirectoryObservations {
    static let shared = WorkspaceDirectoryObservations()
    private var requests = [String: Task<WorkspaceRestoreDirectory.Observation, Error>]()
    private var readers = [String: Set<UUID>]()
    private var active = Set<String>()
    private var waiting = [(volume: String, ready: CheckedContinuation<Void, Never>)]()

    func inspect(_ path: String) async throws -> WorkspaceRestoreDirectory {
        try await observe(path).directory
    }

    func observe(_ path: String) async throws -> WorkspaceRestoreDirectory.Observation {
        try Task.checkCancellation()
        let key = WorkspaceRestoreDirectory.physicalPath(path)
        // A rapid mode toggle may re-subscribe before the cancelled
        // observation has released its volume slot.
        if let prior = requests[key], prior.isCancelled {
            _ = await prior.result
            try Task.checkCancellation()
        }
        let token = UUID()
        readers[key, default: []].insert(token)
        let operation = requests[key] ?? enqueue(key)
        defer { release(token, for: key) }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            Task { await self.release(token, for: key) }
        }
    }

    private func release(_ token: UUID, for key: String) {
        guard readers[key]?.remove(token) != nil, readers[key]?.isEmpty == true else { return }
        readers[key] = nil
        requests[key]?.cancel()
    }

    private func enqueue(_ key: String) -> Task<WorkspaceRestoreDirectory.Observation, Error> {
        let operation = Task {
            let volume = key.hasPrefix("/Volumes/") ? String(key.dropFirst(9).prefix { $0 != "/" }) : "/"
            if active.count >= 2 || active.contains(volume) {
                await withCheckedContinuation { waiting.append((volume, $0)) }
            }
            active.insert(volume)
            defer {
                requests[key] = nil
                active.remove(volume)
                if let next = waiting.firstIndex(where: { !active.contains($0.volume) }) {
                    let entry = waiting.remove(at: next)
                    active.insert(entry.volume)
                    entry.ready.resume()
                }
            }
            try Task.checkCancellation()
            return try await WorkspaceRestoreDirectory.observe(key)
        }
        requests[key] = operation
        return operation
    }
}

extension WorkspaceRestoreDirectory {
    /// AppKit's final save is synchronous. All dirty paths share one bounded
    /// wait, including any ongoing observations started before termination.
    static func finalObservations(_ paths: [String: WorkspaceGitWatch?]) -> [String: Self] {
        let completed = OSAllocatedUnfairLock(initialState: [String: Self]())
        let group = DispatchGroup()
        let tasks = paths.map { path, watch in
            group.enter()
            return Task.detached(priority: .userInitiated) {
                defer { group.leave() }
                guard watch?.changed != false else { return }
                do {
                    let directory = try await WorkspaceDirectoryObservations.shared.inspect(path)
                    completed.withLock { $0[path] = directory }
                } catch {
                    AppDelegate.logger.info("Final workspace directory could not be verified")
                }
            }
        }
        if group.wait(timeout: .now() + .seconds(1)) == .timedOut {
            tasks.forEach { $0.cancel() }
            AppDelegate.logger.info("Final workspace directory verification timed out")
        }
        return completed.withLock { $0 }
    }
}

extension Ghostty.SurfaceView {
    // Restore shells intentionally skip startup files and thus cannot
    // depend on an OSC 7 hook. Read the original shell, never a foreground job.
    func observeShellSubmissions(_ model: Ghostty.Surface) {
        model.willSubmit = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
                guard let self, self.restoreObservation != nil else { return }
                self.refreshRestoredDirectory()
            }
        }
    }

    func refreshRestoredDirectory() {
        guard let shell = restoredShell, shell == WorkspaceProcessID.read(shell.pid),
              let path = WorkspaceServiceProbe.directory(of: shell.pid), path != pwd,
              shell == WorkspaceProcessID.read(shell.pid) else { return }
        pwd = path
    }

    func observeRestoreDirectory() {
        guard restoreObservation == nil else { return }
        // Pending -> ready must produce an event even when pwd stays put.
        restoreObservation = $pwd.combineLatest($pendingWorkspaceLaunch)
            .map { path, launch in launch == nil ? path.map(WorkspaceRestoreDirectory.physicalPath) : nil }
            .removeDuplicates()
            .sink { [weak self] path in self?.observeRestorePath(path) }
    }

    func stopObservingRestoreDirectory() {
        restoreObservation = nil
        restoreDirectoryTask?.cancel()
        restoreDirectoryTask = nil
        restoreGitWatch = nil
    }

    private func observeRestorePath(_ path: String?) {
        restoreDirectoryTask?.cancel()
        restoreGitWatch = nil
        guard let path else { return }
        if restoreDirectory?.path != path { restoreDirectory = nil }
        restoreDirectoryTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let result = try await WorkspaceDirectoryObservations.shared.observe(path)
                    guard !Task.isCancelled, self?.restoreObservation != nil,
                          result.directory.canReplace(self?.restoreDirectory) else { return }
                    self?.restoreGitWatch = result.watch
                    if self?.restoreDirectory != result.directory {
                        self?.restoreDirectory = result.directory
                        WorkspaceRestore.shared?.changed()
                    }
                    guard result.directory.repository != nil else { return }
                    await result.watch.waitForChange()
                } catch {
                    if !Task.isCancelled { AppDelegate.logger.info("Workspace directory could not be verified") }
                    return
                }
            }
        }
    }

    static func prepareRestoreDirectoriesForQuit(_ views: [Ghostty.SurfaceView]) {
        var watches = [String: WorkspaceGitWatch?]()
        var targets = [(Ghostty.SurfaceView, String)]()
        for view in views where view.pendingWorkspaceLaunch == nil {
            view.refreshRestoredDirectory()
            guard let pwd = view.workspaceAgent?.directory.path ?? view.pwd else { continue }
            let path = WorkspaceRestoreDirectory.physicalPath(pwd)
            targets.append((view, path))
            // When several panes share a directory, a single missing
            // observation is enough to require a fresh sample.
            let watch = view.restoreDirectory?.path == path ? view.restoreGitWatch : nil
            if watch == nil || !watches.keys.contains(path) { watches.updateValue(watch, forKey: path) }
        }
        let locations = WorkspaceRestoreDirectory.finalObservations(watches)
        for (view, path) in targets {
            guard let location = locations[path] else { continue }
            if view.restoreDirectory?.path != path || location.canReplace(view.restoreDirectory) {
                view.restoreDirectory = location
            }
        }
    }
}
