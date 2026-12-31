import AppKit
import GhosttyKit

extension TerminalController {
    var canTidyTerminals: Bool {
        guard sidebar.mode == .workspace, sidebar.isAvailable, !isReceivingLittleTerminal,
              let window, window.attachedSheet == nil, let group = window.tabGroup,
              group.selectedWindow === window else { return false }
        return group.windows.count > 1
    }

    @IBAction func tidyTerminals(_ sender: Any?) {
        WorkspaceTidy(self)?.perform()
    }
}

/// One synchronous pass over the original native tabs. The sidebar can be
/// filtered or hidden, and several rows can belong to the same split tree.
@MainActor
struct WorkspaceTidy {
    enum Scope {
        case all
        case section(id: UUID?, catalog: WorkspaceCatalog)

        @MainActor
        func includes(_ session: WorkspaceSession) -> Bool {
            guard case let .section(id, catalog) = self else { return true }
            guard let projectID = session.projectID else { return id == nil }
            if catalog.projects.contains(where: { $0.id == projectID }) { return id == projectID }
            // Removed projects appear under Ungrouped, but an unreadable catalog cannot confirm removal.
            return id == nil && catalog.storageError == nil
        }
    }

    private struct Pane: Equatable {
        let surface: ObjectIdentifier
        let shell: WorkspaceProcessID
        let submissions: UInt64

        @MainActor
        init?(_ view: Ghostty.SurfaceView) {
            guard let model = view.surfaceModel, let handle = view.surface, !view.processExited,
                  view.pendingClipboardConfirmation == nil, view.pendingWorkspaceLaunch == nil,
                  !view.needsConfirmQuit, !WorkspacePendingCenter.protectsOutput(view),
                  view.workspaceAgent == nil, !view.hasMarkedText(), view.commandRunning != true,
                  let foreground = model.foregroundPID, foreground > 1,
                  let leader = TerminalShell.idleLeader(group: pid_t(foreground)) else { return nil }
            let state = view.commandState
            guard !state.isRunning, state.startedAt == nil,
                  ghostty_surface_can_tidy(handle, state.submissions) else { return nil }
            if state.submissions == 0 {
                guard state.finishedAt == nil, state.lastExitCode == nil else { return nil }
            } else {
                guard state.finishedAt != nil, state.lastExitCode == 0 else { return nil }
            }
            surface = ObjectIdentifier(model)
            shell = leader
            submissions = state.submissions
        }
    }

    private struct Tab {
        let window: NSWindow
        let panes: [Pane]

        @MainActor
        init?(_ window: NSWindow, scope: Scope) {
            guard !window.isKeyWindow, window.attachedSheet == nil, window.sheets.isEmpty,
                  let owner = window.windowController as? TerminalController, owner.window === window,
                  owner.sidebar.mode == .workspace, !owner.isReceivingLittleTerminal,
                  !owner.surfaceTree.isEmpty, !UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey)
            else { return nil }
            var panes = [Pane]()
            for view in owner.surfaceTree {
                // Native tabs close as a unit, even across sidebar projects.
                guard scope.includes(view.workspaceSession),
                      let pane = Pane(view) else { return nil }
                panes.append(pane)
            }
            self.window = window
            self.panes = panes
        }
    }

    private let home: TerminalController
    private let group: NSWindowTabGroup
    private let selected: NSWindow
    private let scope: Scope
    private let candidates: [Tab]

    init?(_ home: TerminalController, scope: Scope = .all) {
        guard home.canTidyTerminals, let selected = home.window, let group = selected.tabGroup else { return nil }
        self.home = home
        self.group = group
        self.selected = selected
        self.scope = scope
        candidates = group.windows.filter { $0 !== selected }.compactMap { Tab($0, scope: scope) }
    }

    func perform() {
        close(candidates)
    }

    private func close(_ tabs: [Tab]) {
        let manager = home.undoManager
        var closed = [[Pane]]()
        for tab in tabs {
            guard home.window === selected, selected.tabGroup === group, group.windows.contains(selected),
                  selected.windowController === home, home.sidebar.mode == .workspace,
                  selected.attachedSheet == nil, group.windows.count > 1 else { break }
            let window = tab.window
            guard window.tabGroup === group, group.windows.contains(window),
                  let current = group.selectedWindow, current !== window,
                  let owner = window.windowController as? TerminalController,
                  Tab(window, scope: scope)?.panes == tab.panes else { continue }
            if closed.isEmpty { manager?.beginUndoGrouping() }
            owner.closeTabImmediately(registerRedo: false)
            closed.append(tab.panes)
        }
        guard !closed.isEmpty, let manager else { return }
        manager.setActionName(key: "Tidy")
        // Closing the initiating tab discards actions targeting its controller.
        // Its surface survives native undo and can locate the replacement window.
        let anchor = home.focusedSurface ?? home.surfaceTree.first
        manager.registerUndo(
            withTarget: home.ghostty,
            expiresAfter: home.undoExpiration
        ) { [weak group, weak anchor, scope] ghostty in
            // Native tab restoration selects each restored window in turn.
            DispatchQueue.main.async { [weak anchor, weak group] in
                guard let group, let anchor, let window = TerminalController.controller(owning: anchor)?.window,
                      window.tabGroup === group else { return }
                window.makeKeyAndOrderFront(nil)
            }
            manager.registerUndo(
                withTarget: ghostty,
                expiresAfter: ghostty.config.undoTimeout
            ) { [weak group, weak anchor] _ in
                guard let group, let anchor, TerminalController.controller(owning: anchor)?.window?.tabGroup === group,
                      let current = group.selectedWindow?.windowController as? TerminalController,
                      current.window?.tabGroup === group,
                      let redo = WorkspaceTidy(current, scope: scope) else { return }
                redo.close(redo.candidates.filter { closed.contains($0.panes) })
            }
        }
        manager.endUndoGrouping()
    }
}
