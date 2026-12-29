import Foundation

/// One preview authorizes at most one launch. A newly appearing instance
/// is never substituted for a run the user agreed to start or reuse.
@MainActor
final class WorkspaceTemplatePreview {
    let template: WorkspaceTemplate
    let services: [WorkspaceCommand]
    let repositories: [String: WorkspaceSnapshot.Repository]
    private let watches: [WorkspaceGitWatch]
    private let retryScope: Set<UUID>?
    private let root: WorkspaceFilesRoot
    private let catalog: WorkspaceCatalog
    private let commands: WorkspaceCommandsStore
    private let store: WorkspaceTemplateStore
    private(set) var consumed = false
    private(set) var reuse: [UUID: UUID] = [:]
    private(set) var blocked: [UUID: String] = [:]
    private(set) var batch: WorkspaceServiceBatch?

    init(
        template: WorkspaceTemplate, store: WorkspaceTemplateStore,
        catalog: WorkspaceCatalog, commands: WorkspaceCommandsStore,
        retrying: WorkspaceServiceBatch? = nil
    ) async throws {
        if let retrying, retrying.template.id != template.id || !retrying.canRetry {
            throw WorkspaceTemplateError.changed
        }
        self.template = template
        self.store = store
        self.catalog = catalog
        self.commands = commands
        retryScope = retrying?.retryScope
        let remaining = retrying?.retryIDs
        root = try template.checkedRoot(in: catalog)
        (repositories, watches) = try await template.inspect()
        services = try template.services(in: commands, including: retryScope)
        let snapshot = try await scan()
        try validate()
        for (index, command) in services.enumerated() {
            let key = key(for: command)
            if commands.reservations.contains(key) {
                blocked[command.id] = WorkspaceCommandsError.busy.localizedDescription
            } else if let run = commands.activeService(key) {
                if run.command.matches(command), run.ready(in: snapshot) {
                    reuse[command.id] = run.instanceID
                } else {
                    blocked[command.id] = WorkspaceCommandsError.busy.localizedDescription
                }
            } else if remaining?.contains(command.id) == false {
                // A previously successful prerequisite may be reused, never replayed.
                blocked[command.id] = localized("Stopped, replaced or unverified")
            } else if let endpoint = command.expectedEndpoint,
                      snapshot.conflicts(endpoint) || services.prefix(index).contains(where: {
                          $0.expectedEndpoint.map(endpoint.conflicts) == true
                      }) {
                blocked[command.id] = WorkspaceServiceError.occupied(endpoint.port).localizedDescription
            }
            if prerequisites(command).contains(where: { blocked[$0] != nil }) {
                blocked[command.id] = localized("A prerequisite is blocked.")
            }
        }
    }

    func prerequisites(_ command: WorkspaceCommand) -> [UUID] {
        template.dependencies?[command.id] ?? []
    }

    private func key(for command: WorkspaceCommand) -> WorkspaceServiceTarget.Key {
        .init(project: template.projectID, command: command.id, root: root)
    }

    private func scan() async throws -> WorkspaceServiceSnapshot {
        if services.contains(where: { $0.expectedPort != nil || commands.activeService(key(for: $0)) != nil }) {
            return try await commands.serviceSnapshot()
        }
        return .init()
    }

    private func validate() throws {
        try Task.checkCancellation()
        guard store.templates.contains(where: { $0.id == template.id }),
              try template.checkedRoot(in: catalog) == root else { throw WorkspaceTemplateError.changed }
        let current = try template.services(in: commands, including: retryScope)
        guard current.count == services.count, zip(current, services).allSatisfy({ $0.matches($1) }) else {
            throw WorkspaceCommandsError.changed
        }
        // Git discovery may have finished before a port probe or shutdown yielded.
        guard !watches.contains(where: \.changed) else { throw WorkspaceGitError.repositoryChanged }
    }

    private func start(openWindow: () throws -> Void) async throws -> [WorkspaceCommandRun] {
        guard !consumed, blocked.isEmpty else { throw WorkspaceTemplateError.changed }
        consumed = true
        try validate()
        guard try await template.inspect().repositories == repositories else { throw WorkspaceGitError.repositoryChanged }
        let snapshot = try await scan()
        try validate()
        var pending = Set<WorkspaceServiceTarget.Key>()
        for command in services {
            let key = key(for: command)
            let active = commands.activeService(key)
            guard active?.instanceID == reuse[command.id], !commands.reservations.contains(key) else {
                throw WorkspaceCommandsError.busy
            }
            if let active {
                guard active.ready(in: snapshot) else { throw WorkspaceTemplateError.changed }
            } else {
                if let endpoint = command.expectedEndpoint, snapshot.conflicts(endpoint) {
                    throw WorkspaceServiceError.occupied(endpoint.port)
                }
                pending.insert(key)
            }
        }
        // Reserve all new runs in the same main-actor turn as confirmation.
        // Opening a window starts its agents, so a later per-service lock is too late.
        commands.reservations.formUnion(pending)
        defer { commands.reservations.subtract(pending) }
        try openWindow()
        return try await execute(pending: &pending)
    }

    func launch(
        open: ([UUID: Ghostty.SurfaceConfiguration]) throws -> Void
    ) async throws -> [WorkspaceCommandRun] {
        guard retryScope == nil else { throw WorkspaceTemplateError.changed }
        return try await start {
            let configurations = try template.configurations(in: catalog)
            try validate()
            try open(configurations)
        }
    }

