import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceCanvasInlineTests {
    @Test func nativeRendererReturnsToItsOriginalScrollView() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        config.command = "/bin/sleep 20"
        config.initialInput = ""
        let surface = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        let core = try #require(surface.surface)
        let original = SurfaceScrollView(contentSize: .init(width: 640, height: 480), surfaceView: surface)
        original.frame.size = .init(width: 640, height: 480)
        original.layoutSubtreeIfNeeded()
        let parent = try #require(surface.superview)
        let saved = surface.frame
        let allocation = CGSize(width: 490, height: 230)
        surface.canvasContentSize = allocation
        let input = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        let rect = CGRect(x: 180, y: 70, width: 400, height: 200)
        let mounted = WorkspaceCanvasInline(surface: surface, in: input, frame: rect)
        #expect(surface.isDescendant(of: input))
        #expect(surface.canvasContentSize == nil)
        original.needsLayout = true
        original.layoutSubtreeIfNeeded()
        #expect(surface.frame.size == rect.size)
        surface.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange())
        #expect(surface.hasMarkedText())
        mounted.restore()
        #expect(!surface.hasMarkedText())
        #expect(surface.superview === parent)
        #expect(surface.frame == saved)
        #expect(surface.canvasContentSize == allocation)
        #expect(surface.surface == core)
        #expect(input.subviews.isEmpty)
    }

    @Test func sidebarCanvasButtonTracksInlineEntryAndReturn() throws {
        let (owner, target, _) = try inlineSplit()
        let window = try #require(owner.window)
        defer { window.close() }
        let canvas = try #require(owner.sidebar.canvas)
        let input = try #require(canvas.inputView)
        let frame = try #require(input.subviews.first { $0 is SurfaceScrollView }?.frame)
        canvas.endInline()
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: owner.sidebar)
            .interfaceLanguage()
            .environment(\.accessibilityEnabled, true)
            .environment(\.sidebarRowSize, .medium)
            .frame(width: 236, height: 400))
        let probe = ControlFeedbackProbe(host: host)
        let panel = probe.show()
        defer { panel.close() }
        let point = panel.convertPoint(toScreen: host.convert(CGPoint(x: 65, y: 347), to: nil))
        func checkButton(_ label: String) throws {
            try probe.wait("Expected the sidebar action to read \(label)") {
                host.layoutSubtreeIfNeeded()
                let button = host.accessibilityHitTest(point) as AnyObject?
                return button?.accessibilityIdentifier?() == "WorkspaceCanvas" && button?.accessibilityLabel?() == label
            }
        }
        try checkButton(localized("Back to Terminal"))
        // Reuse the fixture's mount without requiring a key window. Like Return,
        // this changes inline state without changing the selected card.
        canvas.inline = WorkspaceCanvasInline(surface: target, in: input, frame: frame)
        try #require(window.makeFirstResponder(target))
        try checkButton(localized("Back to Browsing"))
        owner.toggleWorkspaceCanvas(nil)
        #expect(canvas.inline == nil && owner.sidebar.canvas === canvas)
        try checkButton(localized("Back to Terminal"))
        owner.toggleWorkspaceCanvas(nil)
        #expect(owner.sidebar.canvas == nil)
        try checkButton(localized("Session Canvas"))
    }

    @Test func accessibilityActivationReturnsBeforeSelectingAnotherCard() throws {
        let (owner, source, other) = try inlineSplit()
        let window = try #require(owner.window)
        defer { window.close() }
        let canvas = try #require(owner.sidebar.canvas)
        let input = try #require(canvas.inputView)
        source.setMarkedText("待", selectedRange: .init(location: 1, length: 0), replacementRange: NSRange())
        canvas.activateCard(other.id)
        #expect(canvas.selected === other)
        #expect(canvas.inline == nil && canvas.editing == nil)
        #expect(!source.hasMarkedText())
        #expect(window.firstResponder === input)
        canvas.editing = UUID()
        canvas.activateCard(source.id)
        #expect(canvas.selected === other)
    }

    @Test func closingAnotherSplitKeepsInlineCompositionUntilTheTargetLeaves() throws {
        let (owner, target, other) = try inlineSplit()
        defer { owner.window?.close() }
        let canvas = try #require(owner.sidebar.canvas)
        let mounted = try #require(canvas.inline)
        canvas.layout.resized.insert(target.id)
        target.setMarkedText("待", selectedRange: .init(location: 1, length: 0), replacementRange: NSRange())

        owner.surfaceTree = .init(view: target)
        canvas.update(size: canvas.size)
        #expect(canvas.layout.frames[other.id] == nil)
        #expect(canvas.inline === mounted)
        #expect(owner.window?.firstResponder === target)
        #expect(target.hasMarkedText())
        #expect(target.canvasContentSize == nil)

        owner.surfaceTree = .init(view: other)
        #expect(canvas.inline == nil)
        #expect(!target.hasMarkedText())
    }

    @Test func closingABackgroundTabKeepsInlineComposition() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let background = TerminalController(app, withBaseConfig: config)
        let tab = try #require(background.window)
        background.sidebar.setMode(.workspace)
        let (owner, target, _) = try inlineSplit(backgroundTab: tab)
        defer { owner.window?.close() }
        let canvas = try #require(owner.sidebar.canvas)
        let mounted = try #require(canvas.inline)
        try #require(background.sidebar.activeCanvas === canvas)
        target.setMarkedText("待", selectedRange: .init(location: 1, length: 0), replacementRange: NSRange())
        tab.close()
        canvas.update(size: canvas.size)
        #expect(canvas.inline === mounted)
        #expect(owner.window?.firstResponder === target)
        #expect(target.hasMarkedText())
    }

    @Test func onlyUnprotectedInlineContentIsAccessible() throws {
        let (owner, target, other) = try inlineSplit()
        defer { owner.window?.close() }
        let canvas = try #require(owner.sidebar.canvas)
        try #require(target.isCanvasInput && other.window === owner.window)
        #expect(target.isAccessibilityElement())
        #expect(target.accessibilityValue() != nil)
        #expect(!other.isAccessibilityElement())
        #expect(other.accessibilityValue() == nil)

        target.passwordInput = true
        #expect(!target.isAccessibilityElement())
        #expect(target.accessibilityValue() == nil)
        target.passwordInput = false
        canvas.endInline()
        owner.window?.contentView?.addSubview(target)
        #expect(!target.isAccessibilityElement())
        #expect(target.accessibilityValue() == nil)
    }

    @Test func queuedSplitMoveCannotResignTheInlineRenderer() async throws {
        let (owner, target, other) = try inlineSplit()
        defer { owner.window?.close() }
        let canvas = try #require(owner.sidebar.canvas)
        let window = try #require(owner.window)
        try #require(target.isCanvasInput && other.window === window)
        // The unit test's window can be offscreen. Establish the focus state
        // a key window reports before draining a delayed split navigation.
        target.focusDidChange(true)
        Ghostty.moveFocus(to: other, from: target)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(window.firstResponder === target)
        #expect(target.focused)
        #expect(canvas.inline?.surface === target)
        canvas.endInline()
    }

    @Test func previousScrollGestureCannotRevokeInlineInput() throws {
        let (owner, target, _) = try inlineSplit()
        defer { owner.window?.close() }
        let canvas = try #require(owner.sidebar.canvas)
        let input = try #require(canvas.inputView)
        let layout = canvas.layout
        let mounted = try #require(canvas.inline)
        target.setMarkedText("待", selectedRange: .init(location: 1, length: 0), replacementRange: NSRange())

        func scroll(phase: Int64, momentum: Int64 = 0) throws {
            let event = try #require(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 2, wheel2: 0, wheel3: 0))
            event.flags = []
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
            input.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
        }

        // Core Graphics encodes phases differently from NSEvent.Phase.
        try scroll(phase: 128) // may begin
        try scroll(phase: 2) // changed
        try scroll(phase: 4) // ended
        try scroll(phase: 8) // cancelled
        for phase in 1...3 { try scroll(phase: 0, momentum: Int64(phase)) }
        #expect(canvas.inline === mounted)
        #expect(canvas.layout == layout)
        #expect(target.hasMarkedText())
        #expect(owner.window?.firstResponder === target)

        try scroll(phase: 1) // began
        #expect(canvas.inline == nil)
        #expect(canvas.layout.center != layout.center)
        #expect(!target.hasMarkedText())
        #expect(owner.window?.firstResponder === input)
    }

    @Test func viewportResizeRepositionsAnActiveCardWithoutRemounting() throws {
        let (owner, target, _) = try inlineSplit()
        defer { owner.window?.close() }
        let canvas = try #require(owner.sidebar.canvas)
        let window = try #require(owner.window)
        let mounted = try #require(canvas.inline)
        let input = try #require(canvas.inputView)
        let host = try #require(input.subviews.first { $0 is SurfaceScrollView })
        let originalSize = target.frame.size
        target.setMarkedText("待", selectedRange: .init(location: 1, length: 0), replacementRange: NSRange())
        input.frame.size = .init(width: 1000, height: 740)
        canvas.resizeViewport(input.frame.size)
        #expect(canvas.inline === mounted)
        #expect(host.frame == CGRect(x: 273, y: 285, width: 454, height: 218))
        #expect(target.frame.size == originalSize)
        #expect(target.hasMarkedText())
        #expect(window.firstResponder === target)
        input.frame.size = .init(width: 180, height: 110)
        canvas.resizeViewport(input.frame.size)
        #expect(canvas.inline == nil)
        #expect(!target.hasMarkedText())
        #expect(window.firstResponder === input)
    }

    private func inlineSplit(backgroundTab: NSWindow? = nil) throws -> (TerminalController, Ghostty.SurfaceView, Ghostty.SurfaceView) {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        config.command = "/bin/sleep 15"
        config.initialInput = ""
        let target = Ghostty.SurfaceView(handle, baseConfig: config)
        let other = Ghostty.SurfaceView(handle, baseConfig: config)
        let tree = try SplitTree(view: target).inserting(view: other, at: target, direction: .right)
        let owner = TerminalController(app, withSurfaceTree: tree)
        let window = try #require(owner.window)
        // Supply a single native input view. If the SwiftUI board also
        // appears while the queue drains, it replaces this test's mount.
        window.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        owner.sidebar.setMode(.workspace)
        if let backgroundTab {
            window.tabbingIdentifier = UUID().uuidString
            backgroundTab.tabbingIdentifier = window.tabbingIdentifier
            window.makeKeyAndOrderFront(nil)
            try #require(window.addTabbedWindowSafely(backgroundTab, ordered: .below))
            window.makeKeyAndOrderFront(nil)
        }
        owner.sidebar.openCanvas()
        let canvas = try #require(owner.sidebar.canvas)
        let input = WorkspaceCanvasInput.InputView(canvas: canvas)
        window.contentView?.addSubview(input)
        window.contentView?.addSubview(other)
        input.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        canvas.update(size: input.frame.size)
        canvas.layout.frames[target.id] = CGRect(x: 0, y: 0, width: 460, height: 274)
        canvas.layout.locate(target.id, in: canvas.size)
        canvas.selection = [target.id]
        canvas.inline = WorkspaceCanvasInline(
            surface: target, in: input, frame: CGRect(x: 173, y: 215, width: 454, height: 218))
        try #require(window.makeFirstResponder(target))
        return (owner, target, other)
    }
}
