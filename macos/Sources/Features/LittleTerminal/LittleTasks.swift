import AppKit
import UserNotifications

struct LittleTask: Identifiable, Equatable {
    enum State: Equatable {
        case running, failed(Int32), succeeded, stopped, unknown, draft, jobs, hidden, idle

        var title: String {
            switch self {
            case .running: return localized("Running")
            case .failed(let code): return timelineText("Exit code \(code)")
            case .succeeded: return timelineText("Succeeded")
            case .stopped: return localized("Stopped")
            case .unknown: return timelineText("Unknown result")
            case .draft: return localized("Input pending")
            case .jobs: return localized("Shell jobs")
            case .hidden: return localized("Terminal output is hidden.")
            case .idle: return localized("Shell")
            }
        }

        var rank: Int {
            switch self {
            case .running, .jobs: return 0
            case .failed: return 1
            case .succeeded, .stopped: return 3
            default: return 2
            }
        }
    }

    let id: UUID
    let session: UUID
    let commandID: UInt64?
    let start: Date
    var state: State
    var command: String?
    var directory: String?
    var elapsed: String?
    var output: String?
    var truncated = false
    var replayable = false
    var ports: [Int] = []

    mutating func redact() {
        command = nil
        directory = nil
        output = nil
        replayable = false
        ports = []
    }
}

@MainActor
final class LittleTasks: ObservableObject {
    static let shared = LittleTasks()
    nonisolated static let notificationPrefix = "little-terminal."
    private let sizes = LittleTerminalScreenStateCache()
    private(set) var windows: [LittleTerminalController] = []
    private var workspaces: [Weak<TerminalController>] = []
    @Published private(set) var current: [UUID: LittleTask] = [:]
    @Published private(set) var history: [LittleTask] = []

    var rows: [LittleTask] {
        let live = Set(current.values.map(\.id))
        return (Array(current.values) + history.filter { !live.contains($0.id) }).sorted {
            if $0.state.rank != $1.state.rank { return $0.state.rank < $1.state.rank }
            return $0.start > $1.start
        }
    }

    func didFocus(_ window: NSWindow?) {
        if let little = window?.windowController as? LittleTerminalController, windows.contains(little) {
            windows.removeAll { $0 === little }
            windows.insert(little, at: 0)
        } else if let owner = window?.windowController as? TerminalController {
            workspaces.removeAll { $0.value == nil || $0.value === owner }
            workspaces.insert(Weak(owner), at: 0)
        }
    }

    private var destination: TerminalController? {
        let owners = workspaces.compactMap(\.value) + TerminalController.all
        return owners.first { owner in
            guard let window = owner.window, owner.sidebar.mode == .workspace, owner.sidebar.isAvailable,
                  !owner.surfaceTree.isEmpty, window.windowController === owner else { return false }
            return window.isVisible || window.isMiniaturized
        }
    }

    func create(
        _ app: Ghostty.App,
        directory: String? = nil,
        from parent: BaseTerminalController? = nil
    ) -> LittleTerminalController {
        let source = parent ?? NSApp.keyWindow?.windowController as? BaseTerminalController
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = directory ?? source?.focusedSurface.flatMap(LittleExecution.localDirectory)
        let controller = LittleTerminalController(app, baseConfig: config, sizes: sizes)
        if let source {
            controller.isBackgroundOpaque = source.isBackgroundOpaque
        }
        windows.insert(controller, at: 0)
        return controller
    }

    func update(_ row: LittleTask) {
        if current[row.session] != row { current[row.session] = row }
    }

    func archive(_ row: LittleTask) {
        guard !history.contains(where: { $0.id == row.id }) else { return }
        history.insert(row, at: 0)
        if history.count > 100 { history.removeLast() }
    }

    func remove(_ controller: LittleTerminalController) {
        windows.removeAll { $0 === controller }
        current[controller.sessionID] = nil
    }

    func owner(_ row: LittleTask) -> LittleTerminalController? {
        guard current[row.session]?.id == row.id else { return nil }
        return windows.first { $0.sessionID == row.session && $0.surfaceTree.first?.processExited == false }
    }

