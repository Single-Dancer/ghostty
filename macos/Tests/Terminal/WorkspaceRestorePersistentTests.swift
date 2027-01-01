import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized)
struct WorkspaceRestorePersistentTests {
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func changingSelectionCancelsAPendingRebind() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func layout() throws -> WorkspacePaneRecord {
            let data = Data("""
            {"uuid":"\(UUID())","kind":"layout","binding":"\(UUID())","pwd":"/"}
            """.utf8)
            return try JSONDecoder().decode(WorkspacePaneRecord.self, from: data)
        }
        let pane = try layout()
        let (restore, window, view) = try openRestoreTestPane(pane, directory: root.appendingPathComponent("store"))
        defer { window.close() }
        let owner = try #require(window.windowController as? TerminalController)
        let handle = try #require(owner.ghostty.app)
        let other = try layout().makeView(handle, deferred: true)
        owner.surfaceTree = try owner.surfaceTree.inserting(view: other, at: view, direction: .right)
        view.replaceRestoredShell(at: root, using: restore)
        try #require(view.isCheckingWorkspace)
        owner.bindFocusedSurface(other)
        window.makeFirstResponder(other)
        for _ in 0..<100 where view.isCheckingWorkspace {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!view.isCheckingWorkspace)
        #expect(view.restoreBinding == pane.binding)
        #expect(view.pendingWorkspaceLaunch?.restoration?.kind == .layout)
        #expect(view.surface == nil)
        #expect(owner.focusedSurface === other)
    }

    @Test func finalCaptureIncludesLateDirectoryChangesAndSamePathBranchSwitches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = WorkspaceWorktreeTests()
        try git.git("init", "-b", "first", in: root)
        try git.git("commit", "--allow-empty", "-m", "base", in: root)
        let path = WorkspaceRestoreDirectory.physicalPath(root.path)
        let original = try await WorkspaceRestoreDirectory.observe(path)
        try git.git("switch", "-q", "-c", "second", in: root)
        let child = root.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let nextPath = WorkspaceRestoreDirectory.physicalPath(child.path)
        let results = WorkspaceRestoreDirectory.finalObservations([path: original.watch, nextPath: nil])
        let updated = try #require(results[path])
        #expect(updated.repository?.head == "second")
        #expect(updated.canReplace(original.directory))
        #expect(results[nextPath]?.repository?.head == "second")
        let childObservation = try #require(results[nextPath])
        #expect(!updated.canReplace(childObservation))
    }

    @Test func rebootInvalidatesProofWithoutRequiringTmux() throws {
        let process = #"{"pid":42,"seconds":1,"microseconds":0}"#
        let data = Data("""
        {"boot":"\(UUID())","server":\(process),"process":\(process),"pane":1,"path":"/dev/ttys001"}
        """.utf8)
        let proof = try JSONDecoder().decode(WorkspacePersistentProof.self, from: data)
        #expect(throws: WorkspacePersistentProof.RestoreFailure.rebooted) { try proof.verifyBoot() }
    }

    private func verifyAttachment(
        session: WorkspacePersistentSession, tool: WorkspacePersistentTool,
        proof: WorkspacePersistentProof, root: URL
    ) async throws {
        let physical = try #require(realpath(root.path, nil))
        defer { free(physical) }
        let directory = try await WorkspaceRestoreDirectory.inspect(String(cString: physical))
        let binding = UUID()
        let encoder = JSONEncoder()
        let json: [String: Any] = [
            "uuid": UUID().uuidString, "kind": "persistent", "binding": binding.uuidString,
            "pwd": directory.path, "directory": try JSONSerialization.jsonObject(with: encoder.encode(directory)),
            "workspacePersistent": try JSONSerialization.jsonObject(with: encoder.encode(session)),
            "persistentProof": try JSONSerialization.jsonObject(with: encoder.encode(proof))
        ]
        let pane = try JSONDecoder().decode(WorkspacePaneRecord.self, from: JSONSerialization.data(withJSONObject: json))
        let (restore, window, view) = try openRestoreTestPane(pane, directory: root.appendingPathComponent("store"))
        defer { window.close() }
        #expect(view.surface == nil)
        #expect(try await session.state(using: tool) != .occupied)
        view.observeRestoreDirectory()
        view.reconnectPersistent(using: restore)
        #expect(view.isCheckingWorkspace)
        for _ in 0..<150 where view.isCheckingWorkspace {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view.workspaceCheckFailure == nil)
        #expect(view.surface != nil)
        #expect(view.persistentTTY?.proof == proof)
        #expect(!view.restoreUnconfirmed)
        for _ in 0..<100 where view.restoreGitWatch == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(view.restoreGitWatch != nil)
        view.stopObservingRestoreDirectory()
        #expect(view.restoreGitWatch == nil)
        #expect(view.restoreDirectoryTask == nil)
        let outstanding = try restore.writer.sync { try $0.outstandingBindings() }
        #expect(!outstanding.contains(binding))
        await #expect(throws: WorkspacePersistentError.occupied) {
            _ = try await session.restoreArguments(using: tool, proof: proof)
        }
        await #expect(throws: WorkspacePersistentError.occupied) {
            _ = try await session.verifyDetached(using: tool, proof: proof)
        }
    }

    @Test(.enabled("Requires a local tmux binary") { (try? WorkspacePersistentTool()) != nil })
    func replacingTheActivePaneCannotRedirectAReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = try WorkspacePersistentTool(environment: [
            "HOME": root.path, "ZDOTDIR": root.path, "SHELL": "/bin/sh",
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "TMPDIR": root.path
        ])
        let session = try await WorkspacePersistentSession.create(in: root, using: tool)
        do {
            let first = try await session.connection(using: tool)
            let proof = try #require(first.tty?.proof)
            var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(proof)) as? [String: Any])
            saved["boot"] = UUID().uuidString
            let stale = try JSONDecoder().decode(WorkspacePersistentProof.self, from: JSONSerialization.data(withJSONObject: saved))
            await #expect(throws: WorkspacePersistentProof.RestoreFailure.rebooted) {
                _ = try await session.restoreArguments(using: tool, proof: stale)
            }
            _ = try await session.verifyDetached(using: tool, proof: proof)
            #expect(try await session.state(using: tool) != .occupied)
            let arguments = try await session.restoreArguments(using: tool, proof: proof)
            #expect(arguments.contains { $0.contains(":0:0:%\(proof.pane):\(proof.process.pid):\(proof.path)") })
            try await verifyAttachment(session: session, tool: tool, proof: proof, root: root)
            for _ in 0..<20 {
                if try await session.state(using: tool) != .occupied { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let socket = "/private/tmp/ghostty-\(geteuid())-\(session.id.uuidString)/s"
            let lookup = ["-N", "-S", socket]
            let original = try await tool.run(lookup + ["display-message", "-p", "-t", "%\(proof.pane)", "#{window_id}"])
            _ = try await tool.run(lookup + ["new-window", "-t", "$\(session.number)"])
            await #expect(throws: WorkspacePersistentError.unavailable) {
                _ = try await session.restoreArguments(using: tool, proof: proof)
            }
            _ = try await tool.run(lookup + ["select-window", "-t", original])
            _ = try await session.verifyDetached(using: tool, proof: proof)
        } catch {
            try await session.end(using: tool)
            throw error
        }
        try await session.end(using: tool)
    }
}
