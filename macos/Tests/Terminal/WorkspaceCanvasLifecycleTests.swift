import AppKit
import Combine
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

    @Test func wheelPublishesOncePerNonzeroPan() throws {
        func wheel(_ x: Int32, _ y: Int32) throws -> NSEvent {
            let event = try #require(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
            event.flags = []
            return try #require(NSEvent(cgEvent: event))
        }

        let tab = try makeTab()
        defer { tab.window?.close() }
        let canvas = try open(tab)
        let input = WorkspaceCanvasInput.InputView(canvas: canvas)
        canvas.layout.scale = 0.5
        let original = canvas.layout.center
        var changes = 0
        let board = canvas.viewport.objectWillChange.sink { changes += 1 }
        defer { board.cancel() }

        input.scrollWheel(with: try wheel(12, -9))
        #expect(changes == 1)
        #expect(canvas.layout.center == CGPoint(x: original.x - 24, y: original.y + 18))
        input.scrollWheel(with: try wheel(0, 0))
        #expect(changes == 1)
        input.scrollWheel(with: try wheel(0, 1))
        #expect(changes == 2)
        input.scrollWheel(with: try wheel(1, 0))
        #expect(changes == 3)
        #expect(canvas.layout.center == CGPoint(x: original.x - 26, y: original.y + 16))
    }

    @Test func panTranslatesOnlyTheVisibleLayerUntilACardCrossesTheEdge() {
        let size = CGSize(width: 400, height: 300)
        let first = UUID()
        let second = UUID()
        let left = CGRect(x: -300, y: -20, width: 240, height: 140)
        let right = CGRect(x: 430, y: -20, width: 240, height: 140)
        var camera = WorkspaceCanvasLayout(frames: [first: left, second: right], scale: 0.5)
        let original = camera.visibleTiles(in: size)
        #expect(original.frames == [first: left])

        camera.center = CGPoint(x: 24, y: -16)
        #expect(camera.visibleTiles(in: size) == original)
        let rect = original.screen(left, in: size)
        let translated = rect.offsetBy(dx: -camera.center.x * camera.scale, dy: -camera.center.y * camera.scale)
        #expect(translated == camera.screen(left, in: size))

        camera.center.x = 32
        #expect(camera.visibleTiles(in: size).frames == [first: left, second: right])
        camera.center.x = 400
        #expect(camera.visibleTiles(in: size).frames == [second: right])
        camera.scale = 0.25
        #expect(camera.visibleTiles(in: size).frames == [first: left, second: right])
    }

    @Test func panningPublishesTheViewportWithoutRebuildingTheToolbar() throws {
        let tab = try makeTab()
        defer { tab.window?.close() }
        let canvas = try open(tab)
        let original = canvas.layout
        var boardChanges = 0
        var toolbarChanges = 0
        let board = canvas.viewport.objectWillChange.sink { boardChanges += 1 }
        let toolbar = canvas.objectWillChange.sink { toolbarChanges += 1 }
        defer { board.cancel(); toolbar.cancel() }

        for _ in 0..<100 { canvas.layout.center.x += 1 }
        #expect(boardChanges == 100)
        #expect(toolbarChanges == 0)
        #expect(canvas.layout.center.x == original.center.x + 100)
        #expect(canvas.layout.frames == original.frames)
        canvas.save()
        #expect(tab.sidebar.savedCanvas == canvas.layout)

        canvas.layout.zoom(by: 0.8, at: .zero, in: canvas.size)
        #expect(boardChanges == 101)
        #expect(toolbarChanges == 1)
        canvas.selection = []
        #expect(toolbarChanges == 2)
    }

    @Test func panningPreservesManualTerminalSizeAndRestoresTheLastViewport() throws {
        let tab = try makeTab()
        defer { tab.window?.close() }
        let target = try #require(tab.surfaceTree.first)
        let canvas = try open(tab)
        canvas.layout.resized.insert(target.id)
        canvas.applySize(target.id)
        let size = try #require(target.canvasContentSize)
        let original = canvas.layout
        let selection = canvas.selection

        for displacement in [-1024.25, -0.5, 0, 0.5, 1024.25] {
            canvas.layout.center = CGPoint(x: displacement, y: -displacement)
            #expect(canvas.layout.frames == original.frames)
            #expect(canvas.layout.scale == original.scale)
            #expect(target.canvasContentSize == size)
            #expect(canvas.selection == selection)
        }

        let expected = canvas.layout
        tab.sidebar.closeCanvas()
        #expect(tab.sidebar.savedCanvas == expected)
        let reopened = try open(tab)
        #expect(reopened.layout == expected)
        #expect(target.canvasContentSize == size)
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

extension WorkspaceCanvasLifecycleTests {
    @Test func freshCanvasUsesCompactArrangementAndPreservesSavedPositions() throws {
        let tab = try makeTab()
        defer { tab.window?.close() }
        let first = try #require(tab.surfaceTree.first)
        var anchor = first
        for _ in 0..<3 {
            let next = try paused(in: tab.ghostty)
            tab.surfaceTree = try tab.surfaceTree.inserting(view: next, at: anchor, direction: .right)
            anchor = next
        }
        let board = WorkspaceCanvas(tab.sidebar)
        let size = CGSize(width: 960, height: 600)
        board.update(size: size)
        let initial = board.layout
        let bounds = initial.frames.values.reduce(CGRect.null) { $0.union($1) }
        #expect(bounds.size == CGSize(width: 948, height: 576))
        board.arrange()
        #expect(board.layout == initial)

        tab.sidebar.openCanvas()
        let deferred = try #require(tab.sidebar.canvas)
        deferred.update(size: .zero)
        let earlySnapshot = tab.sidebar.windowCanvasLayout
        #expect(earlySnapshot == nil)
        #expect(tab.sidebar.savedCanvas == nil)
        deferred.resizeViewport(size)
        #expect(deferred.layout == initial)
        #expect(tab.sidebar.windowCanvasLayout == initial)
        tab.sidebar.closeCanvas()

        let panes = Dictionary(uniqueKeysWithValues: initial.frames.keys.map { ($0, $0) })
        tab.sidebar.savedCanvas = earlySnapshot?.restored(panes: panes, groups: [])
        let recovered = try open(tab)
        #expect(recovered.layout == initial)

        var manual = board.layout
        manual.frames[first.id]?.origin = CGPoint(x: -310, y: 140)
        manual.center = CGPoint(x: 45, y: 72)
        manual.scale = 0.68
        recovered.layout = manual
        let snapshot = try #require(tab.sidebar.windowCanvasLayout)
        #expect(snapshot == manual)
        tab.sidebar.closeCanvas()
        tab.sidebar.savedCanvas = snapshot.restored(panes: panes, groups: [])
        let restored = try open(tab)
        #expect(restored.layout == manual)
    }

    @Test func explicitGroupArrangementPublishesOnlyTheFittedLayoutAndRestoresIt() throws {
        let tab = try makeTab()
        defer { tab.window?.close() }
        let first = try #require(tab.surfaceTree.first)
        let second = try paused(in: tab.ghostty)
        let last = try paused(in: tab.ghostty)
        tab.surfaceTree = try tab.surfaceTree.inserting(view: second, at: first, direction: .right)
            .inserting(view: last, at: second, direction: .right)
        let canvas = try open(tab)
        canvas.resizeViewport(.init(width: 760, height: 480))
        canvas.layout.frames[first.id]?.size.height = 576
        canvas.layout.resized = [first.id]
        canvas.applySize(first.id)
        let manualSize = first.canvasContentSize
        canvas.selection = [last.id]
        var updates = [WorkspaceCanvasLayout]()
        let subscription = canvas.viewport.$layout.dropFirst().sink { updates.append($0) }
        defer { subscription.cancel() }
        canvas.arrange(.taskGroups)
        let result = canvas.layout
        #expect(updates == [result])
        #expect(result.frames[last.id]?.origin == CGPoint(x: 488, y: 302))
        #expect(tab.sidebar.savedCanvas == result)
        #expect(first.canvasContentSize == manualSize)
        canvas.selection = []
        canvas.arrange(.taskGroups)
        #expect(canvas.layout == result)
        canvas.resizeViewport(.init(width: 390, height: 844))
        #expect(canvas.layout.frames == result.frames)
        canvas.arrange(.taskGroups)
        let portrait = canvas.layout
        #expect(portrait.frames[second.id]?.origin == CGPoint(x: 0, y: 604))
        tab.sidebar.closeCanvas()
        let reopened = try open(tab)
        #expect(reopened.layout == portrait)
        #expect(first.canvasContentSize == manualSize)
        // The reopened 960 × 600 viewport fits three columns at a larger scale than two.
        reopened.arrange(.grid)
        let grid = reopened.layout
        #expect(grid.frames[last.id]?.origin == CGPoint(x: 976, y: 0))
        #expect(abs(grid.scale - 912.0 / 1436) < 0.000001)
        reopened.resizeViewport(.init(width: 390, height: 844))
        #expect(reopened.layout.frames == grid.frames)
        reopened.arrange(.grid)
        #expect(reopened.layout.frames[last.id]?.origin == CGPoint(x: 0, y: 906))
        #expect(tab.sidebar.savedCanvas == reopened.layout)
        #expect(first.canvasContentSize == manualSize)
    }
}
