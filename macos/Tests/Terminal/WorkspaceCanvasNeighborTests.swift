import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceCanvasNeighborTests {
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func placementFailureRevealsOnlyTheOriginalShell() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        config.initialInput = ""
        config.workspaceSession.projectID = UUID()
        let origin = TerminalController(app, withBaseConfig: config)
        let target = TerminalController(app, withBaseConfig: config)
        defer { target.window?.close(); origin.window?.close() }
        let source = try #require(origin.surfaceTree.first)
        let created = try #require(target.surfaceTree.first)
        for owner in [origin, target] {
            let window = try #require(owner.window)
            window.tabbingIdentifier = UUID().uuidString
            owner.sidebar.setMode(.workspace)
        }
        origin.sidebar.openCanvas()
        let board = try #require(origin.sidebar.canvas)
        // Force the standalone window fallback without changing any user defaults.
        #expect(!board.placeNeighbor(target, beside: source.id))
        for _ in 0..<2 {
            #expect(WorkspaceCanvas.revealNeighbor(target))
            #expect(target.surfaceTree.first === created)
            #expect(origin.surfaceTree.first === source)
            #expect(target.sidebar.windowTabs.count == 1)
        }
    }

    @Test func occupiedRightHandSlotDoesNotDisplaceOtherPanes() throws {
        let first = UUID(), item = UUID(), extra = UUID()
        var layout = WorkspaceCanvasLayout()
        layout.reconcile([first])
        layout.insert(item, beside: first)
        #expect(layout.frames[item]?.minX == 488)
        let before = layout.frames
        layout.insert(extra, beside: first)
        let frame = try #require(layout.frames[extra])
        #expect(frame.minY == 302)
        #expect(layout.frames.filter { $0.key != extra } == before)
        #expect(!before.values.contains(where: frame.intersects))
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func onlyExplicitlyVerifiedDirectoriesAndCurrentMembershipMayLaunch() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(suite, isDirectory: true)
        let child = root.appendingPathComponent("child", isDirectory: true)
        try files.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let project = try catalog.add(root)
        let groupID = try catalog.saveGroup(in: project.id, name: "QA")
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession = .init(projectID: project.id, groupID: groupID)
        config.workingDirectory = root.path
        config.initialInput = ""
        config.command = "/bin/sleep 30"
        let source = Ghostty.SurfaceView(handle, baseConfig: config)
        source.pwd = child.path
        let request = try WorkspaceCanvasNeighbor(source, in: catalog)
        // A reported path without a verified local foreground process is untrusted.
        #expect(throws: Error.self) { try request.currentDirectory(source, in: catalog) }
        #expect(throws: Error.self) { try request.destination(root.deletingLastPathComponent(), in: catalog) }
        let directory = try request.destination(child, in: catalog)
        let result = try request.configuration(for: source, destination: directory, explicit: true, in: catalog)
        #expect(result.workingDirectory == child.path)
        #expect(result.workspaceSession.groupID == groupID)
        #expect(result.workspaceSession.projectID == project.id)
        #expect(result.workspaceAgent == nil && result.workspaceResumeID == nil)
        #expect(result.workspacePersistent == nil && !result.connectPersistent)
        #expect(result.initialInput == "" && result.command == nil)
        #expect(result.environmentVariables.isEmpty && result.workspaceAssignment == nil)
        try files.removeItem(at: child)
        #expect(throws: Error.self) { try request.configuration(for: source, destination: directory, explicit: true, in: catalog) }
        try files.createDirectory(at: child, withIntermediateDirectories: false)
        #expect(throws: Error.self) { try request.configuration(for: source, destination: directory, explicit: true, in: catalog) }
        catalog.dissolveGroup(in: project.id, groupID: groupID)
        #expect(throws: WorkspaceGroupError.changed) { try WorkspaceCanvasNeighbor(source, in: catalog) }
        source.workspaceSession = .init()
        let free = try WorkspaceCanvasNeighbor(source, in: catalog)
        let target = try free.destination(child, in: catalog)
        let session = try free.configuration(for: source, destination: target, explicit: true, in: catalog)
        #expect(session.workspaceSession == WorkspaceSession())
    }
}
