import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceProcessIsolationTests {
    private final class Controller: TerminalController {
        let history = ExpiringUndoManager()
        override var undoManager: ExpiringUndoManager? { history }
        override var undoExpiration: Duration { .seconds(30) }
    }

    @Test func closingAProtectedSplitDoesNotExposeItsLiveProcessesDuringUndo() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/private/tmp"
        let owner = Controller(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        let first = try #require(owner.surfaceTree.first)
        let split = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        owner.surfaceTree = try owner.surfaceTree.inserting(view: split, at: first, direction: .right)
        let services = WorkspaceServices()
        services.attach(owner.sidebar)
        defer { services.detach(owner.sidebar) }
        try await wait {
            services.outputAllowed() && WorkspaceProcessMonitor.currentRoots().contains { $0.instance == split.id }
        }
        let before = try await services.sampleProcesses()
        try #require(before.contains { $0.processOrigin?.root.instance == split.id })
        let consent = services.privacyGeneration
        split.passwordInput = true
        defer { split.passwordInput = false }
        services.updateProtection()
        try #require(services.protected)
        owner.history.groupsByEvent = false
        owner.history.beginUndoGrouping()
        owner.closeSurface(split, withConfirmation: false)
        owner.history.endUndoGrouping()
        try #require(!owner.surfaceTree.contains(split) && split.surface != nil)
        services.updateProtection()
        #expect(services.protected)
        let during = try await services.sampleProcesses()
        #expect(!during.contains { $0.processOrigin?.root.instance == split.id })
        owner.history.undo()
        try #require(owner.surfaceTree.contains(split))
        services.updateProtection()
        #expect(services.protected)
        split.passwordInput = false
        services.updateProtection()
        #expect(!services.outputAllowed(since: consent))
        let after = try await services.sampleProcesses()
        #expect(after.contains { $0.processOrigin?.root.instance == split.id && $0.processOrigin?.canVisit == true })
    }

    @Test func listenerFailurePreservesRawProcessesAndBlocksUnverifiedPortOperations() async throws {
        let probe = WorkspaceServiceProbe(inventory: { throw WorkspaceServiceError.observation })
        let id = try #require(WorkspaceProcessID.read(getpid()))
        let origin = WorkspaceProcessIndex.Root(id: id, instance: UUID())
        let endpoint = WorkspaceServiceEndpoint(host: "127.0.0.1", port: 8123)
        let sample = try await probe.read(leaders: [], origins: [id: origin])
        #expect(sample.processes[id]?.id == id)
        #expect(sample.partial)
        #expect(sample.hasUnverifiedOwner(of: endpoint))
        #expect(sample.conflicts(endpoint))
        #expect(!sample.owns(endpoint, leader: id))
        do {
            _ = try await probe.read(leaders: [id])
            Issue.record("Service preflight requires a verified listener inventory")
        } catch WorkspaceServiceError.observation {}
    }

    private func wait(line: Int = #line, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition(), "Timed out at line \(line)")
    }
}

extension WorkspaceProcessIsolationTests {
    @Test func unobservedOrphanListenerStaysPrivateAndReservesItsPort() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/private/tmp"
        let owner = TerminalController(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        window.makeKeyAndOrderFront(nil)
        let surface = try #require(owner.surfaceTree.first)
        func token() -> UInt64? {
            WorkspaceProcessMonitor.currentRoots().first { $0.instance == surface.id }?.surfaceID
        }
        try await wait { token() != nil }
        // Skip the observable parent branch, as a daemon that double-forks
        // between polling cycles would. Only one listener inherits the marker.
        let script = Process()
        let output = Pipe()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        script.environment = ["GHOSTTY_SURFACE_ID": String(format: "0x%016llx", try #require(token()))]
        script.arguments = ["-c", """
        import os, socket, subprocess, sys
        for env in [os.environ, {}]:
            with socket.socket() as sock:
                sock.bind(('127.0.0.1', 0))
                sock.listen()
                child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'],
                                         env=env, start_new_session=True, pass_fds=[sock.fileno()],
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                print(child.pid, sock.getsockname()[1])
        """]
        script.standardOutput = output
        try script.run()
        script.waitUntilExit()
        let message = try #require(String(data: output.fileHandleForReading.availableData, encoding: .utf8))
        let fields = message.split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
        try #require(fields.count == 4)
        let privateID = try #require(WorkspaceProcessID.read(pid_t(fields[0])))
        let externalID = try #require(WorkspaceProcessID.read(pid_t(fields[2])))
        defer {
            for id in [privateID, externalID] where WorkspaceProcessID.read(id.pid) == id { kill(id.pid, SIGTERM) }
        }
        let endpoint = WorkspaceServiceEndpoint(host: "127.0.0.1", port: fields[1])
        surface.passwordInput = true
        defer { surface.passwordInput = false }
        let services = WorkspaceServices()
        services.attach(owner.sidebar)
        defer { services.detach(owner.sidebar) }
        try await wait { services.occupied(endpoint) && services.rows.contains { $0.id == .observed(externalID) } }
        #expect(services.protected)
        #expect(!services.rows.contains { $0.id == .observed(privateID) })
    }
}
