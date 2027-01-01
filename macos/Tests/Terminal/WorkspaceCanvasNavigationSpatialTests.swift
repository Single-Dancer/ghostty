import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceCanvasNavigationSpatialTests {
    @Test func directionUsesProjectionThenDistanceAndStableOrder() {
        let source = UUID(), above = UUID(), below = UUID(), left = UUID(), right = UUID(), diagonal = UUID()
        let order = [source, above, below, left, right, diagonal]
        let rect = CGRect(x: 0, y: 0, width: 460, height: 274)
        var layout = WorkspaceCanvasLayout()
        layout.frames = [
            source: rect,
            above: rect.offsetBy(dx: 0, dy: -480),
            below: rect.offsetBy(dx: 0, dy: 480),
            left: rect.offsetBy(dx: -380, dy: 36),
            right: rect.offsetBy(dx: 1280, dy: -45),
            diagonal: rect.offsetBy(dx: 100, dy: 302)
        ]
        for scale: CGFloat in [0.1, 0.5, 2] {
            layout.center = .init(x: 1700 * scale, y: -500)
            layout.scale = scale
            #expect(layout.neighbor(of: source, toward: .left, in: order) == left)
            #expect(layout.neighbor(of: source, toward: .right, in: order) == right)
            #expect(layout.neighbor(of: source, toward: .down, in: order) == diagonal)
            #expect(layout.neighbor(of: source, toward: .up, in: order) == above)
            #expect(layout.neighbor(of: above, toward: .up, in: order) == nil)
        }
        layout.frames[above] = rect.offsetBy(dx: 488, dy: -302)
        layout.frames[below] = rect.offsetBy(dx: 488, dy: 302)
        #expect(layout.neighbor(of: source, toward: .right, in: [above, below]) == above)
        #expect(layout.neighbor(of: source, toward: .right, in: [below, above]) == below)
    }

    @Test func revealingOnlyPansTheRequiredAxisAndNeverChangesZoom() throws {
        var layout = WorkspaceCanvasLayout()
        let id = UUID()
        layout.frames[id] = .init(x: 1000, y: 0, width: 460, height: 274)
        layout.scale = 0.5
        let size = CGSize(width: 800, height: 540)
        layout.reveal(id, in: size)
        let rect = layout.screen(try #require(layout.frames[id]), in: size)
        #expect(rect.maxX == 800)
        #expect(layout.center.y == 0)
        #expect(layout.scale == 0.5)
        let stable = layout
        layout.reveal(id, in: size)
        #expect(layout == stable)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func shiftExtendsFromEndpointAndClosingTargetOnlyRemovesItsSelection() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        config.workspaceSession.projectID = UUID()
        let first = Ghostty.SurfaceView(handle, baseConfig: config)
        let second = Ghostty.SurfaceView(handle, baseConfig: config)
        let third = Ghostty.SurfaceView(handle, baseConfig: config)
        let pair = try SplitTree(view: first).inserting(view: second, at: first, direction: .right)
        let tree = try pair.inserting(view: third, at: second, direction: .right)
        let owner = TerminalController(app, withSurfaceTree: tree)
        let window = try #require(owner.window as? TerminalWindow)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        window.tabbingIdentifier = UUID().uuidString
        window.makeKeyAndOrderFront(nil)
        owner.focusedSurface = first
        owner.sidebar.openCanvas()
        let board = try #require(owner.sidebar.canvas)
        // Leave room for all three cards in the same row for repeated Right Arrow.
        let size = CGSize(width: 1500, height: 520)
        board.update(size: size)
        try #require(board.layout.neighbor(of: second.id, toward: .right, in: board.ids) == third.id)
        board.selection = []
        let input = WorkspaceCanvasInput.InputView(canvas: board)
        window.contentView?.addSubview(input)
        try #require(window.makeFirstResponder(input))
        func arrow(_ shift: Bool, repeated: Bool = false) throws {
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}", isARepeat: repeated, keyCode: 124
            )))
        }
        try arrow(false)
        #expect(board.selection == [first.id])
        try arrow(true)
        #expect(board.selection == [first.id, second.id])
        #expect(board.endpoint == second.id)
        board.enter()
        #expect(window.firstResponder === input)
        try arrow(false, repeated: true)
        #expect(board.selection == [third.id])
        try arrow(false)
        #expect(board.selection == [third.id])
        owner.surfaceTree = pair
        board.update(size: size)
        #expect(board.selection.isEmpty)
        #expect(board.endpoint == nil)
        #expect(window.firstResponder === input)
        owner.sidebar.closeCanvas()
        #expect(window.consumedShortcutKeys.contains(124))
    }
}
