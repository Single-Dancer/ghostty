import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceFocusTests {
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate },
          arguments: TerminalSidebarMode.allCases)
    func attachedSplitReceivesInputBeforeTheNextRunLoopTurn(mode: TerminalSidebarMode) async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null" // No subprocesses are needed to exercise AppKit focus.
        let first = Ghostty.SurfaceView(handle, baseConfig: config)
        let second = Ghostty.SurfaceView(handle, baseConfig: config)
        let last = Ghostty.SurfaceView(handle, baseConfig: config)
        let tree = try SplitTree(view: first)
            .inserting(view: second, at: first, direction: .right)
            .inserting(view: last, at: second, direction: .right)
        let controller = TerminalController(app, withSurfaceTree: tree)
        controller.sidebar.setMode(mode)
        let window = try #require(controller.window)
        defer { window.close() }
        // Recovery placeholders normally replace the native surface views.
        let content = try #require(window.contentView)
        for view in [first, second, last] { content.addSubview(view) }
        window.makeKeyAndOrderFront(nil)
        try #require(window.makeFirstResponder(first))
        controller.focusedSurfaceDidChange(to: first)
        controller.sidebar.selectSession(second)
        #expect(controller.focusedSurface === second)
        controller.sidebar.selectSession(last)

        // Text goes to the responder, while Close and Zoom use the controller.
        #expect(window.firstResponder === last)
        #expect(controller.focusedSurface === last)
        #expect(controller.sidebar.focusedSession === last)

        // A native click can return to the original split before SwiftUI
        // observes any change. Always drain the main queue, even after success.
        try #require(window.makeFirstResponder(first))
        #expect(controller.focusedSurface === first)
        #expect(controller.sidebar.focusedSession === first)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        for _ in 0..<100 where controller.workspaceFocus.isSelecting {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.workspaceFocus.isSelecting)
        #expect(window.firstResponder === first)
        #expect(controller.focusedSurface === first)
        #expect(controller.sidebar.focusedSession === first)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func aReviewStartedDuringResponderTransferKeepsItsOwnSelection() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null"
        let surface = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        let controller = TerminalController(app, withSurfaceTree: .init(view: surface))
        let window = try #require(controller.window)
        defer { window.close() }
        let content = try #require(window.contentView)
        let responder = ReentrantResponder()
        content.addSubview(surface)
        content.addSubview(responder)
        window.makeKeyAndOrderFront(nil)
        try #require(window.makeFirstResponder(responder))
        let focus = controller.workspaceFocus
        var review: Task<Void, Never>?
        responder.onResign = {
            review = focus.select(surface.id, review: true) {} focus: { .finished }
        }

        controller.sidebar.selectSession(surface)
        let current = try #require(review)
        #expect(focus.openingReview)
        #expect(!current.isCancelled)
        await current.value
        #expect(!focus.isSelecting)
    }

    private final class ReentrantResponder: NSView {
        var onResign: (() -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func resignFirstResponder() -> Bool {
            let callback = onResign
            onResign = nil
            callback?()
            return super.resignFirstResponder()
        }
    }

    @Test func selectingAnotherSplitDoesNotPromoteThePreviousProject() async {
        let focus = WorkspaceFocus()
        let a1 = UUID(), b1 = UUID(), b2 = UUID()
        var history = [b1, b2]
        func record(_ id: UUID) {
            if focus.accepts(id) { history.append(id) }
        }

        let selection = focus.select(a1) {
            record(b1) // AppKit makes the tab key before changing its first responder.
        } focus: {
            record(a1)
            return .finished
        }
        await selection.value
        #expect(history == [b1, b2, a1])
        #expect(!focus.accepts(b1, firstResponder: a1))
        record(b1) // A subsequent native tab switch must still record its actual split.
        #expect(history.last == b1)
    }

    @Test func selectingTheCurrentSplitAcceptsTheKeyWindowNotification() async {
        let focus = WorkspaceFocus()
        let current = UUID()
        let selection = focus.select(current) {
            #expect(focus.isSelecting)
            #expect(focus.accepts(current))
        } focus: {
            .finished
        }
        await selection.value
        #expect(!focus.isSelecting)
        #expect(focus.accepts(UUID()))
    }

    @Test func readingGitDefersAcknowledgementDuringNativeTabSelection() async {
        let focus = WorkspaceFocus()
        let task = focus.select(UUID(), review: true) {
            #expect(focus.openingReview)
        } focus: {
            #expect(focus.openingReview)
            return .finished
        }
        await task.value
        #expect(!focus.openingReview)
    }

    @Test func aNewerSelectionCancelsTheOldFocusRequest() async {
        let focus = WorkspaceFocus()
        let first = UUID(), second = UUID()
        let stale = focus.select(first) {} focus: {
            Issue.record("Superseded selection moved the first responder")
            return .finished
        }
        let latest = focus.select(second) {} focus: {
            #expect(!focus.accepts(first))
            #expect(focus.accepts(second))
            return .finished
        }
        await stale.value
        await latest.value
        #expect(focus.accepts(first))
    }

    @Test func aDetachedOrClosedTargetCannotBlockLaterFocus() async {
        let focus = WorkspaceFocus()
        var attempts = 0
        let selection = focus.select(UUID()) {} focus: {
            attempts += 1
            return attempts == 1 ? .waitingForView : .finished
        }
        await selection.value
        #expect(attempts == 2)
        #expect(focus.accepts(UUID()))
    }

    @Test func cancellingASelectionRestoresNativeFocusTracking() async {
        let focus = WorkspaceFocus()
        let selection = focus.select(UUID()) {} focus: { .waitingForView }
        selection.cancel()
        await selection.value
        #expect(focus.accepts(UUID()))
    }

    @Test func aSplitThatNeverAttachesEventuallyStopsWaiting() async {
        let focus = WorkspaceFocus()
        let selection = focus.select(UUID()) {} focus: { .waitingForView }
        await selection.value
        #expect(focus.accepts(UUID()))
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func aHiddenSplitInvalidatesItsOwnerForBothMembershipAndOrdering() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null" // A placeholder keeps this test free of child processes.
        let detached = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        let owner = BaseTerminalController(app, surfaceTree: .init(view: detached))
        let window = RestorationWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        owner.window = window
        defer { owner.window = nil }
        #expect(detached.surface == nil)
        #expect(detached.window == nil)
        let initial = window.invalidations
        detached.workspaceSession.projectID = UUID()
        #expect(window.invalidations == initial + 1)
        detached.workspaceSession.order = 2
        #expect(window.invalidations == initial + 2)
        detached.workspaceSession.order = 2
        #expect(window.invalidations == initial + 2)
    }

    private final class RestorationWindow: NSWindow {
        var invalidations = 0
        override func invalidateRestorableState() { invalidations += 1 }
    }
}
