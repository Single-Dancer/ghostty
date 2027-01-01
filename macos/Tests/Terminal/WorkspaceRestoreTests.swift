import AppKit
import GhosttyKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized)
struct WorkspaceRestoreTests {
    @Test func explicitScriptIsNotAnOrdinaryShellAndEmptyInputStillIs() throws {
        let config = try TemporaryConfig("command = /bin/zsh")
        let app = Ghostty.App(configPath: config.temporaryFile.path)
        defer { withExtendedLifetime(app) {} }
        let handle = try #require(app.app)
        #expect(ghostty_app_can_restore_shell(handle))
        for input in ["exit\n", ""] {
            var options = Ghostty.SurfaceConfiguration()
            options.initialInput = input
            let pane = Ghostty.SurfaceView(handle, baseConfig: options)
            try #require(pane.surface != nil)
            #expect(pane.hasCustomCommand == !input.isEmpty)
            #expect(pane.isStandardShell == input.isEmpty)
            #expect(WorkspacePaneRecord(pane, workspace: true).kind == (input.isEmpty ? .shell : .layout))
        }
        let custom = try TemporaryConfig("command = /usr/bin/true")
        let other = Ghostty.App(configPath: custom.temporaryFile.path)
        defer { withExtendedLifetime(other) {} }
        let customHandle = try #require(other.app)
        #expect(!ghostty_app_can_restore_shell(customHandle))
    }

    @Test func closingFocusedSplitCannotSaveADetachedFocus() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        func pane() throws -> Ghostty.SurfaceView {
            let data = Data("""
            {"uuid":"\(UUID())","kind":"shell","binding":"\(UUID())","pwd":"/"}
            """.utf8)
            return try JSONDecoder().decode(WorkspacePaneRecord.self, from: data).makeView(handle, deferred: true)
        }
        let removed = try pane()
        let remaining = try pane()
        let tree = try SplitTree(view: remaining).inserting(view: removed, at: remaining, direction: .right)
        let controller = TerminalController(app, withSurfaceTree: tree, deferRestoredContent: true)
        let window = try #require(controller.window)
        defer { window.close() }
        controller.bindFocusedSurface(removed)
        #expect(WorkspaceManifest.State(from: controller).focusedSurface == removed.id.uuidString)

