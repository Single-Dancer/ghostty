import AppKit
import Testing
@testable import Ghostty

@MainActor
func littleTerminalTransferButton(in window: NSWindow) throws -> NSButton {
    let controls = window.titlebarAccessoryViewControllers.flatMap { $0.view.subviews }
    return try #require(controls.compactMap { $0 as? NSButton }.first {
        $0.action == #selector(LittleTerminalController.transfer)
    })
}

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct LittleTransferTests {
    @Test func transferButtonKeepsItsNativeHeightAndHitAreaWhenHighlighted() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let little = LittleTerminalController(app)
        let window = try #require(little.window)
        defer { window.close() }
        window.setFrame(NSRect(x: 0, y: 0, width: 320, height: 240), display: true)
        let bar = try #require(window.standardWindowButton(.closeButton)?.superview)
        let button = try littleTerminalTransferButton(in: window)
        window.layoutIfNeeded()
        let frame = button.convert(button.bounds, to: bar)
        #expect(abs(frame.height - button.intrinsicContentSize.height) <= 1)
        let paddingCenter = (frame.maxX + bar.bounds.maxX) / 2

        func hitsButton(at x: CGFloat) throws -> Bool {
            let point = NSPoint(x: x, y: frame.midY)
            try #require(bar.bounds.contains(point))
            let hit = bar.hitTest(bar.convert(point, to: bar.superview))
            return hit === button || hit?.isDescendant(of: button) == true
        }

        for highlighted in [false, true, false] {
            button.highlight(highlighted)
            bar.layoutSubtreeIfNeeded()
            #expect(button.convert(button.bounds, to: bar) == frame)
            for x in [frame.minX + 1, frame.midX, frame.maxX - 1] {
                #expect(try hitsButton(at: x))
            }
            for x in [frame.minX - 1, frame.maxX + 1, paddingCenter] {
                #expect(try !hitsButton(at: x))
            }
        }
    }

    @Test func nativeDropCannotAddAnOrdinarySessionToLittleTerminal() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let ordinary = TerminalController(app)
        let little = LittleTasks.shared.create(app)
        defer {
            ordinary.window?.close()
            little.window?.close()
        }
        _ = try #require(ordinary.window)
        little.animateIn()
        let source = try #require(ordinary.surfaceTree.first)
        let destination = try #require(little.surfaceTree.first)
        little.performSplitAction(.drop(.init(payload: source, destination: destination, zone: .right)))
        #expect(ordinary.surfaceTree.root == .leaf(view: source))
        #expect(little.surfaceTree.root == .leaf(view: destination))
        #expect(BaseTerminalController.controller(owning: source) === ordinary)
    }

    @Test func transferCannotCreateUndoStateUntilTheDestinationOwnsTheTerminal() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let tasks = LittleTasks.shared
        let little = tasks.create(app)
        little.animateIn()
        defer { little.window?.close() }
        let surface = try #require(little.surfaceTree.first)
        little.transfer()
        let target = try #require(BaseTerminalController.controller(owning: surface) as? TerminalController)
        defer { target.window?.close() }
        // The handoff cannot finish until the main actor yields to the focus check.
        try #require(little.transferring)
        #expect(target.undoState == nil)
        for _ in 0..<50 where tasks.windows.contains(little) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!tasks.windows.contains(little))
        #expect(target.undoState?.surfaceTree.first === surface)
    }

    @Test func toggleRestoresAMiniaturizedWindowInOnePress() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let little = LittleTasks.shared.create(app)
        little.animateIn()
        let window = try #require(little.window)
        defer { window.close() }
        let surface = try #require(little.surfaceTree.first)
        window.miniaturize(nil)
        for _ in 0..<50 where !window.isMiniaturized {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(window.isMiniaturized)
        little.toggle()
        for _ in 0..<50 where window.isMiniaturized {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(little.visible)
        #expect(!window.isMiniaturized)
        #expect(window.isVisible)
        #expect(little.surfaceTree.first === surface)
    }
}
