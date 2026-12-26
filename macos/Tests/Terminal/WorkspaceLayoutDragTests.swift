import AppKit
import CoreTransferable
import Testing
import UniformTypeIdentifiers
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceLayoutDragTests {
    private func makeTab() throws -> TerminalController {
        let ghostty = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null" // Avoid starting a shell in the test host.
        let surface = Ghostty.SurfaceView(try #require(ghostty.app), baseConfig: config)
        try #require(surface.surface == nil)
        let tab = TerminalController(ghostty, withSurfaceTree: .init(view: surface))
        let window = try #require(tab.window)
        window.tabbingIdentifier = UUID().uuidString
        tab.sidebar.setMode(.workspace)
        return tab
    }

    @Test func sidebarTransferIsConfinedToItsOriginalTabGroup() async throws {
        let home = try makeTab()
        defer { home.window?.close() }
        let other = try makeTab()
        defer { other.window?.close() }
        let background = try makeTab()
        defer { background.window?.close() }
        let parent = try #require(home.window)
        let child = try #require(background.window)
        child.tabbingIdentifier = parent.tabbingIdentifier
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        parent.tabGroup?.selectedWindow = parent
        let source = try #require(background.surfaceTree.first)
        let target = try #require(home.surfaceTree.first)
        let outside = try #require(other.surfaceTree.first)

        let provider = WorkspaceSessionDrag(surface: source, in: home.sidebar).itemProvider
        #expect(provider.hasItemConformingToTypeIdentifier(UTType.ghosttyWorkspaceSession.identifier))
        #expect(!provider.hasItemConformingToTypeIdentifier(UTType.ghosttySurfaceId.identifier))
        #expect(WorkspaceSessionDrag.canDrop(on: target))
        #expect(!WorkspaceSessionDrag.canDrop(on: outside))
        let loaded: WorkspaceSessionDrag = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: WorkspaceSessionDrag.self) { continuation.resume(with: $0) }
        }
        #expect(loaded.source(for: target) === source)
        #expect(loaded.source(for: source) == nil)
        #expect(loaded.source(for: outside) == nil)
        parent.tabGroup?.selectedWindow = child
        #expect(loaded.source(for: target) == nil)
        parent.tabGroup?.selectedWindow = parent

        // If both panes now share a different window, matching their current
        // owners alone would incorrectly authorize the original drag.
        background.surfaceTree = .init()
        other.surfaceTree = try other.surfaceTree.inserting(view: source, at: outside, direction: .right)
        #expect(loaded.source(for: outside) == nil)
        #expect(loaded.source(for: target) == nil)
    }

    @Test func localSplitDragRejectsStaleDestinationsAndLeavesNativeTypeIndependent() throws {
        let home = try makeTab()
        defer { home.window?.close() }
        let other = try makeTab()
        defer { other.window?.close() }
        let target = try #require(home.surfaceTree.first)
        let source = try #require(other.surfaceTree.first)
        let native = NSItemProvider()
        native.register(source)
        #expect(native.hasItemConformingToTypeIdentifier(UTType.ghosttySurfaceId.identifier))
        #expect(!native.hasItemConformingToTypeIdentifier(UTType.ghosttyWorkspaceSession.identifier))
        let staleRow = WorkspaceSessionDrag(surface: source, in: home.sidebar)
        other.surfaceTree = .init()
        home.surfaceTree = try home.surfaceTree.inserting(view: source, at: target, direction: .right)
        #expect(staleRow.source(for: target) == nil)
        let superseded = WorkspaceSessionDrag(surface: source, in: home.sidebar)
        let drag = WorkspaceSessionDrag(surface: source, in: home.sidebar)
        #expect(superseded.source(for: target) == nil)
        #expect(drag.source(for: target) === source)
        home.surfaceTree = .init(view: source)
        #expect(drag.source(for: target) == nil)
    }
}