        // Closing changes the split tree before SwiftUI delivers the next focus event.
        controller.surfaceTree = .init(view: remaining)
        let saved = WorkspaceManifest.State(from: controller, forWorkspaceManifest: true)
        #expect(saved.focusedSurface == remaining.id.uuidString)
        #expect(saved.sidebarMode == .workspace)
        #expect(saved.surfaceTree.first?.binding != nil)
    }

    @Test func restoredShellDoesNotInheritStartupCommandsOrInput() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let physical = try #require(realpath(root.path, nil))
        defer { free(physical) }
        let location = try await WorkspaceRestoreDirectory.inspect(String(cString: physical))
        let config = try TemporaryConfig("""
        command = /bin/zsh
        initial-command = /usr/bin/touch \(location.path)/initial
        input = raw:/usr/bin/touch \(location.path)/input\\r
        """)
        let app = Ghostty.App(configPath: config.temporaryFile.path)
        defer { withExtendedLifetime(app) {} }
        let handle = try #require(app.app)
        let data = Data("""
        {"uuid":"\(UUID())","kind":"shell","pwd":"\(location.path)","binding":"\(UUID())"}
        """.utf8)
        let pane = try JSONDecoder().decode(WorkspacePaneRecord.self, from: data)
        let view = pane.makeView(handle, deferred: true)
        defer { withExtendedLifetime(view) {} }
        #expect(view.surface == nil)
        let directory = try await location.openVerified()
        var options = Ghostty.SurfaceConfiguration()
        options.workingDirectory = location.path
        let raw = options.withCValue(view: view) {
            ghostty_surface_restore_shell(handle, &$0, directory.fileDescriptor)
        }
        let shell = Ghostty.Surface(cSurface: try #require(raw))
        _ = try await WorkspaceRestoreDirectory.verifyProcess(shell, path: location.path)
        shell.sendText("pwd -P > receipt")
        shell.sendKeyEvent(.init(key: .enter))
        let receipt = root.appendingPathComponent("receipt")
        for _ in 0..<100 {
            if (try? String(contentsOf: receipt, encoding: .utf8)) == location.path + "\n" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try String(contentsOf: receipt, encoding: .utf8) == location.path + "\n")
        #expect(try files.contentsOfDirectory(atPath: root.path) == ["receipt"])
    }

    @Test(arguments: WorkspaceAgent.allCases)
    func restoredAgentKeepsOnlyItsReferenceAndCannotStartAsShell(_ tool: WorkspaceAgent) async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        let session = UUID()
        let project = UUID()
        let current = UUID()
        let data = Data("""
        {"uuid":"\(UUID())","kind":"agent","binding":"\(UUID())","pwd":"/",
         "workspaceSession":{"projectID":"\(current)"},
         "agent":{"tool":"\(tool.rawValue)","projectID":"\(project)","sessionID":"\(session)",
                  "prompt":"private-prompt","approval":"old-grant"}}
        """.utf8)
        let record = try JSONDecoder().decode(WorkspacePaneRecord.self, from: data)
        let view = record.makeView(handle, deferred: true)
        view.activateRestoredShell()
        #expect(view.surface == nil)
        #expect(view.pendingWorkspaceLaunch?.workspaceResumeID == nil)
        #expect(view.workspaceAgent == nil)
        let saved = WorkspacePaneRecord(view, workspace: true)
        #expect(saved.agent?.sessionID == session)
        #expect(saved.agent?.projectID == project)
        #expect(saved.agent?.tool == tool)
        let encoded = try #require(String(data: JSONEncoder().encode(saved), encoding: .utf8))
        #expect(!encoded.contains("private-prompt"))
        #expect(!encoded.contains("old-grant"))
        let controller = TerminalController(app, withSurfaceTree: .init(view: view), deferRestoredContent: true)
        defer { controller.window?.close() }
        for mode in [TerminalSidebarMode.workspace, .light] {
            controller.sidebar.applyLayout(mode: mode, visible: true, lightTabPosition: nil)
            let archive = TerminalRestorableState(from: controller)
            let payload = try #require(String(data: JSONEncoder().encode(archive), encoding: .utf8))
            #expect(!payload.contains(session.uuidString))
            #expect(!payload.contains("binding"))
            #expect(!payload.contains(#""agent":"#))
        }
        await #expect(throws: WorkspacePersistentError.changed) { try await saved.prepareClient() }
    }

    @Test func pendingResumeKeepsItsReferenceOnlyInTheManifest() throws {
        let handle = try #require((NSApp.delegate as? AppDelegate)?.ghostty.app)
        var options = Ghostty.SurfaceConfiguration()
        options.workspaceAgent = try #require(WorkspaceAgent.allCases.first)
        options.workspaceResumeID = UUID()
        options.workspaceSession.projectID = UUID()
        options.workingDirectory = "/dev/null/absent"
        let pane = Ghostty.SurfaceView(handle, baseConfig: options)
        #expect(pane.surface == nil)
        #expect(pane.pendingWorkspaceLaunch?.workspaceResumeID == options.workspaceResumeID)
        let saved = WorkspacePaneRecord(pane, workspace: true)
        #expect(saved.kind == .agent)
        #expect(saved.agent?.sessionID == options.workspaceResumeID)
        #expect(saved.agent?.projectID == options.workspaceSession.projectID)
        #expect(WorkspacePaneRecord(pane, workspace: false).agent == nil)
    }

    @Test func backgroundOpenInsertsAfterTheSelectedTabWithoutSelectingIt() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        func config() throws -> Ghostty.SurfaceConfiguration {
            var config = Ghostty.SurfaceConfiguration()
            let record = Data(#"{"uuid":"\#(UUID())","kind":"layout","pwd":"/"}"#.utf8)
            config.restoration = try JSONDecoder().decode(WorkspacePaneRecord.self, from: record)
            return config
        }
        let parent = TerminalController(app, withBaseConfig: try config())
        let window = try #require(parent.window)
        defer { window.close() }
        let second = try #require(TerminalController.newTab(app, from: window, withBaseConfig: try config(), activate: false))
        let secondWindow = try #require(second.window)
        defer { secondWindow.close() }
        let third = try #require(TerminalController.newTab(app, from: window, withBaseConfig: try config(), activate: false))
        let thirdWindow = try #require(third.window)
        defer { thirdWindow.close() }
        let order = app.config.windowNewTabPosition == "end" ?
            [window, secondWindow, thirdWindow] : [window, thirdWindow, secondWindow]
        #expect(window.tabGroup?.windows == order)
        #expect(window.tabGroup?.selectedWindow === window)
        #expect(parent.surfaceTree.first?.surface == nil)
    }

    @Test func legacyPersistentTitleWithoutTheUserFlagIsExplicit() throws {
        let data = Data("""
        {"uuid":"\(UUID())","title":"Build","workspacePersistent":{
         "id":"\(UUID())","user":501,"server":123,"started":100,"number":1,"created":110}}
        """.utf8)
        let legacy = try JSONDecoder().decode(WorkspacePaneRecord.self, from: data)
        let layout = WorkspacePaneRecord(layoutOf: legacy)
        #expect(layout.title == "Build")
        #expect(layout.isUserSetTitle == true)
        #expect(layout.persistentProof == nil)
    }

    @Test func futureVersionIsRejectedBeforeOpeningItsPayload() throws {
        let writer = NSKeyedArchiver(requiringSecureCoding: true)
        writer.encode(TerminalRestorableState.version + 1, forKey: "version")
        let state = try JSONDecoder().decode(
            TerminalRestorableState.self, from: Data(#"{"surfaceTree":{"version":1}}"#.utf8)
        )
        writer.encode(CodableBridge(state), forKey: "state")
        let reader = try NSKeyedUnarchiver(forReadingFrom: writer.encodedData)
        defer { reader.finishDecoding() }
        #expect(TerminalRestorableState(coder: reader) == nil)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func repeatedLegacyWorkspaceDecodeCannotLaunchOrFallBackToHome() throws {
        let id = UUID()
        let path = "/dev/null/absent"
        for (version, mode) in [(5, ""), (7, ""), (7, #""sidebarMode":"workspace","#)] {
            let data = Data("""
            {\(mode)"focusedSurface":"\(id)",
             "surfaceTree":{"version":1,"root":{"view":{"uuid":"\(id)","pwd":"\(path)"}}}}
            """.utf8)
            let legacy = try JSONDecoder().decode(TerminalRestorableState.self, from: data)
            let writer = NSKeyedArchiver(requiringSecureCoding: true)
            writer.encode(version, forKey: "version")
            writer.encode(CodableBridge(legacy), forKey: "state")
            let reader = try NSKeyedUnarchiver(forReadingFrom: writer.encodedData)
            defer { reader.finishDecoding() }
            let state = try #require(TerminalRestorableState(coder: reader))
            #expect(state.paneIDs == [id])
            let app = try #require(NSApp.delegate as? AppDelegate).ghostty
            let tree = try state.makeTree(in: app, deferWorkspace: true)
            let pane = try #require(tree.first)
            #expect(pane.id == id)
            #expect(pane.surface == nil)
            #expect(pane.pwd == path)
        }
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func nativeArchiveCannotSupplyLaunchAuthority() throws {
        let id = UUID()
        let data = Data("""
        {"sidebarMode":"workspace","focusedSurface":"\(id)",
         "surfaceTree":{"version":1,"root":{"view":{"uuid":"\(id)","pwd":"/",
         "binding":"\(UUID())","kind":"shell"}}}}
        """.utf8)
        let state = try JSONDecoder().decode(TerminalRestorableState.self, from: data)
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let tree = try state.makeTree(in: app, deferWorkspace: true)
        let pane = try #require(tree.first)
        #expect(pane.pendingWorkspaceLaunch?.restoration?.kind != .shell)
        #expect(pane.surface == nil)
    }

    @Test func symlinkOrReplacementDirectoryCannotInheritIdentity() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = root.appendingPathComponent("project")
        let original = root.appendingPathComponent("original")
        try manager.createDirectory(at: path, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let physical = try #require(realpath(path.path, nil))
        defer { free(physical) }
        let saved = try await WorkspaceRestoreDirectory.inspect(String(cString: physical))
        _ = try await saved.openVerified()
        try manager.moveItem(at: path, to: original)
        await #expect(throws: WorkspaceRestoreDirectory.Failure.missing) { try await saved.openVerified() }
        try manager.createSymbolicLink(at: path, withDestinationURL: original)
        await #expect(throws: WorkspaceRestoreDirectory.Failure.symlinkReplaced) { try await saved.openVerified() }
        try manager.removeItem(at: path)
        try manager.createDirectory(at: path, withIntermediateDirectories: false)
        await #expect(throws: WorkspaceRestoreDirectory.Failure.directoryReplaced) { try await saved.openVerified() }
    }

    @Test func verifiedDirectoryAloneCannotClearUnconfirmedShell() async throws {
        let directory = try await WorkspaceRestoreDirectory.inspect("/private/tmp")
        let evidence = try #require(String(data: JSONEncoder().encode(directory), encoding: .utf8))
        let data = Data("""
        {"uuid":"\(UUID())","binding":"\(UUID())","kind":"shell","pwd":"/private/tmp","directory":\(evidence)}
        """.utf8)
        let pane = try JSONDecoder().decode(WorkspacePaneRecord.self, from: data)
        await #expect(throws: WorkspaceRestoreError.uncertain) {
            try await pane.verifyUnconfirmedShell(mounted: true, path: pane.pwd)
        }
        await #expect(throws: WorkspaceRestoreDirectory.Failure.missing) {
            try await pane.verifyUnconfirmedShell(mounted: false, path: "/")
        }
        await #expect(throws: WorkspaceRestoreError.uncertain) {
            try await pane.verifyUnconfirmedShell(mounted: false, path: pane.pwd)
        }
    }

    @Test func temporaryFailuresPreserveTheBinding() async throws {
        typealias Failure = WorkspaceRestoreDirectory.Failure
        let saved = try await WorkspaceRestoreDirectory.inspect("/private/tmp")
        let name = UUID().uuidString
        let offline = WorkspaceRestoreDirectory(path: "/Volumes/\(name)/project", identity: saved.identity, repository: nil)
        await #expect(throws: Failure.volumeOffline(volumeName: name)) { try await offline.openVerified() }
        #expect(offline.volumeFailure(current: "different") == .volumeReplaced(volumeName: name))
        for code in [EACCES, EPERM] {
            #expect(saved.pathFailure(code) == .permissionDenied)
        }
        for failure in [Failure.volumeOffline(volumeName: name), .volumeReplaced(volumeName: name), .permissionDenied, .missing] {
            #expect(!failure.isPermanent)
        }
        for failure in [Failure.directoryReplaced, .symlinkReplaced, .worktreeReplaced] {
            #expect(failure.isPermanent)
        }
    }

    @Test func volumeNotificationsCoverTheRootAndChildrenButNotSimilarNames() async throws {
        let saved = try await WorkspaceRestoreDirectory.inspect("/private/tmp")
        let mount = URL(fileURLWithPath: "/Volumes/Workspace", isDirectory: true)
        func matches(_ path: String) -> Bool {
            WorkspaceRestoreDirectory(path: path, identity: saved.identity, repository: nil).isOnVolume(at: mount)
        }
        #expect(matches("/Volumes/Workspace"))
        #expect(matches("/Volumes/Workspace/project"))
        #expect(!matches("/Volumes/Workspace Copy/project"))
        #expect(!matches("/Volumes/Other"))
    }

    @Test func reportedTemporaryDirectoryUsesThePhysicalLaunchPath() async throws {
        let root = URL(fileURLWithPath: "/tmp/" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = try await WorkspaceRestoreDirectory.inspect("/tmp/" + root.lastPathComponent)
        #expect(saved.path == "/private/tmp/" + root.lastPathComponent)
        _ = try await saved.openVerified()
    }

    @Test func changedBranchRequiresTheExactOldAndNewHeads() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let git = WorkspaceWorktreeTests()
        try git.git("init", "-b", "original-work", in: root)
        try git.git("commit", "--allow-empty", "-m", "base", in: root)
        let physical = try #require(realpath(root.path, nil))
        defer { free(physical) }
        let saved = try await WorkspaceRestoreDirectory.inspect(String(cString: physical))
        try git.git("commit", "--allow-empty", "-m", "advance", in: root)
        _ = try await saved.openVerified()
        try git.git("switch", "-q", "-c", "other-work", in: root)
        do {
            _ = try await saved.openVerified()
            Issue.record("Changed branch launched without a confirmation")
        } catch {
            #expect(error.localizedDescription.contains("original-work"))
            #expect(error.localizedDescription.contains("other-work"))
            let confirmation = try #require(error as? WorkspaceRestoreDirectory.BranchChange)
            _ = try await saved.openVerified(accepting: confirmation)
            try git.git("switch", "-q", "-c", "third-work", in: root)
            await #expect(throws: WorkspaceRestoreDirectory.BranchChange.self) {
                try await saved.openVerified(accepting: confirmation)
            }
        }
        try files.moveItem(at: root.appendingPathComponent(".git"), to: root.appendingPathComponent("old.git"))
        try git.git("init", "-b", "original-work", in: root)
        await #expect(throws: WorkspaceRestoreDirectory.Failure.worktreeReplaced) { try await saved.openVerified() }
    }

    @Test func duplicateSplitIdentitiesAreRejected() throws {
        let leaf = #"{"view":{"uuid":"\#(UUID())","pwd":null,"workspaceSession":{"projectID":"\#(UUID())"}}}"#
        let data = Data("""
        {"sidebarMode":"workspace","surfaceTree":{"version":1,"root":{"split":{
         "direction":{"horizontal":{}},"ratio":0.5,"left":\(leaf),"right":\(leaf)}}}}
        """.utf8)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(TerminalRestorableState.self, from: data)
        }
    }
}
