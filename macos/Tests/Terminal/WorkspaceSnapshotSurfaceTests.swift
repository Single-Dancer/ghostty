import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceSnapshotSurfaceTests {
    @Test func manualCopiesKeepUnverifiedSessionsDeferred() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        let path = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let conversation = UUID()
        for fields in [
            #""kind":"agent","agent":{"tool":"Claude Code","sessionID":"\#(conversation)"}"#,
            #""kind":"persistent","workspacePersistent":{"id":"\#(UUID())","user":\#(geteuid()),"server":42,"started":7,"number":1,"created":8}"#
        ] {
            let data = Data("""
            {"uuid":"\(UUID())","binding":"\(UUID())","pwd":"\(path)",\(fields)}
            """.utf8)
            let record = try JSONDecoder().decode(WorkspacePaneRecord.self, from: data)
            let view = record.makeView(handle, deferred: true)
            let owner = TerminalController(app, withSurfaceTree: .init(view: view))
            let window = try #require(owner.window)
            defer { window.close() }
            window.tabbingIdentifier = UUID().uuidString
            owner.sidebar.setMode(.workspace)
            let snapshot = try await WorkspaceSnapshot.capture(name: "Copy", from: owner.sidebar)
            let copy = try JSONDecoder().decode(WorkspaceSnapshot.self, from: JSONEncoder().encode(snapshot))
            let pane = try #require(copy.panes.first)
            #expect(pane.agent?.sessionID == nil)
            #expect(throws: (any Error).self) { try pane.configuration(resuming: true, in: []) }
            let config = try pane.configuration(resuming: false, in: [])
            #expect(!config.connectPersistent)
            #expect(config.command == nil)
            let reference = try #require(config.restoration)
            #expect(reference.id != record.id)
            #expect(reference.binding != record.binding)
            #expect(reference.agent?.sessionID == record.agent?.sessionID)
            #expect(reference.workspacePersistent == record.workspacePersistent)
            #expect(reference.makeView(handle, deferred: true).surface == nil)
        }
    }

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

    @Test func persistentTitlesSurviveRepeatedNativeRestoration() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspacePersistent = .init(id: UUID(), user: geteuid(), server: 42, started: 7, number: 1, created: 8)
        config.workspaceTitle = "Build"
        let initial = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let saved = try encoder.encode(initial)
        let first = try decoder.decode(Ghostty.SurfaceView.self, from: saved)
        #expect(first.titleOverride == "Build")
        let second = try decoder.decode(Ghostty.SurfaceView.self, from: encoder.encode(first))
        #expect(second.titleOverride == "Build")
        #expect(second.surface == nil)
        second.titleOverride = nil
        let cleared = try decoder.decode(Ghostty.SurfaceView.self, from: encoder.encode(second))
        #expect(cleared.titleOverride == nil)
        #expect(cleared.title.isEmpty)
    }

    @Test func aSecondSnapshotCannotLaunchWhileTheSamePersistentSessionIsConnecting() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let session = WorkspacePersistentSession(id: UUID(), user: geteuid(), server: 42, started: 7, number: 1, created: 8)
        let pane = WorkspaceSnapshot.Pane(id: UUID(), title: nil, directory: directory, session: .init(),
                                         checkout: nil, agent: nil, persistent: session)
        let snapshot = WorkspaceSnapshot(
            id: UUID(), name: "Restore", created: Date(), selectedTab: 0,
            tabs: [.init(title: nil, color: .none, root: .pane(pane), focused: pane.id, zoomed: nil)],
            projects: [], repositories: [:]
        )
        var config = try pane.configuration(resuming: false, in: [])
        config.connectPersistent = false
        let surface = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        let owner = TerminalController(app, withSurfaceTree: .init(view: surface))
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.light)
        surface.reconnectPersistent()
        #expect(!surface.isCheckingWorkspace)
        #expect(surface.workspaceCheckFailure == nil)
        #expect(surface.surface == nil)
        owner.sidebar.setMode(.workspace)
        // An unconnected recovery view must not reserve the session. Once
        // connecting, even a peer that passed preflight must not start a PTY.
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let initial = try snapshot.configurations(resuming: [], in: catalog)
        #expect(initial[pane.id]?.workspacePersistent == session)
        surface.reconnectPersistent()
        try #require(surface.isCheckingWorkspace)
        #expect(throws: WorkspacePersistentError.occupied) {
            try snapshot.configurations(resuming: [], in: catalog)
        }
        let peer = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        let peerOwner = TerminalController(app, withSurfaceTree: .init(view: peer))
        let peerWindow = try #require(peerOwner.window)
        defer { peerWindow.close() }
        peerOwner.sidebar.setMode(.workspace)
        peer.reconnectPersistent()
        #expect(!peer.isCheckingWorkspace)
        #expect(peer.workspaceCheckFailure == WorkspacePersistentError.occupied.localizedDescription)
        #expect(peer.surface == nil)
        #expect(surface.surface == nil)
    }
}
