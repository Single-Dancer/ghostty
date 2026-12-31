import Darwin
import Foundation
import Testing
@testable import Ghostty

struct WorkspaceProcessRecoveryTests {
    typealias Root = WorkspaceProcessIndex.Root

    @Test func closingBeforeTheFirstProcessViewRecoversTheWorkerEvenAfterShellExit() async throws {
        try await withOrphan { root, worker, shell in
            let index = WorkspaceProcessIndex()
            let background = try await index.sample([root])
            #expect(background[worker] == nil)
            shell.terminate()
            shell.waitUntilExit()
            let token = try #require(root.surfaceID)
            try await index.recoverAfterRemoval([.init(instance: root.instance, surfaceID: token, root: nil)])
            let result = try await index.sample([])
            #expect(result[worker] == root)
            #expect(result[root.id] == nil)
        }
    }

    @Test func removalWithoutAnyPriorSampleUsesOnlyTheInheritedSurfaceMarker() async throws {
        try await withOrphan { root, worker, shell in
            let index = WorkspaceProcessIndex()
            shell.terminate()
            shell.waitUntilExit()
            let token = try #require(root.surfaceID)
            try await index.recoverAfterRemoval([.init(instance: UUID(), surfaceID: token + 1, root: nil)])
            let unrelated = try await index.sample([])
            #expect(unrelated[worker] == nil)
            try await index.recoverAfterRemoval([.init(instance: root.instance, surfaceID: token, root: nil)])
            let result = try await index.sample([])
            #expect(result[worker]?.instance == root.instance)
            #expect(result[worker]?.id == worker)
        }
    }

    @Test func restoringAnAvailableSourceRetriesAnAlreadyInspectedWorker() async throws {
        try await withOrphan { root, worker, _ in
            let index = WorkspaceProcessIndex()
            var mismatched = root
            mismatched.surfaceID = 1
            let first = try await index.sample([mismatched], recoverOrphans: true)
            #expect(first[worker] == nil)
            let next = try await index.sample([root], recoverOrphans: true)
            #expect(next[worker] == root)
        }
    }

    @Test func listenerLookupCoversOnlyVerifiedCandidatesWithoutAnOpenProcessView() async throws {
        try await withOrphan { root, worker, _ in
            let index = WorkspaceProcessIndex()
            let replacement = WorkspaceProcessID(pid: worker.pid, seconds: worker.seconds + 1, microseconds: 0)
            let rejected = try await index.trackedListeners([replacement], roots: [root])
            #expect(rejected.isEmpty)
            let found = try await index.trackedListeners([worker], roots: [root])
            #expect(found == [worker])
            let retained = try await index.sample([])
            #expect(retained[worker] == root)
        }
    }

    @Test func aListenerNeedNotBeADirectChildOfLaunchd() async throws {
        try await withOrphan { root, _, _ in
            let token = try #require(root.surfaceID)
            let child = Process()
            let ready = Pipe()
            child.standardOutput = ready
            child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            child.environment = ["GHOSTTY_SURFACE_ID": String(format: "0x%016llx", token)]
            child.arguments = ["-c", "import time; print(1, flush=True); time.sleep(30)"]
            try child.run()
            defer { if child.isRunning { child.terminate() } }
            try #require(!ready.fileHandleForReading.availableData.isEmpty)
            let listener = try #require(WorkspaceProcessID.read(child.processIdentifier))
            let found = try await WorkspaceProcessIndex().trackedListeners([listener], roots: [root])
            #expect(found == [listener])
        }
    }

    private func withOrphan(_ check: (Root, WorkspaceProcessID, Process) async throws -> Void) async throws {
        let shell = Process()
        let output = Pipe()
        let input = Pipe()
        let token = UInt64.random(in: 2..<UInt64.max)
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.environment = ["GHOSTTY_SURFACE_ID": String(format: "0x%016llx", token)]
        // Wait for both exec and reparenting before reporting the PID.
        shell.arguments = ["-c", """
        worker=$(/usr/bin/python3 -c '
        import subprocess, sys
        worker = "import os,time; print(os.getpid(), flush=True); os.close(1); time.sleep(30)"
        subprocess.Popen([sys.executable, "-c", worker], start_new_session=True, stderr=subprocess.DEVNULL)')
        echo "$worker"
        read -r line
        """]
        shell.standardInput = input
        shell.standardOutput = output
        try shell.run()
        defer { if shell.isRunning { shell.terminate() } }
        let message = try #require(String(data: output.fileHandleForReading.availableData, encoding: .utf8))
        let pid = try #require(pid_t(message.trimmingCharacters(in: .whitespacesAndNewlines)))
        let worker = try #require(WorkspaceProcessID.read(pid))
        defer { if WorkspaceProcessID.read(pid) == worker { kill(pid, SIGTERM) } }
        let leader = try #require(WorkspaceProcessID.read(shell.processIdentifier))
        try await check(Root(id: leader, instance: UUID(), surfaceID: token), worker, shell)
    }
}