    func showOverview(_ app: Ghostty.App, select id: UUID? = nil) {
        let target = destination ?? TerminalController(app)
        guard let window = target.window, target.sidebar.isAvailable else {
            target.window?.close()
            reportFailure()
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        target.sidebar.applyLayout(mode: .workspace, visible: true, lightTabPosition: nil)
        NSApp.activate(ignoringOtherApps: true)
        guard target.showWindowSafely(nil) else { reportFailure(); return }
        target.sidebar.openServices()
        if let id {
            let page = target.sidebar.servicePage
            page.resetFilter()
            page.selected = nil
            page.littleSelection = id
        }
    }

    func transfer(_ source: LittleTerminalController) {
        guard source.canTransfer, windows.contains(source), let surface = source.surfaceTree.first else { return }
        let parent = destination?.window
        guard parent?.attachedSheet == nil else { reportFailure(); return }
        source.transferring = true
        source.execution.cancelRelease()
        let tree = source.surfaceTree
        source.surfaceTree = .init()
        let target = TerminalController(source.ghostty, withSurfaceTree: tree, parent: parent)
        target.isReceivingLittleTerminal = true
        let rollback = {
            target.surfaceTree = .init()
            source.surfaceTree = tree
            source.bindFocusedSurface(surface)
            source.transferring = false
            source.animateIn()
            self.reportFailure()
        }
        guard let window = target.window, target.sidebar.isAvailable else { rollback(); return }
        if let parent {
            if parent.isMiniaturized { parent.deminiaturize(nil) }
            guard parent.addTabbedWindowSafely(window, ordered: .above),
                  parent.tabGroup?.windows.contains(window) == true else { rollback(); return }
            parent.tabGroup?.selectedWindow = window
        }
        target.sidebar.applyLayout(mode: .workspace, visible: true, lightTabPosition: nil)
        target.bindFocusedSurface(surface)
        guard target.showWindowSafely(nil) else { rollback(); return }
        window.contentView?.layoutSubtreeIfNeeded()
        target.sidebar.refresh()
        target.sidebar.selectSession(surface)
        Task { @MainActor in
            for _ in 0..<20 {
                guard target.window === window, window.windowController === target, window.contentView != nil,
                      target.surfaceTree.contains(surface), !surface.processExited else { break }
                if surface.window === window, window.makeFirstResponder(surface), window.firstResponder === surface {
                    target.isReceivingLittleTerminal = false
                    source.window?.close()
                    target.relabelTabs()
                    return
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            rollback()
        }
    }

    private func reportFailure() {
        let alert = NSAlert()
        alert.messageText = localized("Workspace unavailable")
        alert.informativeText = localized("Use a workspace with native tabs and close any open sheets, then try again.")
        alert.runModal()
    }

    func notify(_ row: LittleTask, view: Ghostty.SurfaceView, config: Ghostty.Config, duration: Duration?) {
        guard let duration, duration >= config.notifyOnCommandFinishAfter else { return }
        switch config.notifyOnCommandFinish {
        case .never: return
        case .unfocused where view.focused: return
        default: break
        }
        let actions = config.notifyOnCommandFinishAction
        if actions.contains(.bell) { NotificationCenter.default.post(name: .ghosttyBellDidRing, object: view) }
        guard actions.contains(.notify) else { return }
        let content = UNMutableNotificationContent()
        content.title = "Little Terminal"
        content.body = row.state.title
        content.sound = .default
        let request = UNNotificationRequest(identifier: Self.notificationPrefix + row.id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { Ghostty.logger.warning("Little Terminal notification failed: \(error.localizedDescription)") }
        }
    }

    func respond(to identifier: String) {
        guard let id = UUID(uuidString: String(identifier.dropFirst(Self.notificationPrefix.count))),
              let row = rows.first(where: { $0.id == id }), let delegate = NSApp.delegate as? AppDelegate else { return }
        if let owner = owner(row) { owner.animateIn() } else { showOverview(delegate.ghostty, select: id) }
    }
}
