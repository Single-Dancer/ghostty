import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceCanvasNavigationTests {
    private final class RecordingSurface: Ghostty.SurfaceView {
        var keys = [NSEvent.EventType]()
        override func keyDown(with event: NSEvent) { keys.append(event.type) }
        override func keyUp(with event: NSEvent) { keys.append(event.type) }
        var agent: WorkspaceAgentSession?
        override var workspaceAgent: WorkspaceAgentSession? { agent }
    }

    private func key(
        _ type: NSEvent.EventType, in window: NSWindow, repeated: Bool = false, code: UInt16 = 36,
        flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        let text = code == 53 ? "\u{1b}" : "\r"
        return try #require(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: repeated, keyCode: code
        ))
    }

    private func withWindows(
        tabbed: Bool, pendingTarget: Bool = false,
        check: (TerminalController, TerminalController, RecordingSurface) throws -> Void
    ) throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let source = TerminalController(app, withBaseConfig: config)
        // Only a workspace launch checks the directory before creating a PTY.
        if pendingTarget { config.workspaceSession.projectID = UUID() }
        let target = RecordingSurface(try #require(app.app), baseConfig: config)
        let destination = TerminalController(app, withSurfaceTree: .init(view: target))
        let first = try #require(source.window)
        let second = try #require(destination.window)
        defer { second.close(); first.close() }
        first.tabbingIdentifier = UUID().uuidString
        second.tabbingIdentifier = tabbed ? first.tabbingIdentifier : UUID().uuidString
        source.sidebar.setMode(.workspace)
        destination.sidebar.setMode(.workspace)
        second.contentView?.addSubview(target)
        first.makeKeyAndOrderFront(nil)
        if tabbed {
            try #require(first.addTabbedWindowSafely(second, ordered: .above))
            first.makeKeyAndOrderFront(nil)
        }
        try check(source, destination, target)
    }

    @Test func draggingACardBlocksActivationUntilMouseUp() throws {
        try withWindows(tabbed: true, pendingTarget: true) { source, destination, target in
            let first = try #require(source.window)
            let second = try #require(destination.window)
            try #require(target.pendingWorkspaceLaunch != nil && target.surface == nil)
            let other = try #require(source.surfaceTree.first)
            source.sidebar.openCanvas()
            let canvas = try #require(source.sidebar.canvas)
            let input = WorkspaceCanvasInput.InputView(canvas: canvas)
            first.contentView?.addSubview(input)
            input.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            canvas.update(size: input.frame.size)
            canvas.locate(target)
            let frame = try #require(canvas.layout.frames[target.id])
            let rect = canvas.layout.screen(frame, in: canvas.size)
            func mouse(_ type: NSEvent.EventType, offset: CGFloat = 0) throws -> NSEvent {
                let point = CGPoint(x: rect.midX + offset, y: rect.minY + 20)
                return try #require(NSEvent.mouseEvent(
                    with: type, location: input.convert(point, to: nil), modifierFlags: [.option],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: first.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            input.mouseDown(with: try mouse(.leftMouseDown))
            first.sendEvent(try key(.keyDown, in: first))
            first.sendEvent(try key(.keyUp, in: first))
            first.sendEvent(try key(.keyDown, in: first, flags: [.control, .command]))
            first.sendEvent(try key(.keyUp, in: first, flags: [.control, .command]))
            input.keyDown(with: try key(.keyDown, in: first, code: 48))
            first.sendEvent(try key(.keyUp, in: first, code: 48))
            try #require(first.firstResponder === input && source.sidebar.canvas === canvas)
            canvas.activateCard(other.id)
            #expect(canvas.selected === target)
            input.mouseDragged(with: try mouse(.leftMouseDragged, offset: 40))
            input.mouseUp(with: try mouse(.leftMouseUp, offset: 40))
            #expect(canvas.layout.frames[target.id] == frame.offsetBy(dx: 40, dy: 0))
            #expect(!input.isDragging)
            #expect(target.keys.isEmpty)
            first.sendEvent(try key(.keyDown, in: first))
            #expect(first.tabGroup?.selectedWindow === second)
            second.sendEvent(try key(.keyUp, in: second))
            #expect(second.firstResponder === target)
            #expect(target.keys.isEmpty)
        }
    }

    @Test func switchingTabsWhileHoldingReturnDoesNotFinishThePressInAnotherShell() throws {
        try withWindows(tabbed: true) { source, destination, target in
            let first = try #require(source.window)
            let second = try #require(destination.window)
            source.sidebar.openCanvas()
            let canvas = try #require(source.sidebar.canvas)
            first.contentView?.addSubview(WorkspaceCanvasInput.InputView(canvas: canvas))
            try #require(first.firstResponder === canvas.inputView)
            first.sendEvent(try key(.keyDown, in: first))
            try #require(first.tabGroup?.selectedWindow === first)
            second.makeKeyAndOrderFront(nil)
            try #require(second.makeFirstResponder(target))
            second.sendEvent(try key(.keyDown, in: second, repeated: true))
            second.sendEvent(try key(.keyUp, in: second))
            #expect(target.keys.isEmpty)
            target.keys.removeAll()
            second.sendEvent(try key(.keyDown, in: second))
            second.sendEvent(try key(.keyUp, in: second))
            #expect(target.keys == [.keyDown, .keyUp])
        }
    }

    @Test func enteringAnotherTabConsumesTheWholeReturnPress() throws {
        try withWindows(tabbed: true) { source, destination, target in
            let first = try #require(source.window)
            let second = try #require(destination.window)
            source.sidebar.openCanvas()
            let canvas = try #require(source.sidebar.canvas)
            first.contentView?.addSubview(WorkspaceCanvasInput.InputView(canvas: canvas))
            source.sidebar.selectSession(target)
            first.sendEvent(try key(.keyDown, in: first, flags: [.command, .control]))
            try #require(second.firstResponder === target)
            second.sendEvent(try key(.keyDown, in: second, repeated: true))
            second.sendEvent(try key(.keyUp, in: second))
            #expect(target.keys.isEmpty)
            second.sendEvent(try key(.keyDown, in: second))
            second.sendEvent(try key(.keyUp, in: second))
            #expect(target.keys == [.keyDown, .keyUp])
        }
    }

    @Test func allWindowsSearchLocatesAnotherTabWithoutEntering() throws {
        try withWindows(tabbed: true) { source, destination, target in
            source.sidebar.openCanvas()
            let request = WorkspaceSwitchTarget(id: target.id, scope: .all, query: "", project: nil)
            try #require(source.sidebar.switchAcrossWindows(request))
            #expect(source.sidebar.canvas?.selected === target)
            #expect(source.window?.tabGroup?.selectedWindow === source.window)
            #expect(destination.window?.firstResponder !== target)
        }
    }

    @Test func allWindowsSearchRevealsADifferentWindowsCanvas() throws {
        try withWindows(tabbed: false) { source, destination, target in
            destination.sidebar.openCanvas()
            let window = try #require(destination.window)
            window.orderOut(nil)
            let request = WorkspaceSwitchTarget(id: target.id, scope: .all, query: "", project: nil)
            try #require(source.sidebar.switchAcrossWindows(request))
            #expect(window.isVisible)
            #expect(destination.sidebar.canvas?.selected === target)
            #expect(window.firstResponder !== target)
        }
    }

    @Test func escapeAfterTargetClosesReturnsToALivePane() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let first = Ghostty.SurfaceView(handle, baseConfig: config)
        let target = Ghostty.SurfaceView(handle, baseConfig: config)
        let tree = try SplitTree(view: first).inserting(view: target, at: first, direction: .right)
        let owner = TerminalController(app, withSurfaceTree: tree)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        for view in [first, target] { window.contentView?.addSubview(view) }
        window.makeKeyAndOrderFront(nil)
        owner.sidebar.openCanvas()
        owner.sidebar.selectSession(target)
        owner.sidebar.canvas?.openFullTerminal()
        try #require(window.firstResponder === target)
        owner.surfaceTree = .init(view: first)
        target.removeFromSuperview()
        let canvas = try #require(owner.sidebar.canvas)
        window.contentView?.addSubview(WorkspaceCanvasInput.InputView(canvas: canvas))
        try #require(window.firstResponder !== first)
        window.sendEvent(try key(.keyDown, in: window, code: 53))
        #expect(owner.sidebar.canvas == nil)
        #expect(window.firstResponder === first)
        #expect(owner.focusedSurface === first)
    }

    @Test func visitingPendingAgentLeavesCanvasBeforeFocusing() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        config.command = "/bin/sleep 10"
        let target = RecordingSurface(try #require(app.app), baseConfig: config)
        let owner = TerminalController(app, withSurfaceTree: .init(view: target))
        let window = try #require(owner.window)
        defer { window.close() }
        window.tabbingIdentifier = UUID().uuidString
        owner.sidebar.setMode(.workspace)
        window.makeKeyAndOrderFront(nil)
        let agent = try WorkspaceAgentSession(.codex, surface: target, config: &config)
        target.agent = agent
        agent.exit(failed: true)
        let label = WorkspacePendingLabel(tool: "Codex", title: "Pending", project: nil, anonymousNumber: nil)
        let request = try #require(WorkspacePendingRow.make(
            id: agent.instanceID, requests: agent.status.pendingRequests, label: label
        ))
        owner.sidebar.openCanvas()
        try #require(owner.sidebar.canvas != nil)
        let navigator = WorkspacePendingNavigation()
        try #require(navigator.visit(request) == nil)
        #expect(owner.sidebar.canvas == nil)
        #expect(owner.sidebar.canvasInput == target.id)
    }
}
