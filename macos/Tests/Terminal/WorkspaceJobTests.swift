import Darwin
import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceJobTests {
    @Test func backgroundBuildAndPipelineRemainDistinctAfterTheLastPortCloses() throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let shell = WorkspaceProcessID(pid: 310, seconds: 100, microseconds: 0)
        let source = WorkspaceServiceSource(
            window: ObjectIdentifier(fixture.commands), surface: UUID(), projectID: nil, foreground: 410,
            tty: 34, agentID: nil, taskID: nil, title: "Shell", checkout: nil, shell: shell
        )
        func worker(_ pid: pid_t, group: pid_t, port: Int? = nil) -> WorkspaceServiceProcess {
            .init(id: .init(pid: pid, seconds: 101, microseconds: 0), group: group, tty: 34, foreground: 410,
                  ancestors: [getpid(), shell.pid], name: "python", directory: nil, memory: nil, cpu: nil,
                  endpoints: port.map { [.init(host: "127.0.0.1", port: $0)] } ?? [])
        }
        let build = worker(400, group: 400)
        let leader = worker(410, group: 410, port: 4101)
        let pipe = worker(411, group: 410, port: 4102)
        var sample = WorkspaceServiceSnapshot(processes: [build.id: build, leader.id: leader, pipe.id: pipe])
        let rows = fixture.rows(sample, sources: [source])
        #expect(rows.contains { $0.state == .running && $0.processes.first?.id == build.id })
        let service = try #require(rows.first { $0.matches(.running, search: ":4102") })
        #expect(service.endpoints.map(\.port) == [4101, 4102])
        #expect(service.source == source && service.project == nil)
        sample.processes[leader.id]?.endpoints = []
        sample.processes[pipe.id]?.endpoints = []
        let remaining = fixture.rows(sample, sources: [source])
        #expect(remaining.count == 2)
        #expect(remaining.contains { $0.id == service.id && $0.state == .running })
        #expect(fixture.rows(sample, sources: [source, source]).isEmpty)
    }
}

extension WorkspaceJobTests {
    @Test func agentTasksRequireTheirOriginalInstanceAndAnIsolatedGroupToStop() throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let shell = WorkspaceProcessID(pid: 310, seconds: 99, microseconds: 0)
        let agent = WorkspaceProcessID(pid: 400, seconds: 100, microseconds: 0)
        let source = WorkspaceServiceSource(
            window: ObjectIdentifier(fixture.commands), surface: UUID(), projectID: fixture.project.id, foreground: agent.pid,
            tty: 34, agentID: UUID(), taskID: UUID(), title: "Codex", checkout: nil, shell: shell,
            agentProcess: agent, session: shell.pid
        )
        func task(_ pid: pid_t, group: pid_t, name: String) -> WorkspaceServiceProcess {
            .init(id: .init(pid: pid, seconds: 101, microseconds: 0), group: group, tty: 34,
                  foreground: agent.pid, ancestors: [getpid(), shell.pid, agent.pid], name: name,
                  directory: nil, memory: nil, cpu: nil, parent: agent.pid, session: shell.pid,
                  commandLine: name + " train.py", groupMembers: [pid])
        }
        let script = task(401, group: 401, name: "python3")
        let shared = task(402, group: agent.pid, name: "python3")
        let helper = task(403, group: 403, name: "codex-helper")
        let processes = [script, shared, helper]
        var sample = WorkspaceServiceSnapshot(processes: Dictionary(uniqueKeysWithValues: processes.map { ($0.id, $0) }))
        let rows = fixture.rows(sample, sources: [source])
        try #require(rows.count == 2)
        #expect(rows.allSatisfy { $0.project?.id == fixture.project.id })
        #expect(Set(rows.map { $0.displayName(hidden: false) }).count == 2)
        #expect(rows.filter { $0.interruptRequest(generation: 0) != nil }.map(\.processes.first?.id) == [script.id])
        let page = WorkspaceServicePage()
        page.search = "train.py"
        #expect(rows.allSatisfy { page.includes($0, hidden: false) })
        #expect(!rows.contains { page.includes($0, hidden: true) })
        for source in [WorkspaceServicePage.Source.services, .temporary, .ended] {
            page.source = source
            #expect(!rows.contains { page.includes($0, hidden: false) })
        }
        var changed = source
        changed.agentProcess = .init(pid: agent.pid, seconds: 102, microseconds: 0)
        #expect(fixture.rows(sample, sources: [changed]).isEmpty)
        #expect(WorkspaceServiceRow.collect(
            projects: [], commands: fixture.commands, snapshot: sample, sources: [source], unavailable: false
        ).isEmpty)
        sample.processes[script.id]?.groupMembers = [401, 404]
        #expect(fixture.rows(sample, sources: [source]).allSatisfy { $0.interruptRequest(generation: 0) == nil })
    }
}
