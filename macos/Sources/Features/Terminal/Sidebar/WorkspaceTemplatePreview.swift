import Foundation

/// One preview authorizes at most one launch. Do not reuse it after even a
/// partial failure, since an earlier tab or service may already be running.
@MainActor
final class WorkspaceTemplatePreview {
    let template: WorkspaceTemplate
    let services: [WorkspaceCommand]
    let repositories: [String: WorkspaceSnapshot.Repository]
    private let root: WorkspaceFilesRoot
    private let catalog: WorkspaceCatalog
    private let commands: WorkspaceCommandsStore
    private let store: WorkspaceTemplateStore
    private(set) var consumed = false

    init(
        template: WorkspaceTemplate, store: WorkspaceTemplateStore,
        catalog: WorkspaceCatalog, commands: WorkspaceCommandsStore
    ) async throws {
        self.template = template
        self.store = store
        self.catalog = catalog
        self.commands = commands
        root = try template.checkedRoot(in: catalog)
        repositories = try await template.inspect()
        try Task.checkCancellation()
        services = try template.services(in: commands)
        try validate()
    }

    private func validate() throws {
        guard store.templates.contains(where: { $0.id == template.id }),
              try template.checkedRoot(in: catalog) == root else { throw WorkspaceTemplateError.changed }
        let current = try template.services(in: commands)
        // Swift string equality alone can equate different shell argument bytes.
        guard current == services, zip(current, services).allSatisfy({ $0.text.utf8.elementsEqual($1.text.utf8) }) else {
            throw WorkspaceCommandsError.changed
        }
        guard !commands.runs.contains(where: { run in
            run.root == root && run.state.active && template.serviceIDs.contains(run.command.id)
        }) else { throw WorkspaceCommandsError.busy }
    }

    func launch(
        open: ([UUID: Ghostty.SurfaceConfiguration]) throws -> Void
    ) async throws -> [WorkspaceCommandRun] {
        guard !consumed else { throw WorkspaceTemplateError.changed }
        consumed = true
        try validate()
        guard try await template.inspect() == repositories else { throw WorkspaceGitError.repositoryChanged }
        try Task.checkCancellation()
        try validate()
        try open(template.configurations(in: catalog))
        var started: [WorkspaceCommandRun] = []
        for service in services {
            do {
                guard store.templates.contains(where: { $0.id == template.id }),
                      try template.checkedRoot(in: catalog) == root else { throw WorkspaceTemplateError.changed }
                started.append(try commands.run(service, projectID: template.projectID, root: root))
            } catch {
                throw WorkspaceTemplateError.partial(started.count, service.name, error)
            }
        }
        return started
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

    fileprivate func inspect() async throws -> [String: WorkspaceSnapshot.Repository] {
        for checkout in layout.panes.compactMap(\.checkout) {
            try await checkout.worktree.validateGit(for: directory)
        }
        // Commands run at the project root even if all panes are in subfolders.
        let project = WorkspaceSnapshot.Pane(id: UUID(), title: nil, directory: directory,
                                             session: .init(projectID: projectID), checkout: nil, agent: nil)
        let actual = try await WorkspaceSnapshot.inspect(layout.panes + [project])
        for (path, saved) in layout.repositories where actual[path]?.identity != saved.identity {
            throw WorkspaceGitError.repositoryChanged
        }
        return actual
    }

    @MainActor
    func services(in store: WorkspaceCommandsStore) throws -> [WorkspaceCommand] {
        if let error = store.storageError, !serviceIDs.isEmpty { throw error }
        let definitions = store.commands(for: projectID)
        return try serviceIDs.map { id in
            guard let command = definitions.first(where: { $0.id == id }),
                  command.kind == .start, command.valid else { throw WorkspaceCommandsError.changed }
            return command
        }
    }
}
