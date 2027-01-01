import AppKit

extension WorkspaceSnapshot {
    @MainActor
    static func capture(name: String, from model: TerminalSidebarModel) async throws -> Self {
        let windows = model.windowTabs
        guard let selected = windows.firstIndex(where: { $0 === model.current }) else {
            throw WorkspaceSnapshotError.windowUnavailable
        }
        let catalog = WorkspaceCatalog.shared
        guard catalog.storageError == nil else { throw WorkspaceCatalog.DirectoryError.storageUnavailable }
        let tabs = try windows.map { tab -> Tab in
            guard let window = tab.window, let controller = window.terminalController,
                  let root = controller.surfaceTree.root, let first = controller.surfaceTree.first else {
                throw WorkspaceSnapshotError.windowUnavailable
            }
            let zoomed = controller.surfaceTree.zoomed.flatMap { root.path(to: $0) }
            return Tab(title: controller.titleOverride, color: window.tabColor, root: try capture(root, catalog: catalog),
                       focused: controller.focusedSurface?.id ?? first.id, zoomed: zoomed)
        }
        let panes = tabs.flatMap { $0.root.panes }
        let projectIDs = Set(panes.compactMap(\.session.projectID) + panes.compactMap { $0.agent?.projectID })
        let groups = Set(panes.compactMap(\.session.groupID) + panes.compactMap { $0.agent?.groupID })
        let projects = catalog.projects.filter { projectIDs.contains($0.id) }.map { project in
            Project(id: project.id, directory: project.directory, name: project.name,
                    groups: (project.groups ?? []).filter { groups.contains($0.id) })
        }
        let canvas = model.windowCanvasLayout
        let repositories = try await inspect(panes)
        return Self(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), created: Date(),
                    selectedTab: selected, tabs: tabs, projects: projects, repositories: repositories, canvas: canvas)
    }

    @MainActor
    private static func capture(_ node: Tree.Node, catalog: WorkspaceCatalog) throws -> Node {
        switch node {
        case .split(let split):
            return .split(split.direction, split.ratio, try capture(split.left, catalog: catalog),
                          try capture(split.right, catalog: catalog))
        case .leaf(let surface):
            guard let path = surface.pwd, path.hasPrefix("/"), !path.contains("\0") else {
                throw WorkspaceSnapshotError.missingDirectory
            }
            let directory = try WorkspaceCatalog.checkedDirectory(URL(fileURLWithPath: path))
            var membership = surface.workspaceSession
            let project = catalog.projects.first { $0.id == membership.projectID }
            membership.projectID = project?.id
            membership.groupID = project?.group(membership.groupID)?.id
            let active = surface.workspaceAgent
            let pending = surface.pendingWorkspaceLaunch
            let restoration = pending?.restoration
            let saved = restoration?.agent
            let agent = (active?.tool ?? pending?.workspaceAgent ?? saved?.tool).map { tool -> Agent in
                let launchID = active?.launchProjectID ?? saved?.projectID ?? pending?.workspaceSession.projectID
                let launch = catalog.projects.first { $0.id == launchID }
                let group = launch?.group(active?.launchGroupID ?? saved?.groupID ?? pending?.workspaceSession.groupID)
                return Agent(tool: tool, projectID: launch?.id, groupID: group?.id,
                             sessionID: saved == nil ? active?.resumableID ?? pending?.workspaceResumeID : nil)
            }
            var deferred: DeferredReference?
            if let restoration, saved != nil || restoration.workspacePersistent != nil {
                let blocked = surface.restoreUnconfirmed || surface.restoreInvalidated
                deferred = DeferredReference(conversation: saved?.sessionID,
                                             proof: blocked ? nil : restoration.persistentProof,
                                             directory: restoration.directory)
            }
            // Automatic titles may include user input, including passwords.
            return .pane(Pane(id: surface.id, title: surface.titleOverride, directory: directory, session: membership,
                              checkout: surface.workspaceCheckout, agent: agent,
                              persistent: surface.workspacePersistent, deferred: deferred))
        }
    }

    static func inspect(_ panes: [Pane]) async throws -> [String: Repository] {
        try await inspectWithWatches(panes).repositories
    }

    static func inspectWithWatches(_ panes: [Pane]) async throws -> (repositories: [String: Repository], watches: [WorkspaceGitWatch]) {
        var repositories = [String: Repository]()
        var seen = Set<String>()
        var watches = [WorkspaceGitWatch]()
        for pane in panes where seen.insert(pane.directory.path).inserted {
            try Task.checkCancellation()
            let path = pane.directory.path
            guard pane.directory.isFileURL, path.hasPrefix("/"), !path.contains("\0"),
                  pane.directory.resolvingSymlinksInPath().path == path else { throw WorkspaceLaunchError.directoryChanged }
            var watch = WorkspaceGitWatch(directory: pane.directory)
            if let context = try await WorkspaceGitContext.read(in: pane.directory, watch: &watch) {
                let identity = try WorkspaceCheckoutIdentity(context.root)
                repositories[path] = Repository(root: context.root, identity: identity, head: context.head.label)
            }
            watches.append(watch)
        }
        guard !watches.contains(where: \.changed) else { throw WorkspaceGitError.repositoryChanged }
        return (repositories, watches)
    }

    func branchChanges(comparedTo current: [String: Repository]) throws -> [String] {
        var changes: [String] = []
        for path in Set(panes.map { $0.directory.path }).sorted() {
            let saved = repositories[path]
            let actual = current[path]
            guard saved?.identity == actual?.identity else { throw WorkspaceGitError.repositoryChanged }
            if let saved, let actual, saved.head != actual.head {
                let line = "\(actual.root.path)\n\(saved.head) → \(actual.head)"
                if !changes.contains(line) { changes.append(line) }
            }
        }
        return changes
    }
}
