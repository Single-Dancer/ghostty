import Foundation

/// A reviewed destination is immutable, even if another tab or checkout
/// becomes active between confirmation and the end of a stop.
struct WorkspaceServiceTarget {
    struct Key: Hashable {
        let project: UUID
        let command: UUID
        let directoryIdentity: String

        // A same-volume rename changes the reviewed path, not the running service.
        init(project: UUID, command: UUID, root: WorkspaceFilesRoot) {
            self.project = project
            self.command = command
            directoryIdentity = root.statIdentity
        }
    }

    let project: WorkspaceProject
    let command: WorkspaceCommand
    let root: WorkspaceFilesRoot
    let tree: WorkspaceWorktree?
    private let projectRoot: WorkspaceFilesRoot
    var key: Key { .init(project: project.id, command: command.id, root: root) }

    init(project: WorkspaceProject, command: WorkspaceCommand, root: WorkspaceFilesRoot, tree: WorkspaceWorktree? = nil) throws {
        self.project = project
        self.command = command
        self.root = root
        self.tree = tree
        projectRoot = try WorkspaceFilesRoot(project.directory)
    }

    @MainActor
    func check(in catalog: WorkspaceCatalog, commands: WorkspaceCommandsStore) throws {
        if let error = commands.storageError { throw error }
        guard catalog.storageError == nil, projectRoot.isCurrent, root.isCurrent,
              try project.sessionDirectory(root.directory, in: catalog, worktree: tree).path == root.directory.path else {
            throw WorkspaceLaunchError.directoryChanged
        }
        // Reopening the command sheet captures a new root. An active service
        // still records which physical directory the original path referred to.
        for run in commands.runs where run.projectID == project.id && run.state.active {
            guard let existing = run.serviceTarget else { continue }
            if existing.root.directory == root.directory && existing.root != root ||
                existing.projectRoot.directory == projectRoot.directory && existing.projectRoot != projectRoot {
                throw WorkspaceLaunchError.directoryChanged
            }
        }
        guard command.kind == .start,
              commands.commands(for: project.id).contains(where: { $0.matches(command) }) else {
            throw WorkspaceCommandsError.changed
        }
    }
}

extension WorkspaceCommandRun {
    var serviceKey: WorkspaceServiceTarget.Key {
        .init(project: projectID, command: command.id, root: root)
    }

    var ownsLeader: Bool {
        guard let leader else { return false }
        return WorkspaceProcessID.read(leader.pid) == leader && getpgid(leader.pid) == leader.pid
    }

    func ready(in snapshot: WorkspaceServiceSnapshot) -> Bool {
        guard state == .running, let leader, snapshot.processes[leader] != nil, ownsLeader else { return false }
        guard let expected = command.expectedEndpoint else { return true }
        return snapshot.owns(expected, leader: leader)
    }

    func stopAndWait() async throws {
        guard state == .running, ownsLeader else { throw WorkspaceServiceError.unverified }
        stop()
        let deadline = ContinuousClock.now + .seconds(5)
        while state.active && stopFailure == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        guard state == .stopped else { throw WorkspaceServiceError.unverified }
    }
}

@MainActor
extension WorkspaceCommandsStore {
    func usesServiceDirectory(_ root: WorkspaceFilesRoot) -> Bool {
        let identity = root.statIdentity
        return reservations.contains { $0.directoryIdentity == identity } ||
            runs.contains { $0.command.kind == .start && $0.state.active && $0.root.statIdentity == identity }
    }

    func activeService(_ key: WorkspaceServiceTarget.Key) -> WorkspaceCommandRun? {
        runs.first { $0.command.kind == .start && $0.serviceKey == key && $0.state.active }
    }

