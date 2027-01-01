import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceRestorePerformanceTests {
    private func group(count: Int, fullscreen: FullscreenMode? = nil) throws -> WorkspaceManifest.Group {
        let tabs = try (0..<count).map { _ -> WorkspaceManifest.Tab in
            let id = UUID()
            let data = Data("""
            {"sidebarMode":"workspace","tabColor":1,"titleOverride":"Saved",
            "effectiveFullscreenMode":\(fullscreen.map { "\"\($0.rawValue)\"" } ?? "null"),"surfaceTree":{"version":1,"root":{
            "view":{"uuid":"\(id)","kind":"layout","binding":"\(UUID())","workspaceSession":{}}}}}
            """.utf8)
            var state = try JSONDecoder().decode(WorkspaceManifest.State.self, from: data)
            state.focusedSurface = id.uuidString
            return .init(id: UUID(), state: state)
        }
        let screen = try #require(NSScreen.main).visibleFrame
        let frame = CGRect(x: screen.minX + 20, y: screen.minY + 20, width: 720, height: 460)
        return .init(id: UUID(), tabs: tabs, selected: tabs[0].id, frame: frame,
                     screen: screen, canvas: nil, browsing: false)
    }

    @Test func readsMixedPanesAndCanvasWithoutLaunchingProcesses() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let location = try await WorkspaceRestoreDirectory.inspect(WorkspaceRestoreDirectory.physicalPath(files.temporaryDirectory.path))
        let encoded = try #require(String(data: try JSONEncoder().encode(location), encoding: .utf8))
        let project = UUID()
        let note = UUID()
        let store = try WorkspaceRestoreStore(directory: root)
        var generation: Int64 = 0
        for count in [1, 10, 30, 50, 100] {
            let tabs = try (0..<count).map { index -> WorkspaceManifest.Tab in
                let fields: String
                switch index % 5 {
                case 2, 3:
                    let tool: WorkspaceAgent = index % 5 == 2 ? .claude : .codex
                    fields = #""kind":"agent","agent":{"tool":"\#(tool.rawValue)","sessionID":"\#(UUID())"}"#
                case 4:
                    fields = """
                    "kind":"persistent","workspacePersistent":{"id":"\(UUID())","user":\(geteuid()),
                    "server":42,"started":7,"number":\(index),"created":8}
                    """
                default: fields = #""kind":"shell""#
                }
                let data = Data("""
                {"uuid":"\(UUID())","binding":"\(UUID())","directory":\(encoded),"pwd":"\(location.path)",
                "workspaceSession":{"projectID":"\(project)","groupID":"\(note)"},\(fields)}
                """.utf8)
                let record = try JSONDecoder().decode(WorkspacePaneRecord.self, from: data)
                return .init(id: UUID(), state: .init(
                    focusedSurface: record.id.uuidString, surfaceTree: .init(view: record),
                    effectiveFullscreenMode: nil, tabColor: nil, titleOverride: nil, sidebarMode: .workspace
                ))
            }
            let ids = tabs.flatMap { $0.state.surfaceTree.map(\.id) }
            var canvas = WorkspaceCanvasLayout()
            canvas.reconcile(ids + [note], groups: [.init(members: ids, note: note)], width: 1440)
            canvas.center = .init(x: 240, y: 160)
            canvas.scale = 0.75
            let model = WorkspaceManifest.Group(id: UUID(), tabs: tabs, selected: tabs[0].id,
                                                frame: .zero, screen: .zero, canvas: canvas, browsing: true)
            generation = try store.commit(.init(groups: [model]), replacing: generation)
            let before = TerminalController.all.flatMap { $0.surfaceTree.map(\.id) }
            let start = ContinuousClock.now
            let snapshot = try store.read()
            let elapsed = start.duration(to: .now)
            let saved = try #require(snapshot.manifest.groups.first)
            #expect(saved.tabs.flatMap { $0.state.surfaceTree.map(\.id) } == ids)
            #expect(saved.canvas == canvas)
            #expect(TerminalController.all.flatMap { $0.surfaceTree.map(\.id) } == before)
            let bytes = try JSONEncoder().encode(snapshot.manifest).count
            #expect(bytes <= 128 * 1024)
            NSLog("Workspace manifest read: %d panes, %d bytes, %@", count, bytes, String(describing: elapsed))
        }
    }

    @Test func selectedShellIsClaimedOnceAndConfirmsItsDirectory() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let location = try await WorkspaceRestoreDirectory.inspect(WorkspaceRestoreDirectory.physicalPath(root.path))
        let encoded = try #require(String(data: try JSONEncoder().encode(location), encoding: .utf8))
        let data = Data("""
        {"uuid":"\(UUID())","kind":"shell","binding":"\(UUID())","pwd":"\(location.path)","directory":\(encoded)}
        """.utf8)
        let record = try JSONDecoder().decode(WorkspacePaneRecord.self, from: data)
        let (restore, window, view) = try openRestoreTestPane(record, directory: root.appendingPathComponent("Store"))
        defer { window.close() }
        #expect(view.surface == nil)
        view.activateRestoredShell(using: restore)
        view.activateRestoredShell(using: restore)
        for _ in 0..<200 where view.isCheckingWorkspace {
            try await Task.sleep(for: .milliseconds(10))
        }
        let shell = try #require(view.surfaceModel)
        #expect(view.restoreAttempted)
        #expect(!view.restoreUnconfirmed)
        #expect(try restore.writer.sync { try $0.outstandingBindings() }.isEmpty)
        view.activateRestoredShell(using: restore)
        #expect(view.surfaceModel === shell)
        shell.sendText("pwd -P > receipt")
        shell.sendKeyEvent(.init(key: .enter))
        let receipt = root.appendingPathComponent("receipt")
        for _ in 0..<100 {
            if (try? String(contentsOf: receipt, encoding: .utf8)) == location.path + "\n" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try String(contentsOf: receipt, encoding: .utf8) == location.path + "\n")
    }

    @Test func deferredWindowKeepsOneNativeReferenceAndFullscreenUntilMount() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let model = try group(count: 2, fullscreen: .nonNative)
        let restored = try model.open(app, structureOnly: true, deferInitialContent: true)
        defer { restored.windows.forEach { $0.close() } }
        try restored.present(mountContent: false)
        let owners = try restored.windows.map { try #require($0.terminalController) }
        owners.forEach { $0.syncRestoration() }
        #expect(restored.windows.filter(\.isRestorable) == [restored.active])
        let saved = WorkspaceManifest.Group.capture(owners, selected: owners[0], window: restored.active)
        #expect(saved.tabs[0].state.effectiveFullscreenMode == .nonNative)
        #expect(owners.allSatisfy { $0.deferredContent })
    }

    @Test func backgroundWindowMountsOnDemand() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let model = try group(count: 1)
        let restored = try model.open(app, structureOnly: true, deferInitialContent: true)
        let window = restored.active
        defer { window.close() }
        try restored.present(mountContent: false)
        let owner = try #require(window.terminalController)
        owner.sidebar.refresh()
        #expect(owner.deferredContent)
        #expect(window.isVisible)
        #expect(!window.isKeyWindow)
        #expect(window.displayOptionsView == nil)
        #expect(window.workspaceContextView == nil)
        #expect(!(window.contentView is TerminalViewContainer))
        #expect(window.frame == model.frame)
        #expect(owner.surfaceTree.map(\.id) == model.tabs[0].state.surfaceTree.map(\.id))
        owner.mountRestoredContent()
        #expect(window.contentView is TerminalViewContainer)
        #expect(window.tabColor == .blue)
        #expect(owner.titleOverride == "Saved")
        #expect(window.frame == model.frame)
        #expect(owner.surfaceTree.map(\.id) == model.tabs[0].state.surfaceTree.map(\.id))
    }

    @Test func exposedBackgroundGroupShowsOnlyItsSelectedTabWithoutTakingFocus() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let model = try group(count: 2)
        let restored = try model.open(app, structureOnly: true, deferInitialContent: true)
        defer { restored.windows.forEach { $0.close() } }
        try restored.present(mountContent: false)
        let window = restored.active
        window.orderFront(nil)
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        if session?["CGSSessionScreenIsLocked"] as? Bool == true || session?[kCGSessionOnConsoleKey] as? Bool != true {
            // WindowServer cannot expose an ordered window behind the lock
            // screen. Exercise the same selected-tab gate with both states.
            let controller = try #require(window.terminalController)
            controller.mountBackgroundContent(ifExposed: [])
            #expect(controller.deferredContent)
            controller.mountBackgroundContent(ifExposed: .visible)
        }
        for _ in 0..<100 where !(window.contentView is TerminalViewContainer) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(window.contentView is TerminalViewContainer)
        #expect(!window.isKeyWindow)
        #expect(window.frame == model.frame)
        #expect(restored.windows.last?.terminalController?.deferredContent == true)
        for tab in restored.windows {
            let owner = try #require(tab.terminalController)
            #expect(owner.surfaceTree.allSatisfy { $0.surface == nil })
        }
    }

    @Test func capturingBackgroundCanvasDoesNotMountContent() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var model = try group(count: 1)
        model.browsing = true
        model.target = model.tabs[0].state.surfaceTree.first?.id
        let restored = try model.open(app, structureOnly: true, deferInitialContent: true)
        let window = restored.active
        defer { window.close() }
        try restored.present(mountContent: false)
        let owner = try #require(window.terminalController)
        let saved = WorkspaceManifest.Group.capture([owner], selected: owner, window: window)
        #expect(saved.browsing)
        #expect(saved.target == model.target)
        #expect(saved.tabs.first?.state.titleOverride == "Saved")
        #expect(saved.tabs.first?.state.tabColor == .blue)
        #expect(owner.deferredContent)
    }

    @Test func pressureOnlyEvictsIdleBackgroundContent() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let restored = try group(count: 3).open(app, structureOnly: true)
        defer { restored.windows.forEach { $0.close() } }
        try restored.present()
        let idle = try #require(restored.windows[1].terminalController)
        let live = try #require(restored.windows[2].terminalController)
        idle.mountRestoredContent()
        live.mountRestoredContent()
        let ids = idle.surfaceTree.map(\.id)
        let accessories = restored.windows[1].titlebarAccessoryViewControllers
        let pane = Ghostty.SurfaceView(try #require(app.app), baseConfig: .init())
        let first = try #require(live.surfaceTree.first)
        live.surfaceTree = try live.surfaceTree.inserting(view: pane, at: first, direction: .right)
        let handle = try #require(pane.surface)
        for level: DispatchSource.MemoryPressureEvent in [.warning, .critical] {
            WorkspaceMemoryPressure.shared.handlePressure(level: level)
            #expect(idle.deferredContent)
            #expect(!(idle.window?.contentView is TerminalViewContainer))
            #expect(idle.surfaceTree.map(\.id) == ids)
            #expect(restored.active.contentView is TerminalViewContainer)
            #expect(live.window?.contentView is TerminalViewContainer)
            #expect(pane.surface == handle)
            idle.mountRestoredContent()
            #expect(idle.window?.contentView is TerminalViewContainer)
            #expect(restored.windows[1].titlebarAccessoryViewControllers == accessories)
        }
    }
}

