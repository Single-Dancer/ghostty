import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceJobAgentTests {
    @Test func stoppingAChildKeepsTheAgentAndItsOtherJobAliveAfterRegrouping() async throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        // Exercise the real PTY and authenticated hook without contacting a provider.
        let executable = try #require(Bundle.main.executablePath)
        try fixture.files.write("agent.py", """
        import os, subprocess, sys, time
        subprocess.run([sys.argv[1], "+workspace-event"],
                       input=b'{"hook_event_name":"SessionStart","source":"startup"}', check=True)
        jobs = []
        for command in [
            'import socket,time; s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(); time.sleep(45)',
            'import time; time.sleep(45)'
        ]:
            jobs.append(subprocess.Popen([sys.executable, "-c", command], preexec_fn=os.setpgrp))
        for job in jobs:
            job.wait()
        """)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceAgent = .codex
        config.workspaceSession.projectID = fixture.project.id
        config.inheritedWorkspaceProjectID = fixture.project.id
        config.workingDirectory = fixture.project.directory.path
        config.workspaceProjectDirectory = fixture.project.directory
        config.command = "/usr/bin/python3 agent.py '\(executable)'"
        let owner = TerminalController(try #require(NSApp.delegate as? AppDelegate).ghostty, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        let surface = try #require(owner.surfaceTree.first)
        let services = WorkspaceServices(commands: fixture.commands, catalog: fixture.catalog)
        services.attach(owner.sidebar)
        defer { services.detach(owner.sidebar) }
        var rows = [WorkspaceServiceRow]()
        for _ in 0..<50 {
            rows = try await services.sampleJobs()
            if rows.count == 2 && rows.contains(where: { $0.primary != nil }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let session = try #require(surface.workspaceAgent)
        let foreground = try #require(surface.surfaceModel?.foregroundPID)
        try #require(session.confirmsServiceGroup(pid_t(foreground)))
        let root = try #require(session.serviceProcess)
        try #require(WorkspaceProcessID.read(root.pid) == root)
        try #require(rows.count == 2)
        let listener = try #require(rows.first { $0.primary != nil })
        let endpoint = try #require(listener.primary)
        let agent = try #require(listener.source?.agentProcess)
        let request = try #require(listener.interruptRequest(generation: services.privacyGeneration))
        let other = try #require(rows.first { $0.primary == nil })
        surface.workspaceSession.projectID = UUID()
        let tree = try await services.sampleProcesses().filter { $0.processOrigin?.root.instance == surface.id }
        let identities = Set(tree.flatMap(\.processes).map(\.id))
        #expect(identities.contains(agent))
        #expect(Set(rows.flatMap(\.processes).map(\.id)).isSubset(of: identities))
        #expect(tree.allSatisfy { $0.project?.id == fixture.project.id })
        let moved = try await services.verifyJob(other)
        #expect(moved.project?.id == fixture.project.id)
        try await services.interrupt(request)
        for _ in 0..<100 where WorkspaceProcessID.read(request.id.leader.pid) == request.id.leader {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(WorkspaceProcessID.read(request.id.leader.pid) != request.id.leader)
        #expect(WorkspaceProcessID.read(agent.pid) == agent)
        let after = try await services.sampleJobs()
        #expect(after.map(\.id) == [other.id])
        let sample = try await WorkspaceServiceProbe.shared.read(leaders: [])
        #expect(!sample.conflicts(endpoint))
        try await services.interrupt(#require(other.interruptRequest(generation: services.privacyGeneration)))
        for _ in 0..<100 where WorkspaceProcessID.read(agent.pid) == agent {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(WorkspaceProcessID.read(agent.pid) != agent)
    }
}
