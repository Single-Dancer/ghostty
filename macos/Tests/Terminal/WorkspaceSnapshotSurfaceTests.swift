import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceSnapshotSurfaceTests {
    // Keep PTYs unstarted while inspecting the real controller and split graph.
    private func paused(_ ghostty: Ghostty.App, conversation: UUID? = nil) throws -> Ghostty.SurfaceView {
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null"
        config.command = "private-launch-text"
        config.initialInput = "private-input-text"
        config.environmentVariables["EXAMPLE"] = "private-environment-text"
        if let conversation {
            config.workspaceProjectDirectory = URL(fileURLWithPath: "/dev/null")
            config.workspaceAgent = .claude
            config.workspaceResumeID = conversation
        }
        let surface = Ghostty.SurfaceView(try #require(ghostty.app), baseConfig: config)
        try #require(surface.surface == nil)
        surface.pwd = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        return surface
    }

    @Test func captureOnlyStoresMetadataAndMaterializesNewNativeIdentities() async throws {
        let ghostty = try #require(NSApp.delegate as? AppDelegate).ghostty
        let first = try paused(ghostty)
        let second = try paused(ghostty)
        second.titleOverride = "Editor"
        let zoomed = WorkspaceSnapshot.Tree.Node.leaf(view: second)
        let root = WorkspaceSnapshot.Tree.Node.split(.init(direction: .horizontal, ratio: 0.41,
                                                         left: .leaf(view: first), right: zoomed))
        let controller = TerminalController(ghostty, withSurfaceTree: .init(root: root, zoomed: zoomed))
        let window = try #require(controller.window)
        defer { window.close() }
        window.tabbingIdentifier = UUID().uuidString
        controller.bindFocusedSurface(second)
        controller.titleOverride = "Review"
        controller.sidebar.setMode(.workspace)
        var layout = WorkspaceCanvasLayout()
        layout.reconcile([first.id, second.id])
        layout.center = .init(x: -408, y: 221)
        layout.scale = 0.75
        controller.sidebar.savedCanvas = layout
        let native = TerminalRestorableState(from: controller)
        let newSidebar = TerminalSidebarModel()
        native.restoreSidebar(newSidebar)
        #expect(newSidebar.savedCanvas == layout)
        #expect(newSidebar.canvas == nil)
        let snapshot = try await WorkspaceSnapshot.capture(name: "  Example  ", from: controller.sidebar)
        #expect(snapshot.name == "Example")
        #expect(snapshot.panes.map(\.id) == [first.id, second.id])
        #expect(snapshot.panes.last?.title == "Editor")
        let saved = try #require(snapshot.tabs.first)
        #expect(saved.focused == second.id)
        #expect(saved.zoomed?.path == [.right])
        #expect(saved.title == "Review")
        let encoded = try JSONEncoder().encode(snapshot)
        let archive = try #require(String(data: encoded, encoding: .utf8))
        for marker in ["private-launch-text", "private-input-text", "private-environment-text"] {
            #expect(!archive.contains(marker))
        }
        let decoded = try JSONDecoder().decode(WorkspaceSnapshot.self, from: encoded)
        #expect(decoded.canvas == layout)
        let restored = try saved.root.materialize { _ in try paused(ghostty) }
        guard case .split(let split) = restored,
              case .leaf(let left) = split.left, case .leaf(let right) = split.right else {
            Issue.record("Lost native split topology")
            return
        }
        #expect(split.ratio == 0.41)
        #expect(split.direction == .horizontal)
        #expect(left.id != first.id)
        #expect(right.id != second.id)
        let remapped = decoded.canvas?.restored(panes: [first.id: left.id, second.id: right.id], groups: [])
        #expect(remapped?.frames[left.id] == layout.frames[first.id])
        #expect(remapped?.frames[right.id] == layout.frames[second.id])
    }

    @Test func aPendingResumeIncludingAnUndoRetainedSurfaceBlocksAnExplicitResume() throws {
        let ghostty = try #require(NSApp.delegate as? AppDelegate).ghostty
        let id = UUID()
        let active = try paused(ghostty, conversation: id)
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let project = WorkspaceProject(id: UUID(), directory: directory, name: "Project")
        let pane = WorkspaceSnapshot.Pane(
            id: UUID(), title: nil, directory: directory, session: .init(projectID: project.id),
            checkout: nil, agent: .init(tool: .claude, projectID: project.id, groupID: nil, sessionID: id)
        )
        #expect(throws: WorkspaceLaunchError.conversationInUse) {
            try pane.configuration(resuming: true, in: [project])
        }
        #expect(try pane.configuration(resuming: false, in: [project]).command == nil)
        #expect(active.surface == nil)
    }
}
