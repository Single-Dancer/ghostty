import AppKit
import IOSurface
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct TerminalOcclusionTests {
    private func withOccludedTabs(_ check: (TerminalController, TerminalController) async throws -> Void) async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.command = "exec /bin/sleep 15"
        let first = TerminalController(app, withBaseConfig: config)
        let second = TerminalController(app, withBaseConfig: config)
        defer {
            first.window?.close()
            second.window?.close()
        }
        let parent = try #require(first.window)
        let child = try #require(second.window)
        parent.tabbingIdentifier = UUID().uuidString
        child.tabbingIdentifier = parent.tabbingIdentifier
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        parent.tabGroup?.selectedWindow = parent
        for controller in [first, second] {
            let window = try #require(controller.window)
            window.contentView?.layoutSubtreeIfNeeded()
            try #require(!window.occlusionState.contains(.visible))
            let view = try #require(controller.surfaceTree.first)
            try #require(view.window === window)
        }
        try await check(first, second)
    }

    private func frame() throws -> IOSurface {
        try #require(IOSurface(properties: [.width: 16, .height: 16, .bytesPerElement: 4]))
    }

    @Test func framePresentedAfterOcclusionIsRetired() async throws {
        try await withOccludedTabs { _, inactive in
            let view = try #require(inactive.surfaceTree.first)
            let layer = try #require(view.layer)
            layer.contents = nil
            view.isWindowVisible = true
            inactive.syncSurfaceTreeOcclusionState()
            try #require(!view.isWindowVisible)

            // Metal's completion block can post a frame after the hide notification.
            layer.contents = try frame()
            try await Task.sleep(for: .milliseconds(1250))
            #expect(layer.contents == nil)
        }
    }

    @Test func hidingAgainRestartsFrameRetention() async throws {
        try await withOccludedTabs { first, second in
            let group = try #require(first.window?.tabGroup)
            let view = try #require(second.surfaceTree.first)
            let layer = try #require(view.layer)
            layer.contents = try frame()
            view.isWindowVisible = true
            second.syncSurfaceTreeOcclusionState()
            try await Task.sleep(for: .milliseconds(700))

            // Simulate a quick return and redraw without ordering either window on screen.
            group.selectedWindow = second.window
            view.isWindowVisible = true
            let replacement = try frame()
            layer.contents = replacement
            group.selectedWindow = first.window
            second.syncSurfaceTreeOcclusionState()
            try #require(!view.isWindowVisible)
            try await Task.sleep(for: .milliseconds(500))
            #expect(layer.contents as? IOSurface === replacement)
            try await Task.sleep(for: .milliseconds(750))
            #expect(layer.contents == nil)
        }
    }

    @Test func onlyInactiveTabsReleaseTheirLastFrame() async throws {
        try await withOccludedTabs { first, second in
            let group = try #require(first.window?.tabGroup)
            group.selectedWindow = second.window
            for controller in [first, second] {
                let view = try #require(controller.surfaceTree.first)
                let layer = try #require(view.layer)
                layer.contents = try frame()
                view.isWindowVisible = true
                controller.syncSurfaceTreeOcclusionState()
            }
            // Switch back before the delayed eviction runs. Both windows remain occluded.
            group.selectedWindow = first.window
            let active = try #require(first.surfaceTree.first?.layer)
            let inactive = try #require(second.surfaceTree.first?.layer)
            let retainedFrame = try #require(active.contents as? IOSurface)
            let retiredFrame = try #require(inactive.contents as? IOSurface)
            try await Task.sleep(for: .milliseconds(1250))
            #expect(active.contents as? IOSurface === retainedFrame)
            #expect(inactive.contents == nil)
            // Simulate a compositor retaining a reference after the layer lets go.
            var state = IOSurfacePurgeabilityState.purgeableKeepCurrent
            try #require(retiredFrame.setPurgeable(.purgeableKeepCurrent, oldState: &state) == KERN_SUCCESS)
            #expect(state == .purgeableVolatile || state == .purgeableEmpty)
            try #require(retainedFrame.setPurgeable(.purgeableKeepCurrent, oldState: &state) == KERN_SUCCESS)
            #expect(state.isEmpty)
            #expect(second.surfaceTree.first?.surface != nil)
        }
    }

    @Test func initiallyHiddenWindowReportsOcclusionToItsPTY() async throws {
        let files = try WorkspaceFilesFixture()
        defer { files.cleanUp() }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = files.root.directory.path
        // Query the terminal's actual visibility after initial attachment. A
        // Swift-side flag alone cannot tell whether the renderer was notified.
        try files.write("visibility.sh", """
        set -e
        stty raw -echo
        while [ ! -f query ]; do sleep 0.05; done
        printf '\\033[?998n'
        dd bs=1 count=9 of=response.tmp 2>/dev/null && mv response.tmp response
        exec /bin/sleep 10
        """)
        config.command = "/bin/sh ./visibility.sh"
        let controller = TerminalController(app, withBaseConfig: config)
        let window = try #require(controller.window)
        defer { window.close() }
        try #require(!window.occlusionState.contains(.visible))
        let response = files.root.directory.appendingPathComponent("response")
        try files.write("query", "")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: response.path) {
            try await Task.sleep(for: .milliseconds(30))
        }
        let report = try String(contentsOf: response, encoding: .utf8)
        #expect(report == "\u{1B}[?999;2n")

        // A bounds change can make Core Animation request a synchronous
        // display even though no window can present the resulting frame.
        window.contentView?.layoutSubtreeIfNeeded()
        let layer = try #require(controller.surfaceTree.first?.layer)
        try #require(!layer.bounds.isEmpty)
        let previous = layer.contents as AnyObject?
        layer.setNeedsDisplay()
        layer.displayIfNeeded()
        #expect(layer.contents as AnyObject? === previous)
    }
}