    func launchServices() async throws -> [WorkspaceCommandRun] {
        guard !services.isEmpty else { throw WorkspaceTemplateError.invalid }
        return try await start {}
    }

    private func execute(pending: inout Set<WorkspaceServiceTarget.Key>) async throws -> [WorkspaceCommandRun] {
        guard !services.isEmpty else { return [] }
        let result = WorkspaceServiceBatch(template, services: services)
        batch = result
        commands.recordLaunch(result)
        defer { result.launching = false }
        var started: [WorkspaceCommandRun] = []
        for (index, command) in services.enumerated() {
            try checkCancellation(result)
            let key = key(for: command)
            defer {
                if pending.remove(key) != nil { commands.reservations.remove(key) }
            }
            let dependencies = prerequisites(command)
            do {
                let required = try runs(dependencies, in: result)
                try validate()
                guard try await template.inspect().repositories == repositories else { throw WorkspaceGitError.repositoryChanged }
                if let approved = reuse[command.id] {
                    let snapshot = try await commands.serviceSnapshot()
                    try checkCancellation(result)
                    try validate()
                    guard required.allSatisfy({ $0.ready(in: snapshot) }) else { throw WorkspaceServiceError.stopped }
                    guard let existing = commands.activeService(key), existing.instanceID == approved, existing.ready(in: snapshot) else {
                        throw WorkspaceTemplateError.changed
                    }
                    result.record(existing, at: index, reused: true)
                    continue
                }
                guard let project = catalog.projects.first(where: { $0.id == template.projectID }) else {
                    throw WorkspaceLaunchError.directoryChanged
                }
                let target = try WorkspaceServiceTarget(project: project, command: command, root: root)
                let run = try await commands.startReservedService(target, in: catalog, prerequisites: required) {
                    try self.checkCancellation(result)
                    try self.validate()
                }
                result.record(run, at: index, reused: false)
                started.append(run)
                if command.expectedPort != nil {
                    try await waitForListener(run, batch: result)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch WorkspaceServiceError.stopped where !dependencies.isEmpty && result.entries[index].instance == nil {
                // The prerequisite can exit while the final port probe is in flight.
                result.entries[index].blocked = true
            } catch {
                if result.entries[index].failure == nil { result.entries[index].failure = error.localizedDescription }
            }
        }
        return started
    }

    private func checkCancellation(_ batch: WorkspaceServiceBatch) throws {
        try Task.checkCancellation()
        if batch.cancelled { throw CancellationError() }
    }

    private func runs(_ ids: [UUID], in result: WorkspaceServiceBatch) throws -> [WorkspaceCommandRun] {
        try ids.map { id in
            guard let entry = result.entries.first(where: { $0.id == id }), entry.failure == nil, !entry.blocked,
                  let run = result.run(for: entry, in: commands), run.state == .running else {
                throw WorkspaceServiceError.stopped
            }
            return run
        }
    }

    private func waitForListener(_ run: WorkspaceCommandRun, batch: WorkspaceServiceBatch) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while run.state == .running {
            try checkCancellation(batch)
            if run.ready(in: try await commands.serviceSnapshot()) { return }
            guard ContinuousClock.now < deadline else { throw WorkspaceServiceError.notReady }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw WorkspaceServiceError.stopped
    }
}

extension WorkspaceTemplate {
    @MainActor
    func configurations(in catalog: WorkspaceCatalog) throws -> [UUID: Ghostty.SurfaceConfiguration] {
        _ = try checkedRoot(in: catalog)
        var configs = try layout.configurations(resuming: [], in: catalog)
        for pane in layout.panes {
            guard let tool = agents[pane.id] else { continue }
            guard let executable = Bundle.main.executablePath else { throw WorkspaceLaunchError.missingExecutable }
            guard var config = configs[pane.id] else { throw WorkspaceTemplateError.invalid }
            config.inheritedWorkspaceProjectID = nil
            config.workspaceProjectDirectory = directory
            config.workspaceAgent = tool
            config.command = try tool.command(executable: executable, expectedRoot: WorkspaceFilesRoot(pane.directory))
            configs[pane.id] = config
        }
        return configs
    }

    fileprivate func inspect() async throws -> (repositories: [String: WorkspaceSnapshot.Repository], watches: [WorkspaceGitWatch]) {
        for checkout in layout.panes.compactMap(\.checkout) {
            try await checkout.worktree.validateGit(for: directory)
        }
        // Commands run at the project root even if all panes are in subfolders.
        let project = WorkspaceSnapshot.Pane(id: UUID(), title: nil, directory: directory,
                                             session: .init(projectID: projectID), checkout: nil, agent: nil)
        let actual = try await WorkspaceSnapshot.inspectWithWatches(layout.panes + [project])
        for (path, saved) in layout.repositories where actual.repositories[path]?.identity != saved.identity {
            throw WorkspaceGitError.repositoryChanged
        }
        return actual
    }

    @MainActor
    func services(in store: WorkspaceCommandsStore, including scope: Set<UUID>? = nil) throws -> [WorkspaceCommand] {
        if let error = store.storageError, !serviceIDs.isEmpty { throw error }
        let definitions = store.commands(for: projectID)
        return try orderedServices().filter { scope?.contains($0) ?? true }.map { id in
            guard let command = definitions.first(where: { $0.id == id }),
                  command.kind == .start, command.valid else { throw WorkspaceCommandsError.changed }
            return command
        }
    }
}
