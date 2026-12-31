import AppKit
import Combine
import GhosttyKit

@MainActor
final class WorkspacePendingCenter: ObservableObject {
    static let shared = WorkspacePendingCenter()

    @Published private(set) var snapshot = WorkspacePendingSnapshot()
    private let notifications = WorkspacePendingNotifications()
    private var observations = Set<AnyCancellable>()
    private var scheduled = false
    private var started = false
    private var wakeTimer: Timer?
    private var nextNumber = 0
    private var hidden = false
    private let closing = NSHashTable<TerminalController>.weakObjects()
    private weak var recent: TerminalController?
    private var inputModes: [(surface: Weak<Ghostty.SurfaceView>, protected: Bool)] = []

    func start() {
        guard !started else { return }
        started = true
        let events = NotificationCenter.default
        events.publisher(for: .workspacePendingSignalsDidChange)
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &observations)
        events.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.hidden != self.outputHidden else { return }
                self.refresh()
            }
            .store(in: &observations)
        events.publisher(for: NSApplication.didBecomeActiveNotification)
            .merge(with: events.publisher(for: .NSSystemClockDidChange))
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observations)
        WorkspaceCatalog.shared.$projects.dropFirst()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &observations)
        refresh()
    }

    var outputHidden: Bool { UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey) }

    /// AppKit can detach and reattach a tab or split within a single run-loop turn.
    func scheduleRefresh() {
        guard started, !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.scheduled = false
            self?.refresh()
        }
    }

    func willClose(_ controller: TerminalController) {
        closing.add(controller)
        scheduleRefresh()
    }

    func becameKey(_ controller: TerminalController) {
        if controller.sidebar.mode == .workspace { recent = controller }
    }

    var workspaces: [TerminalController] {
        var seen = Set<ObjectIdentifier>()
        var result = [TerminalController]()
        for controller in TerminalController.all where !seen.contains(ObjectIdentifier(controller)) {
            for tab in controller.sidebar.windowTabs {
                guard let owner = tab.window?.terminalController, seen.insert(ObjectIdentifier(owner)).inserted,
                      owner.sidebar.mode == .workspace, !closing.contains(owner) else { continue }
                result.append(owner)
            }
        }
        return result
    }

    func preferencesDidChange() {
        refresh()
    }

    /// Focus-driven password notifications stop when a panel or another app
    /// takes focus. Only compare PTY flags while the panel is on screen.
    func checkInputModes() {
        for entry in inputModes {
            guard let surface = entry.surface.value else { continue }
            if Self.protectsOutput(surface) != entry.protected {
                refresh()
                return
            }
        }
    }

    static func protectsOutput(_ view: Ghostty.SurfaceView) -> Bool {
        guard !view.passwordInput, let handle = view.surface else { return true }
        if view.workspacePersistent != nil, view.persistentTTY?.allowsPreview != true { return true }
        return !ghostty_surface_can_preview(handle)
    }

    func refresh() {
        guard started else { return }
        let controllers = workspaces
        hidden = outputHidden
        inputModes.removeAll(keepingCapacity: true)
        var snapshot = WorkspacePendingSnapshot()
        var arrivals = WorkspacePendingBatch()
        var seen = Set<UUID>()
        let now = Date()
        for owner in controllers {
            if owner.window?.isKeyWindow == true { recent = owner }
            for surface in owner.surfaceTree {
                guard let agent = surface.workspaceAgent, seen.insert(agent.instanceID).inserted else { continue }
                let status = agent.status
                if status.isRunning { snapshot.running += 1 }
                if status.completedNormally { snapshot.completed += 1 }
                let parts = agent.pendingPresentation.reconcile(status.pendingRequests, now: now)
                guard !status.pendingRequests.isEmpty else { continue }
                let label = label(for: agent, surface: surface)
                if let row = WorkspacePendingRow.make(id: agent.instanceID, requests: parts.active, label: label) {
                    snapshot.pending.append(row)
                    arrivals.add(parts.arrivals, for: row.id)
                }
                if let row = WorkspacePendingRow.make(
                    id: agent.instanceID, requests: parts.deferred, label: label, until: parts.earliestDeadline
                ) {
                    snapshot.snoozed.append(row)
                }
            }
        }
        snapshot.pending.sort(by: WorkspacePendingRow.ordered)
        snapshot.snoozed.sort(by: WorkspacePendingRow.ordered)
        if self.snapshot != snapshot { self.snapshot = snapshot }
        setWakeTime(snapshot.snoozed.compactMap(\.until).min())
        notifications.update(rows: snapshot.pending, arrivals: arrivals, now: now)
        WorkspacePendingStatus.shared.update(
            visible: !controllers.isEmpty && WorkspacePendingSettings.shared.showMenuBar, count: snapshot.pending.count
        )
        if controllers.isEmpty { WorkspacePendingPanel.shared.close() }
    }

    private func label(for agent: WorkspaceAgentSession, surface: Ghostty.SurfaceView) -> WorkspacePendingLabel {
        let presentation = agent.pendingPresentation
        if presentation.number == nil {
            nextNumber += 1
            presentation.number = nextNumber
        }
        let tool = agent.tool.rawValue
        let protected = hidden || Self.protectsOutput(surface)
        if !hidden { inputModes.append((Weak(surface), protected)) }
        if protected {
            return .init(tool: tool, title: "", project: nil, anonymousNumber: presentation.number)
        }
        let project = WorkspaceCatalog.shared.projects.first { $0.id == surface.workspaceSession.projectID }
        return .init(
            tool: tool, title: surface.title.isEmpty ? tool : surface.title,
            project: project?.name ?? localized("Ungrouped"), anonymousNumber: nil
        )
    }

    private func setWakeTime(_ date: Date?) {
        guard wakeTimer?.fireDate != date else { return }
        wakeTimer?.invalidate()
        wakeTimer = nil
        guard let date else { return }
        let timer = Timer(fire: date, interval: 0, repeats: false) { _ in
            MainActor.assumeIsolated { WorkspacePendingCenter.shared.refresh() }
        }
        wakeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func respond(to key: String) {
        guard let batch = notifications.take(key) else { return }
        refresh()
        let live = batch.live(in: snapshot.pending)
        guard !live.isEmpty else { return }
        if batch.requests.count > 1 {
            WorkspacePendingNavigation.shared.beginPanel(fromNotification: true)
            showPanel()
        } else if let (id, requests) = live.requests.first,
                  var row = snapshot.pending.first(where: { $0.id == id }) {
            row.requestIDs = requests
            if let reason = WorkspacePendingNavigation.shared.visit(row, fromNotification: true) {
                showPanel()
                WorkspacePendingPanel.shared.showMessage(reason)
            }
        }
    }

    func showOverview() {
        let controllers = workspaces
        let owner = controllers.first { $0.window?.isMainWindow == true } ??
            controllers.first { $0 === recent } ?? controllers.first
        guard let owner, let window = owner.window else {
            WorkspacePendingPanel.shared.showMessage(localized("The workspace is no longer available."))
            return
        }
        if let reason = WorkspacePendingNavigation.obstruction(in: owner) {
            WorkspacePendingPanel.shared.showMessage(reason)
            return
        }
        WorkspacePendingPanel.shared.close()
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        owner.sidebar.overviewStart = .sessions
        owner.sidebar.showsAgentOverview = true
    }
}
