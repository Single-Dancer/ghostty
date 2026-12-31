import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceCanvasLifecycleTests {
    private func paused(in app: Ghostty.App) throws -> Ghostty.SurfaceView {
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null"
        let surface = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        try #require(surface.surface == nil)
        surface.pwd = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        return surface
    }

    private func makeTab(after parent: TerminalController? = nil) throws -> TerminalController {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let surface = try paused(in: app)
        let tab = TerminalController(app, withSurfaceTree: .init(view: surface), parent: parent?.window)
        tab.sidebar.applyLayout(mode: .workspace, visible: true, lightTabPosition: nil)
        let window = try #require(tab.window as? TerminalWindow)
        window.tabbingIdentifier = parent?.window?.tabbingIdentifier ?? UUID().uuidString
        if let previous = parent?.window {
            try #require(previous.addTabbedWindowSafely(window, ordered: .above))
            previous.tabGroup?.selectedWindow = window
        }
        window.makeKeyAndOrderFront(nil)
        tab.focusedSurface = surface
        return tab
    }

    private func open(_ tab: TerminalController) throws -> WorkspaceCanvas {
        tab.sidebar.openCanvas()
        let board = try #require(tab.sidebar.canvas)
        board.update(size: .init(width: 960, height: 600))
        return board
    }

    @Test func enteringEarlierTabKeepsLatestArrangement() throws {
        let original = try makeTab()
        defer { original.window?.close() }
        let target = try #require(original.surfaceTree.first)
        _ = try open(original)
        let other = try makeTab(after: original)
        defer { other.window?.close() }
        let canvas = try open(other)
        canvas.layout.frames[target.id]?.origin = CGPoint(x: -870, y: 941)
        canvas.layout.center = CGPoint(x: -200, y: 881)
        canvas.layout.scale = 0.61
        canvas.selection = [target.id]
        canvas.save()
        let expected = canvas.layout
        canvas.enter()
        let returned = try open(original)
        #expect(returned.layout == expected)
    }

    @Test func newTabCapturesExistingLayoutBeforeOpeningCanvas() async throws {
        let original = try makeTab()
        defer { original.window?.close() }
        let canvas = try open(original)
        canvas.layout.center = CGPoint(x: -310, y: 702)
        canvas.layout.scale = 0.62
        original.sidebar.closeCanvas()
        let other = try makeTab(after: original)
        defer { other.window?.close() }
        let restored = TerminalSidebarModel()
        TerminalRestorableState(from: other).restoreSidebar(restored)
        #expect(restored.savedCanvas == canvas.layout)
        let captured = try await WorkspaceSnapshot.capture(name: "Tabs", from: other.sidebar)
        #expect(captured.canvas == canvas.layout)
    }

    @Test func selectingNativeTabReleasesOnlyThatGroupsSizeOverrides() throws {
        let original = try makeTab()
        defer { original.window?.close() }
        let other = try makeTab(after: original)
        defer { other.window?.close() }
        let independent = try makeTab()
        defer { independent.window?.close() }
        let separate = try open(independent)
        let target = try #require(other.surfaceTree.first)
        let group = try #require(original.window?.tabGroup)
        group.selectedWindow = original.window
        let canvas = try open(original)
        canvas.layout.resized.insert(target.id)
        canvas.applySize(target.id)
        try #require(target.canvasContentSize != nil)
        other.window?.makeKeyAndOrderFront(nil)
        try #require(group.selectedWindow === other.window)
        #expect(target.canvasContentSize == nil)
        #expect(original.sidebar.canvas == nil)
        #expect(independent.sidebar.canvas === separate)
    }

    @Test func movingResizedTabToAnotherWindowReleasesItsSizeOverride() throws {
        let original = try makeTab()
        defer { original.window?.close() }
        let other = try makeTab(after: original)
        defer { other.window?.close() }
        let target = try #require(other.surfaceTree.first)
        let child = try #require(other.window)
        let group = try #require(original.window?.tabGroup)
        group.selectedWindow = original.window
        let canvas = try open(original)
        canvas.layout.resized.insert(target.id)
        canvas.applySize(target.id)
        try #require(target.canvasContentSize != nil)
        group.removeWindow(child)
        child.makeKeyAndOrderFront(nil)
        other.sidebar.refresh()
        try #require(!original.sidebar.windowTabs.contains { $0.window === child })
        #expect(target.canvasContentSize == nil)
        #expect(original.sidebar.canvas === canvas)
    }

    @Test func closingEnteredTabReturnsToSurvivingCanvas() async throws {
        let original = try makeTab()
        defer { original.window?.close() }
        let other = try makeTab(after: original)
        let child = try #require(other.window)
        defer { if child.contentView != nil { child.close() } }
        let target = try #require(other.surfaceTree.first)
        let group = try #require(original.window?.tabGroup)
        group.selectedWindow = original.window
        let canvas = try open(original)
        canvas.layout.center = CGPoint(x: 741, y: -136)
        canvas.layout.scale = 0.78
        canvas.selection = [target.id]
        canvas.enter()
        try #require(group.selectedWindow === child)
        try #require(other.sidebar.canvasInput == target.id)
        child.close()
        // Observe the surviving tab after the native group notifications drain.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let returned = try #require(original.sidebar.canvas)
        #expect(returned.layout.center == canvas.layout.center)
        #expect(returned.layout.scale == canvas.layout.scale)
    }

    @Test(arguments: [true, false])
    func closingMiddleTabRespectsAppKitSelection(switchedAway: Bool) throws {
        let original = try makeTab()
        defer { original.window?.close() }
        let middle = try makeTab(after: original)
        let child = try #require(middle.window)
        defer { if child.contentView != nil { child.close() } }
        let last = try makeTab(after: middle)
        defer { last.window?.close() }
        let target = try #require(middle.surfaceTree.first)
        let group = try #require(original.window?.tabGroup)
        group.selectedWindow = original.window
        let canvas = try open(original)
        canvas.selection = [target.id]
        canvas.enter()
        try #require(group.selectedWindow === child)
        if switchedAway { group.selectedWindow = last.window }
        child.close()
        let selected = try #require(original.window?.tabGroup?.selectedWindow)
        if switchedAway { #expect(selected === last.window) }
        for tab in [original, last] {
            #expect((tab.sidebar.canvas != nil) == (!switchedAway && selected === tab.window))
        }
    }

    @Test func detachingResizedPaneRestoresNativeSize() throws {
        let original = try makeTab()
        defer { original.window?.close() }
        let target = try #require(original.surfaceTree.first)
        let source = try paused(in: original.ghostty)
        original.surfaceTree = try original.surfaceTree.inserting(view: source, at: target, direction: .right)
        original.focusedSurface = target
        let canvas = try open(original)
        canvas.layout.resized.insert(source.id)
        canvas.applySize(source.id)
        try #require(source.canvasContentSize != nil)
        try #require(WorkspaceLayout(id: target.id).perform(.detach(source.id), in: original.sidebar))
        let detached = try #require(TerminalController.controller(owning: source) as? TerminalController)
        defer { detached.window?.close() }
        #expect(source.canvasContentSize == nil)
    }

    @Test func groupEditorIncludesSelectedSessionsWithHiddenSidebar() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory.resolvingSymlinksInPath())
        let tab = try makeTab()
        defer { tab.window?.close() }
        let surface = try #require(tab.surfaceTree.first)
        surface.workspaceSession.projectID = project.id
        tab.sidebar.setVisible(false)
        let canvas = try open(tab)
        canvas.selection = [surface.id]
        let section = try #require(tab.sidebar.workspaceSections(in: catalog).first { $0.id == project.id })
        let rows = WorkspaceGroupEditor.rows(in: section, editing: nil)
        #expect(Set(rows.map(\.id)) == canvas.selection)
    }
}
