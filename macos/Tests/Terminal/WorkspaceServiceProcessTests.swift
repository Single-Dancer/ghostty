import Darwin
import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceServiceProcessTests {
    @Test func failedServiceLeaderReapsItsListeningGroupBeforeReleasingTheRun() async throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let script = """
        exec /usr/bin/python3 -u -c '
        import os, signal, socket, time
        reader, writer = os.pipe()
        if os.fork():
            os.close(writer)
            os.read(reader, 1)
            for _ in range(1800):
                if os.path.exists("fail-supervisor"):
                    break
                time.sleep(.05)
            os._exit(7)
        os.close(reader)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        listener = socket.socket()
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        print(os.getpid(), os.getpgrp(), listener.getsockname()[1])
        os.write(writer, b"x")
        time.sleep(120)'
        """
        let target = try fixture.add("Supervisor", text: script)
        let control = try await fixture.commands.startService(fixture.add("Control"), in: fixture.catalog)
        let run = try await fixture.commands.startService(target, in: fixture.catalog)
        for _ in 0..<150 where run.output.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let identifiers = run.output.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        try #require(identifiers.count == 3)
        let child = try #require(WorkspaceProcessID.read(identifiers[0]))
        let leader = try #require(run.leader)
        try #require(identifiers[1] == leader.pid && getpgid(child.pid) == leader.pid)
        defer {
            if WorkspaceProcessID.read(child.pid) == child && getpgid(child.pid) == leader.pid { kill(child.pid, SIGKILL) }
        }
        try fixture.files.write("fail-supervisor", "")
        for _ in 0..<150 where run.state == .running { try await Task.sleep(for: .milliseconds(20)) }
        if WorkspaceProcessID.read(child.pid) == child {
            #expect(run.state == .stopping)
            #expect(fixture.commands.activeService(target.key) === run)
        }
        for _ in 0..<250 where run.state.active { try await Task.sleep(for: .milliseconds(20)) }
        #expect(run.state == .exited(7))
        #expect(WorkspaceProcessID.read(child.pid) != child)
        #expect(control.ownsLeader)
        let sample = try await fixture.commands.serviceSnapshot()
        #expect(!sample.conflicts(.init(host: "127.0.0.1", port: Int(identifiers[2]))))
        try await control.stopAndWait()
    }

    @Test func aSecondListenerOrUnreadableOwnerBlocksWebAccessAndReuse() async throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let original = try fixture.add("Web").command
        var command = original
        command.expectedPort = 1
        command.serviceProtocol = .http
        try fixture.commands.change(projectID: fixture.project.id, from: original, to: command)
        let target = try WorkspaceServiceTarget(project: fixture.project, command: command, root: fixture.files.root)
        let run = try fixture.commands.spawn(command, projectID: fixture.project.id, root: target.root, target: target)
        let leader = try #require(run.leader)
        let expected = try #require(command.expectedEndpoint)
        let wildcard = WorkspaceServiceEndpoint(host: "0.0.0.0", port: expected.port)
        let other = WorkspaceProcessID(pid: 123, seconds: 1, microseconds: 0)
        var sample = WorkspaceServiceSnapshot(processes: [leader: listener(leader, endpoint: wildcard)])
        #expect(run.ready(in: sample))
        #expect(fixture.rows(sample).first?.webURL(wildcard) != nil)
        for competing in [wildcard, expected] {
            sample.processes[other] = listener(other, endpoint: competing)
            #expect(!run.ready(in: sample))
            #expect(fixture.rows(sample).first?.webURL(wildcard) == nil)
        }
        sample.processes[other] = listener(other, endpoint: .init(host: "127.0.0.2", port: expected.port))
        #expect(run.ready(in: sample))
        sample.processes[other] = nil
        sample.unreadable.insert(expected)
        #expect(!run.ready(in: sample))
        #expect(fixture.rows(sample).first?.webURL(wildcard) == nil)
        try await fixture.stop(run)
    }

    private func listener(_ identity: WorkspaceProcessID, endpoint: WorkspaceServiceEndpoint) -> WorkspaceServiceProcess {
        .init(id: identity, group: identity.pid, tty: 0, foreground: 0, ancestors: [],
              name: "Service", directory: nil, memory: nil, cpu: nil, endpoints: [endpoint])
    }

    @Test(arguments: [false, true])
    func wildcardRespectsKernelIPv6OnlyFlag(ipv6Only: Bool) async throws {
        let descriptor = socket(AF_INET6, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var loopback = if_nametoindex("lo0")
        var flag: Int32 = ipv6Only ? 1 : 0
        try #require(loopback > 0)
        try #require(setsockopt(descriptor, IPPROTO_IPV6, IPV6_BOUND_IF, &loopback, 4) == 0)
        try #require(setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &flag, 4) == 0)
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        var length = socklen_t(address.sin6_len)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        try #require(bound && listen(descriptor, 1) == 0)
        let port = Int(UInt16(bigEndian: address.sin6_port))
        let sample = try await WorkspaceServiceProbe.shared.read(leaders: [])
        let owner = try #require(WorkspaceProcessID.read(getpid()))
        let endpoint = try #require(sample.processes[owner]?.endpoints.first { $0.port == port && $0.ipv6 })
        let command = WorkspaceCommand(name: "Web", text: "test", kind: .start, expectedPort: port, serviceProtocol: .http)
        let expected = try #require(command.expectedEndpoint)
        #expect(endpoint.covers(expected) == !ipv6Only)
        #expect(expected.conflicts(with: endpoint) == !ipv6Only)
        #expect(endpoint.webURL(for: command)?.absoluteString == (ipv6Only ? nil : "http://127.0.0.1:\(port)"))
    }

    @Test func backgroundShellListenerSurvivesAChangeToAnUnrelatedForegroundJob() throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let shell = WorkspaceProcessID(pid: 300, seconds: 100, microseconds: 0)
        let source = WorkspaceServiceSource(
            window: ObjectIdentifier(fixture.commands), surface: UUID(), projectID: fixture.project.id,
            foreground: 500, tty: 34, agentID: nil, taskID: nil, title: "Shell", checkout: nil, shell: shell
        )
        let child = WorkspaceProcessID(pid: 400, seconds: 101, microseconds: 0)
        let listener = WorkspaceServiceProcess(
            id: child, group: child.pid, tty: 34, foreground: 500, ancestors: [getpid(), shell.pid],
            name: "Web", directory: nil, memory: nil, cpu: nil, endpoints: [.init(host: "127.0.0.1", port: 4001)]
        )
        let sample = WorkspaceServiceSnapshot(processes: [child: listener])
        #expect(fixture.rows(sample, sources: [source]).first?.source == source)
        var replaced = source
        replaced.shell = .init(pid: shell.pid, seconds: 102, microseconds: 0)
        #expect(fixture.rows(sample, sources: [replaced]).isEmpty)
    }

    @Test func agentRegroupingDoesNotMoveTheOriginalListenerToAnotherProject() throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let launch = fixture.project
        let reassigned = UUID()
        let source = WorkspaceServiceSource.projectID(
            assigned: reassigned, launch: (launch.id, launch.directory), projects: [launch]
        )
        #expect(source == launch.id)
        #expect(WorkspaceServiceSource.projectID(assigned: reassigned, launch: (launch.id, launch.directory), projects: []) == nil)
        #expect(WorkspaceServiceSource.projectID(assigned: reassigned, launch: (launch.id, fixture.files.base), projects: [launch]) == nil)
    }
}
