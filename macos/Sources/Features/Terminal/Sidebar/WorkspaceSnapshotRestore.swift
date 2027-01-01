import AppKit
import GhosttyKit

extension WorkspaceSnapshot.Pane {
    @MainActor
    func configuration(resuming: Bool, in projects: [WorkspaceProject]) throws -> Ghostty.SurfaceConfiguration {
        guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.path.contains("\0"),
              try WorkspaceCatalog.checkedDirectory(directory).path == directory.path,
              FileManager.default.isReadableFile(atPath: directory.path) else { throw WorkspaceLaunchError.directoryChanged }
        if let id = session.projectID {
            guard let project = projects.first(where: { $0.id == id }),
                  project.group(session.groupID)?.id == session.groupID else { throw WorkspaceGroupError.changed }
        }
        if let checkout { try checkout.worktree.validate(for: checkout.projectDirectory) }
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = directory.path
        // nil inherits global startup input and could submit it once per pane.
        config.initialInput = ""
        config.workspaceSession = session
        config.workspaceTitle = title
        if let deferred {
            guard !resuming, (agent == nil) != (persistent == nil),
                  deferred.directory.map({ $0.path == WorkspaceRestoreDirectory.physicalPath(directory.path) }) ?? true
            else { throw WorkspaceSnapshotError.invalid }
            config.inheritWorkspaceCheckout(checkout)
            config.restoration = WorkspacePaneRecord(copying: self, reference: deferred)
            return config
        }
        if let persistent {
            guard agent == nil, !resuming else { throw WorkspaceSnapshotError.invalid }
            config.workspacePersistent = persistent
            config.connectPersistent = true
        }
        guard resuming else {
            config.inheritWorkspaceCheckout(checkout)
            return config
        }

        guard let agent, let sessionID = agent.sessionID,
              let project = projects.first(where: { $0.id == agent.projectID }),
              checkout == nil || (checkout?.projectID == project.id && checkout?.projectDirectory.path == project.directory.path)
        else { throw WorkspaceLaunchError.directoryChanged }
        try WorkspaceConversationRegistry.shared.requireAvailable(agent.tool, sessionID: sessionID)
        guard let executable = Bundle.main.executablePath else { throw WorkspaceLaunchError.missingExecutable }
        // The original launch project may differ from today's sidebar group.
        // Validate against the launch root before restoring sidebar membership.
        config.workingDirectory = try project.sessionDirectory(directory, worktree: checkout?.worktree).path
        config.workspaceSession = WorkspaceSession(projectID: project.id, groupID: agent.groupID)
        config.workspaceProjectDirectory = project.directory
        config.workspaceWorktree = checkout?.worktree
        config.workspaceAgent = agent.tool
        config.workspaceResumeID = sessionID
        config.command = try agent.tool.command(executable: executable, resumeID: sessionID)
        return config
    }
}

extension WorkspaceSnapshot.Node {
    @MainActor
    func materialize(
        using create: (WorkspaceSnapshot.Pane) throws -> Ghostty.SurfaceView
    ) throws -> WorkspaceSnapshot.Tree.Node {
        switch self {
        case .pane(let pane):
            return .leaf(view: try create(pane))
        case .split(let direction, let ratio, let left, let right):
            return .split(.init(direction: direction, ratio: ratio,
                                left: try left.materialize(using: create), right: try right.materialize(using: create)))
        }
    }
}

extension WorkspaceSnapshot {
    struct Confirmation: Equatable {
        let branches: [String]
        let restoringGroups: Bool

        var required: Bool { !branches.isEmpty || restoringGroups }

        var message: String {
            var lines: [String] = []
            if !branches.isEmpty {
                lines.append(localized("Branches changed. Open on the current branches without switching?"))
                lines.append(contentsOf: branches)
            }
            if restoringGroups { lines.append(localized("Missing projects and task groups will be added back to the sidebar.")) }
            return lines.joined(separator: "\n\n")
        }
    }

    @MainActor
    func configurations(resuming ids: Set<UUID>, in catalog: WorkspaceCatalog) throws -> [UUID: Ghostty.SurfaceConfiguration] {
        try validate()
        guard catalog.storageError == nil else { throw WorkspaceCatalog.DirectoryError.storageUnavailable }
        let projects = try merging(into: catalog.projects)
        var seen = Set<String>()
        var results = [UUID: Ghostty.SurfaceConfiguration]()
        for (index, tab) in tabs.enumerated() {
            for (split, pane) in tab.root.panes.enumerated() {
                if pane.deferred == nil { try pane.persistent?.requireNoLocalClient() }
                var config = try pane.configuration(resuming: ids.contains(pane.id), in: projects)
                if let tool = config.workspaceAgent, let id = config.workspaceResumeID,
                   !seen.insert("\(tool.rawValue)/\(id)").inserted { throw WorkspaceLaunchError.conversationInUse }
                if split > 0 {
                    config.context = GHOSTTY_SURFACE_CONTEXT_SPLIT
                } else if index > 0 {
                    config.context = GHOSTTY_SURFACE_CONTEXT_TAB
                }
                results[pane.id] = config
            }
        }
        return results
    }