    /// A launch that needs to wait for Git, a port probe or shutdown reserves
    /// the key. The final validation and spawn share one main-actor turn.
    func startService(
        _ target: WorkspaceServiceTarget, in catalog: WorkspaceCatalog,
        replacing old: WorkspaceCommandRun? = nil, occupant: WorkspaceCommandRun? = nil,
        validate: () throws -> Void = {}
    ) async throws -> WorkspaceCommandRun {
        let key = target.key
        guard reservations.insert(key).inserted else { throw WorkspaceCommandsError.busy }
        defer { reservations.remove(key) }
        return try await startReservedService(target, in: catalog, replacing: old, occupant: occupant, validate: validate)
    }

    /// Templates acquire their entire launch scope before creating any windows.
    func startReservedService(
        _ target: WorkspaceServiceTarget, in catalog: WorkspaceCatalog,
        replacing old: WorkspaceCommandRun? = nil, occupant: WorkspaceCommandRun? = nil,
        prerequisites: [WorkspaceCommandRun] = [],
        validate: () throws -> Void
    ) async throws -> WorkspaceCommandRun {
        let key = target.key
        guard reservations.contains(key) else { throw WorkspaceCommandsError.busy }
        try target.check(in: catalog, commands: self)
        try await target.tree?.validateGit(for: target.project.directory)
        var snapshot = try await checkPorts(target, prerequisites: prerequisites)
        try target.check(in: catalog, commands: self)
        try Task.checkCancellation()
        try validate()
        guard activeService(key) === old else { throw WorkspaceCommandsError.busy }
        if let stopping = old ?? occupant {
            guard let leader = stopping.leader, stopping.ownsLeader,
                  runs.contains(where: { $0 === stopping && $0.command.kind == .start }) else {
                throw WorkspaceServiceError.identity
            }
            if occupant != nil {
                guard let expected = target.command.expectedEndpoint,
                      snapshot.listeners(of: leader).contains(where: { $0.endpoints.contains(where: expected.conflicts) }) else {
                    throw WorkspaceServiceError.identity
                }
            }
            if let endpoint = target.command.expectedEndpoint, snapshot.conflicts(endpoint, excluding: leader) {
                throw WorkspaceServiceError.occupied(endpoint.port)
            }
            try await stopping.stopAndWait()
            try await target.tree?.validateGit(for: target.project.directory)
            snapshot = try await checkPorts(target, prerequisites: prerequisites)
        }
        try Task.checkCancellation()
        try target.check(in: catalog, commands: self)
        try validate()
        guard activeService(key) == nil else { throw WorkspaceCommandsError.busy }
        do {
            if let expected = target.command.expectedEndpoint, snapshot.conflicts(expected) {
                throw WorkspaceServiceError.occupied(expected.port)
            }
            let run = try spawn(target.command, projectID: key.project, root: target.root, target: target)
            serviceFailures[key] = nil
            return run
        } catch {
            serviceFailures[key] = .init(target: target, reason: error.localizedDescription)
            throw error
        }
    }

    private func checkPorts(
        _ target: WorkspaceServiceTarget, prerequisites: [WorkspaceCommandRun]
    ) async throws -> WorkspaceServiceSnapshot {
        guard target.command.expectedPort != nil || !prerequisites.isEmpty else { return .init() }
        let snapshot = try await serviceSnapshot()
        guard prerequisites.allSatisfy({ $0.ready(in: snapshot) }) else { throw WorkspaceServiceError.stopped }
        return snapshot
    }

    func serviceSnapshot(
        sources: [WorkspaceServiceSource] = [], origins: [WorkspaceProcessID: WorkspaceProcessIndex.Root] = [:]
    ) async throws -> WorkspaceServiceSnapshot {
        let leaders = runs.compactMap { $0.state.active && $0.command.kind == .start ? $0.leader : nil }
        return try await WorkspaceServiceProbe.shared.read(leaders: Set(leaders), sources: sources, origins: origins)
    }

    struct ServiceFailure {
        let id = UUID()
        let target: WorkspaceServiceTarget
        let reason: String
    }
}
