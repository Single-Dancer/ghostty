import AppKit

func pendingNavigationText(_ key: String.LocalizationValue) -> String {
    String(localized: key, table: "PendingNavigation", bundle: InterfaceLanguage.resources)
}

/// Only explicit user actions enter this navigator. A return point never owns
/// a terminal or starts an application again after it has quit.
@MainActor
final class WorkspacePendingNavigation: NSObject {
    static let shared = WorkspacePendingNavigation()

    private enum Origin {
        case split(Weak<Ghostty.SurfaceView>)
        case application(NSRunningApplication)

        var surface: Ghostty.SurfaceView? {
            guard case .split(let reference) = self else { return nil }
            return reference.value
        }
    }

    private var panelOrigin: Origin?
    private var returnPoint: Origin?
    private weak var destination: Ghostty.SurfaceView?
    private var externalApplication: NSRunningApplication?
    private var selection: Task<Void, Never>?
    private var mouseMonitor: Any?
    private var settingsWindow: WorkspacePendingSettingsWindow?

    func start() {
        guard mouseMonitor == nil else { return }
        externalApplication = Self.frontmostExternal
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(applicationChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowChanged(_:)), name: NSWindow.didBecomeKeyNotification, object: nil
        )
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            self?.userInteracted()
            return event
        }
    }

    func beginPanel(fromNotification: Bool = false) {
        if panelOrigin == nil { panelOrigin = origin(fromNotification: fromNotification) }
    }

    func endPanel() {
        panelOrigin = nil
    }

    func showSettings() {
        WorkspacePendingPanel.shared.close()
        if settingsWindow == nil { settingsWindow = WorkspacePendingSettingsWindow() }
        settingsWindow?.present()
    }

    /// The panel holds a request identity, never a tab number or a title.
    /// Synchronous errors keep the selection and the original UI in place.
    func visit(_ row: WorkspacePendingRow, fromNotification: Bool = false) -> String? {
        guard let target = WorkspacePendingCenter.shared.resolve(row), target.surface.surface != nil else { return Self.expired }
        if let issue = Self.obstruction(in: target.controller) { return issue }

        let source = panelOrigin ?? origin(fromNotification: fromNotification)
        let continuing = destination != nil && (selection != nil || source?.surface === destination)
        let original = continuing ? returnPoint ?? source : source
        reset()
        WorkspacePendingPanel.shared.close()
        guard let live = WorkspacePendingCenter.shared.resolve(row), live.surface === target.surface else { return Self.expired }
        if let issue = Self.obstruction(in: live.controller) { return issue }
        focus(live.surface, in: live.controller, request: row)
        returnPoint = original
        return nil
    }

    func next() {
        let center = WorkspacePendingCenter.shared
        center.refresh()
        let current = selection != nil ? destination : (panelOrigin ?? origin())?.surface
        guard let row = Self.nextRow(in: center.snapshot.pending, after: current?.workspaceAgent?.instanceID, canVisit: {
            guard let target = center.resolve($0), target.surface.surface != nil else { return false }
            return Self.obstruction(in: target.controller) == nil
        }) else { return }
        if let message = visit(row) { report(message) }
    }

    static func nextRow(
        in rows: [WorkspacePendingRow], after current: UUID?, canVisit: (WorkspacePendingRow) -> Bool
    ) -> WorkspacePendingRow? {
        let start = rows.firstIndex { $0.id == current }.map { $0 + 1 } ?? 0
        for offset in rows.indices {
            let row = rows[(start + offset) % rows.count]
            if row.id != current, !row.isSnoozed, canVisit(row) { return row }
        }
        return nil
    }

    func goBack() {
        guard let source = returnPoint, let destination,
              selection != nil || (panelOrigin ?? origin())?.surface === destination else {
            reset()
            return
        }
        reset()
        WorkspacePendingPanel.shared.close()
        switch source {
        case .application(let application):
            if application.isTerminated || !application.activate(options: []) {
                report(pendingNavigationText("The previous app is no longer available."))
            }
        case .split(let reference):
            guard let surface = reference.value, surface.surface != nil,
                  let owner = TerminalController.controller(owning: surface) as? TerminalController,
                  WorkspacePendingCenter.shared.workspaces.contains(where: { $0 === owner }) else {
                report(pendingNavigationText("The previous split is no longer available."))
                return
            }
            if let issue = Self.obstruction(in: owner) {
                report(issue)
                return
            }
            focus(surface, in: owner, request: nil)
        }
    }

    /// Only an explicit Local Tasks visit can leave another window's
    /// task page, including its search field. Sheets still take priority.
    static func obstruction(in owner: TerminalController, leavingServices: Bool = false) -> String? {
        let sidebar = owner.sidebar
        guard sidebar.mode == .workspace, let window = owner.window, window.contentView != nil else { return expired }
        if NSApp.modalWindow != nil || window.attachedSheet != nil || window.tabGroup?.selectedWindow?.attachedSheet != nil {
            return pendingNavigationText("Finish the open dialog before switching to this split.")
        }
        if sidebar.gitPreview != nil {
            return pendingNavigationText("Close the Git preview in the target window first.")
        }
        let leavingPage = leavingServices && sidebar.showsServices
        if owner.commandPaletteIsShowing || window.tabGroup?.isOverviewVisible == true ||
            sidebar.showsAgentOverview || (sidebar.showsServices && !leavingPage) || sidebar.isSessionSwitcherActive || sidebar.showsDisplayOptions ||
            sidebar.toolRequest != nil || sidebar.newSessionRequest != nil || sidebar.groupRequest != nil ||
            sidebar.historyProject != nil || (!leavingPage && window.firstResponder is NSTextView) || sidebar.activeCanvas?.editing != nil {
            return pendingNavigationText("Another view needs attention in the target window.")
        }
        return nil
    }

    private static var expired: String { pendingNavigationText("This request is no longer available.") }

    private func focus(_ surface: Ghostty.SurfaceView, in owner: TerminalController, request: WorkspacePendingRow?) {
        guard let window = owner.window else { return }
        let task = owner.workspaceFocus.select(surface.id) {
            if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
            // Activation can synchronously present a sheet or replace a tab.
            guard Self.isCurrent(surface, in: owner, request: request), Self.obstruction(in: owner) == nil else { return }
            owner.sidebar.activeCanvas?.model?.leaveCanvasForInput(surface, in: owner)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            owner.sidebar.revealSession(surface.workspaceSession, in: .shared)
            if owner.surfaceTree.isZoomed, owner.surfaceTree.zoomed != owner.surfaceTree.root?.node(view: surface) {
                owner.updateZoomForNavigation(to: surface)
            }
        } focus: { [weak self, weak surface, weak owner, weak window] in
            guard let self, let owner, let window, let surface,
                  window.windowController === owner, owner.surfaceTree.contains(surface) else { return .finished }
            guard Self.isCurrent(surface, in: owner, request: request) else {
                self.report(Self.expired)
                return .finished
            }
            if let issue = Self.obstruction(in: owner) {
                self.report(issue)
                return .finished
            }
            guard NSApp.isActive, window.isKeyWindow, window.isOnActiveSpace, !window.isMiniaturized,
                  window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window,
                  surface.window === window, !surface.isHiddenOrHasHiddenAncestor else { return .waitingForView }
            guard window.makeFirstResponder(surface), window.firstResponder === surface,
                  surface.focused, owner.focusedSurface === surface else { return .waitingForView }
            owner.sidebar.recordWorkspaceFocus(surface)
            self.selection = nil
            if request == nil { self.destination = nil }
            return .finished
        }
        selection = task
        destination = surface
        Task { [weak self] in
            await task.value
            guard let self, self.selection == task else { return }
            // reset() itself cancels this task, even after it finished. Check
            // for a superseding user selection before clearing the timeout.
            if task.isCancelled {
                self.reset()
            } else {
                self.report(pendingNavigationText("Could not focus the target split. Try again."))
            }
        }
    }

    private static func isCurrent(
        _ surface: Ghostty.SurfaceView, in owner: TerminalController, request: WorkspacePendingRow?
    ) -> Bool {
        guard surface.surface != nil, owner.surfaceTree.contains(surface) else { return false }
        let center = WorkspacePendingCenter.shared
        guard let request else { return center.workspaces.contains(where: { $0 === owner }) }
        guard let live = center.resolve(request) else { return false }
        return live.controller === owner && live.surface === surface
    }

    private func report(_ message: String) {
        reset()
        guard !WorkspacePendingCenter.shared.workspaces.isEmpty else { return }
        WorkspacePendingPanel.shared.showMessage(message)
    }

    private static var frontmostExternal: NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return app
    }

    private func origin(fromNotification: Bool = false) -> Origin? {
        // A notification click can activate Ghostty before its response callback.
        if let app = Self.frontmostExternal ?? (fromNotification ? externalApplication : nil) {
            return .application(app)
        }
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let owner = window.windowController as? TerminalController, owner.sidebar.mode == .workspace,
              let surface = window.firstResponder as? Ghostty.SurfaceView ?? owner.focusedSurface else { return nil }
        return .split(Weak(surface))
    }

    @objc private func applicationChanged(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        externalApplication = app
        panelOrigin = nil
        reset()
    }

    @objc private func windowChanged(_ notification: Notification) {
        guard panelOrigin == nil, let destination,
              let window = notification.object as? NSWindow,
              window !== TerminalController.controller(owning: destination)?.window else { return }
        reset()
    }

    func focusChanged(in owner: TerminalController, to surface: Ghostty.SurfaceView?) {
        guard selection == nil, panelOrigin == nil, let destination, let surface, surface !== destination,
              owner.window?.isKeyWindow == true, owner.window?.firstResponder === surface else { return }
        reset()
    }

    func userInteracted() {
        if NSApp.isActive { externalApplication = nil }
        if selection != nil { reset() }
    }

    private func reset() {
        selection?.cancel()
        selection = nil
        returnPoint = nil
        destination = nil
    }
}
