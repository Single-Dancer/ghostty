import AppKit

extension WorkspaceManifest.Group {
    @MainActor
    static func capture(_ tabs: [TerminalController], selected: TerminalController, window: NSWindow) -> Self {
        let sidebar = selected.sidebar
        let models = tabs.map { controller -> WorkspaceManifest.Tab in
            for view in controller.surfaceTree where sidebar.mode == .workspace && view.pendingWorkspaceLaunch?.restoration == nil {
                view.observeRestoreDirectory()
                view.refreshRestoredDirectory()
            }
            return .init(id: controller.restoreTabID, state: .init(from: controller, forWorkspaceManifest: true))
        }
        return Self(id: selected.restoreGroupID, tabs: models, selected: selected.restoreTabID,
                    frame: window.frame, screen: window.screen?.visibleFrame ?? window.frame,
                    display: window.screen?.displayID, canvas: sidebar.windowCanvasLayout,
                    browsing: selected.backgroundPresentation?.browsing ?? (sidebar.canvas != nil),
                    target: selected.backgroundPresentation?.target ?? sidebar.canvas?.endpoint,
                    light: sidebar.mode == .light ? true : nil)
    }

    @MainActor
    func open(_ app: Ghostty.App, structureOnly: Bool, deferInitialContent: Bool = false) throws -> WorkspaceWindowGroup {
        guard let handle = app.app else { throw TerminalRestoreError.delegateInvalid }
        var created = [TerminalWindow]()
        var complete = false
        defer { if !complete { created.forEach { $0.close() } } }
        var active: TerminalWindow?
        let screen = NSScreen.screens.first { $0.displayID == display }
        let restoredFrame = (screen ?? NSScreen.main).map { placement(on: $0.visibleFrame, sameDisplay: screen != nil) }
        let ids = tabs.flatMap { $0.state.surfaceTree.map(\.id) }
        let mapping = Dictionary(uniqueKeysWithValues: ids.map { ($0, $0) })
        let groups = Set(tabs.flatMap { $0.state.surfaceTree.compactMap { $0.workspaceSession?.groupID } })
        let layout = canvas?.restored(panes: mapping, groups: groups)
        for tab in tabs {
            let state = tab.state
            let tree = state.surfaceTree.mappingLeaves { $0.makeView(handle, deferred: true) }
            let owner = TerminalController(app, withSurfaceTree: tree,
                                           deferRestoredContent: deferInitialContent || tabs.count > 1)
            owner.restoreGroupID = id
            owner.restoreTabID = tab.id
            for view in tree { view.restoreStructureOnly = structureOnly }
            owner.sidebar.savedCanvas = layout
            owner.sidebar.applyLayout(mode: light == true ? .light : .workspace, visible: state.sidebarVisible ?? true,
                                      lightTabPosition: state.lightTabPosition.flatMap(TerminalTabPosition.init(rawValue:)))
            guard let window = owner.window as? TerminalWindow else { throw TerminalRestoreError.windowDidNotLoad }
            created.append(window)
            // AppKit only fits resizable tabs to the selected window.
            if let restoredFrame { window.setFrame(restoredFrame, display: false) }
            if let color = state.tabColor { window.tabColor = color }
            owner.titleOverride = state.titleOverride
            let focus = tree.first { $0.id.uuidString == state.focusedSurface }
            owner.bindFocusedSurface(focus)
            window.initialFirstResponder = focus
            if tab.id == selected { active = window }
        }
        guard let active else { throw WorkspaceSnapshotError.invalid }
        complete = true
        return WorkspaceWindowGroup(group: self, windows: created, active: active)
    }
}

/// AppKit can detach siblings while restoring the window handed back to it.
/// Join the prepared tabs only once the system has finished placing that window.
@MainActor
struct WorkspaceWindowGroup {
    let group: WorkspaceManifest.Group
    let windows: [TerminalWindow]
    let active: TerminalWindow

    var wasClosed: Bool { active.terminalController?.restoreClosed != false }

    func present(mountContent: Bool = true) throws {
        guard let controller = active.terminalController, windows.contains(active) else {
            throw TerminalRestoreError.windowDidNotLoad
        }
        WorkspaceMemoryPressure.shared.start()
        if windows.count > 1 {
            guard let tabs = active.tabGroup else { throw WorkspaceSnapshotError.partialRestore }
            var error: NSError?
            guard GhosttyRestoreTabsSafely(tabs, windows, active, &error) else {
                if let error { throw error }
                throw WorkspaceSnapshotError.partialRestore
            }
            guard active.tabbedWindows == windows else { throw WorkspaceSnapshotError.partialRestore }
        }
        if !mountContent, controller.deferredContent {
            controller.backgroundPresentation = (
                group.browsing, group.target,
                group.tabs.first(where: { $0.id == group.selected })?.state.effectiveFullscreenMode
            )
            // The selected window owns the group's AppKit reference even
            // when the user quits without visiting this background window.
            controller.syncRestoration()
            active.backgroundColor = NSColor(controller.ghostty.config.backgroundColor)
            active.orderBack(nil)
            controller.mountVisibleBackgroundContent()
            return
        }
        // Size and mount the selected content once, with the final tab bar
        // and split geometry. Inserting into a visible window forces a layout
        // of the whole SwiftUI tree at each intermediate size.
        controller.mountRestoredContent()
        if !active.isVisible { active.orderFront(nil) }
        for window in windows {
            if window !== active { window.terminalController?.sidebar.refresh() }
            window.terminalController?.syncRestoration()
        }
        controller.relabelTabs()
        if group.browsing {
            controller.sidebar.openCanvas()
            if let target = group.target { controller.sidebar.canvas?.selection = [target] }
        } else if let focus = controller.focusedSurface {
            TerminalWindowRestoration.restoreFocus(to: focus, inWindow: active)
        }
        if let mode = group.tabs.first(where: { $0.id == group.selected })?.state.effectiveFullscreenMode, mode != .native {
            DispatchQueue.main.async { [weak controller] in controller?.toggleFullscreen(mode: mode) }
        }
    }
}