/// The hosted suites run concurrently. Keep their focus independent of the
/// WindowServer key window without bypassing the actual first responder.
private final class RestoreInputWindow: TerminalWindow {
    override var isKeyWindow: Bool { true }
}

/// Use the same persisted membership, selection and view construction as a native callback.
@MainActor
func openRestoreTestPane(
    _ record: WorkspacePaneRecord, directory: URL
) throws -> (WorkspaceRestore, NSWindow, Ghostty.SurfaceView) {
    let app = try #require(NSApp.delegate as? AppDelegate).ghostty
    let state = WorkspaceManifest.State(
        focusedSurface: record.id.uuidString, surfaceTree: .init(view: record),
        effectiveFullscreenMode: nil, tabColor: nil, titleOverride: nil, sidebarMode: .workspace
    )
    let tab = WorkspaceManifest.Tab(id: UUID(), state: state)
    let group = WorkspaceManifest.Group(id: UUID(), tabs: [tab], selected: tab.id,
                                        frame: .init(x: 60, y: 60, width: 720, height: 460),
                                        screen: .zero, canvas: nil, browsing: false)
    do {
        let store = try WorkspaceRestoreStore(directory: directory)
        try store.commit(.init(groups: [group]), replacing: 0)
    }
    let restore = WorkspaceRestore(suppressed: false)
    try restore.openStore(directory: directory, policy: "default")
    let original = try #require(try restore.restore(group.id, app: app) as? TerminalWindow)
    restore.finishLaunch(app)
    let owner = try #require(original.terminalController)
    let view = try #require(owner.focusedSurface)
    let window = RestoreInputWindow(contentRect: group.frame, styleMask: [.titled, .resizable],
                                    backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    original.delegate = nil
    owner.window = window
    window.delegate = owner
    window.contentView = original.contentView
    original.close()
    owner.sidebar.attach(to: window, config: app.config)
    owner.sidebar.applyLayout(mode: .workspace, visible: false, lightTabPosition: nil)
    owner.bindFocusedSurface(view)
    window.makeFirstResponder(view)
    try #require(window.firstResponder === view)
    return (restore, window, view)
}