    /// A second click rechecks Git and the registry. A confirmation shown
    /// before a branch change must not authorize launching in a new checkout.
    @MainActor
    func restore(
        from model: TerminalSidebarModel, resuming ids: Set<UUID>, confirmed: Confirmation?
    ) async throws -> Confirmation? {
        try validate()
        for pane in panes where pane.deferred == nil {
            if let session = pane.persistent {
                _ = try await session.connection(using: WorkspacePersistentTool())
            }
        }
        let actual = try await Self.inspect(panes)
        try Task.checkCancellation()
        guard let origin = model.current.window?.terminalController, origin.ghostty.app != nil,
              WorkspaceSnapshotStore.shared.snapshots.contains(where: { $0.id == id }) else {
            throw WorkspaceSnapshotError.windowUnavailable
        }
        let catalog = WorkspaceCatalog.shared
        let confirmation = Confirmation(
            branches: try branchChanges(comparedTo: actual),
            restoringGroups: try merging(into: catalog.projects) != catalog.projects
        )
        if confirmation.required && confirmation != confirmed { return confirmation }
        let configs = try configurations(resuming: ids, in: catalog)
        try catalog.restoreGroups(from: self)
        try openWindow(from: origin, configurations: configs)
        return nil
    }

    @MainActor
    func openWindow(from origin: TerminalController, configurations configs: [UUID: Ghostty.SurfaceConfiguration]) throws {
        guard let app = origin.ghostty.app else { throw WorkspaceSnapshotError.windowUnavailable }
        var previous: TerminalWindow?
        var restoredIDs: [UUID: UUID] = [:]
        var selected: (controller: TerminalController, surface: Ghostty.SurfaceView)?
        for (index, tab) in tabs.enumerated() {
            var focus: Ghostty.SurfaceView?
            let root = try tab.root.materialize { pane in
                guard let config = configs[pane.id] else { throw WorkspaceSnapshotError.invalid }
                // Always allocate a fresh native ID, including on repeat restores.
                let surface = Ghostty.SurfaceView(app, baseConfig: config, uuid: config.restoration?.id)
                surface.workspaceSession = pane.session
                restoredIDs[pane.id] = surface.id
                if pane.id == tab.focused { focus = surface }
                return surface
            }
            guard let focus else { throw WorkspaceSnapshotError.invalid }
            let tree = Tree(root: root, zoomed: tab.zoomed.flatMap { root.node(at: $0) })
            let controller = TerminalController(origin.ghostty, withSurfaceTree: tree)
            controller.sidebar.applyLayout(mode: .workspace, visible: true, lightTabPosition: origin.sidebar.lightTabPosition)
            previous = try tab.show(controller, after: previous, focus: focus)
            if index == selectedTab { selected = (controller, focus) }
        }
        if let selected {
            if let canvas {
                let groups = Set(projects.flatMap { $0.groups.map(\.id) })
                let layout = canvas.restored(panes: restoredIDs, groups: groups)
                for tab in selected.controller.sidebar.windowTabs {
                    tab.window?.terminalController?.sidebar.savedCanvas = layout
                    tab.window?.invalidateRestorableState()
                }
            }
            selected.controller.relabelTabs()
            selected.controller.sidebar.selectSession(selected.surface)
        }
    }
}

extension WorkspaceSnapshot.Tab {
    @MainActor
    fileprivate func show(
        _ controller: TerminalController, after previous: TerminalWindow?, focus: Ghostty.SurfaceView
    ) throws -> TerminalWindow {
        guard let window = controller.window as? TerminalWindow else { throw WorkspaceSnapshotError.partialRestore }
        window.tabColor = color
        controller.titleOverride = title
        controller.bindFocusedSurface(focus)
        window.initialFirstResponder = focus
        if let previous {
            guard window.tabbingMode != .disallowed, previous.addTabbedWindowSafely(window, ordered: .above),
                  controller.showWindowSafely(nil), previous.tabGroup?.windows.contains(window) == true else {
                if !window.isVisible { window.close() }
                throw WorkspaceSnapshotError.partialRestore
            }
        } else {
            // AppKit may otherwise insert the first tab into the source window.
            let original = window.tabbingMode
            window.tabbingMode = .disallowed
            defer { window.tabbingMode = original }
            guard controller.showWindowSafely(nil) else {
                window.close()
                throw WorkspaceSnapshotError.partialRestore
            }
        }
        controller.sidebar.refresh()
        return window
    }
}
