import Darwin
import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceServiceLifecycleTests {
    private typealias Fixture = WorkspaceServicesTests.Fixture

    // Keep sockets on the loopback interface and let the kernel choose ports.
    func listen() throws -> (descriptor: Int32, port: Int) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound, Darwin.listen(descriptor, 1) == 0 else {
            close(descriptor)
            throw WorkspaceServiceError.observation
        }
        return (descriptor, Int(UInt16(bigEndian: address.sin_port)))
    }

    private func server(_ port: Int) -> String {
        """
        exec /usr/bin/python3 -u -c '
        import socket, time
        time.sleep(.25)
        first, second = socket.socket(), socket.socket()
        first.bind(("127.0.0.1", \(port)))
        second.bind(("127.0.0.1", 0))
        first.listen()
        second.listen()
        print("listening")
        time.sleep(120)'
        """
    }

    private func sample(_ run: WorkspaceCommandRun, fixture: Fixture) async throws -> WorkspaceServiceSnapshot {
        for _ in 0..<50 {
            let snapshot = try await fixture.commands.serviceSnapshot()
            if run.ready(in: snapshot) { return snapshot }
            if !run.state.active { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw WorkspaceServiceError.notReady
    }

    @Test func portConflictRetryAndStaleRestartProtectTheActualOwner() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let occupied = try listen()
        var released = false
        defer { if !released { close(occupied.descriptor) } }
        let target = try fixture.add("Core", text: server(occupied.port), port: occupied.port)
        let commands = fixture.commands
        await #expect(throws: WorkspaceServiceError.self) {
            try await commands.startService(target, in: fixture.catalog)
        }
        #expect(commands.runs.isEmpty)
        let failure = try #require(fixture.rows(nil).first)
        #expect(failure.matches(.abnormal, search: "core"))
        #expect(failure.reason?.contains(String(occupied.port)) == true)
        try #require(close(occupied.descriptor) == 0)
        released = true
        let run = try await commands.startService(target, in: fixture.catalog)
        #expect(fixture.rows(nil).first?.state == .unreadable)
        let snapshot = try await sample(run, fixture: fixture)
        let rows = fixture.rows(snapshot).filter { $0.project?.id == fixture.project.id }
        try #require(rows.count == 1)
        #expect(rows[0].state == .listening)
        #expect(rows[0].endpoints.count == 2)
        #expect(rows[0].primary?.port == occupied.port)
        #expect(rows[0].memory != "—")
        #expect(commands.latestTest(projectID: fixture.project.id, directory: target.root.directory) == nil)
        let successor = try await commands.startService(target, in: fixture.catalog, replacing: run)
        #expect(run.state == .stopped)
        await #expect(throws: WorkspaceCommandsError.busy) {
            try await commands.startService(target, in: fixture.catalog, replacing: run)
        }
        _ = try await sample(successor, fixture: fixture)
        try await successor.stopAndWait()
        let final = try await commands.serviceSnapshot()
        let endpoint = try #require(target.command.expectedEndpoint)
        #expect(!final.conflicts(endpoint))
    }

    @Test func delayedListenerUnlocksDependentsAndReusePreservesTheOriginalInstance() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let commands = fixture.commands
        let socket = try listen()
        close(socket.descriptor)
        let core = try fixture.add("Core", text: server(socket.port), port: socket.port)
        let blog = try fixture.add("Blog")
        let template = try fixture.template([blog, core], dependencies: [blog.command.id: [core.command.id]])
        let preview = try await fixture.preview(template)
        try #require(commands.runs.isEmpty && preview.blocked.isEmpty)
        let runs = try await preview.launchServices()
        try #require(runs.count == 2)
        #expect(runs[0].command == core.command && runs[1].command == blog.command)
        #expect(runs[1].date.timeIntervalSince(runs[0].date) >= 0.25)
        let owner = try #require(preview.batch)
        let original = owner.stopPlan(in: commands)
        #expect(original.map(\.id) == [blog.command.id, core.command.id])
        let another = try await fixture.preview(fixture.template([core]))
        #expect(another.reuse[core.command.id] == runs[0].instanceID)
        let reused = try await another.launchServices()
        #expect(reused.isEmpty)
        await #expect(throws: WorkspaceTemplateError.self) { try await owner.stop(original, in: commands) }
        let shared = owner.stopPlan(in: commands)
        #expect(shared[1].reason != nil)
        try await owner.stop(shared, in: commands)
        #expect(runs[1].state == .stopped && runs[0].state == .running)
        let borrower = try #require(another.batch)
        try await borrower.stop(borrower.stopPlan(in: commands), in: commands)
        #expect(runs[0].state == .running)
        let replacement = try await commands.startService(core, in: fixture.catalog, replacing: runs[0])
        let remaining = owner.stopPlan(in: commands)
        #expect(remaining.first?.reason != nil)
        try await owner.stop(remaining, in: commands)
        #expect(replacement.state == .running)
    }

    @Test func failedPrerequisiteBlocksOnlyItsDependentsAndCannotReplay() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let socket = try listen()
        close(socket.descriptor)
        let core = try fixture.add("Core", text: "exit 7", port: socket.port)
        let blog = try fixture.add("Blog")
        let other = try fixture.add("Other")
        let template = try fixture.template([core, blog, other], dependencies: [blog.command.id: [core.command.id]])
        let preview = try await fixture.preview(template)
        let started = try await preview.launchServices()
        #expect(started.map(\.command) == [core.command, other.command])
        let batch = try #require(preview.batch)
        #expect(batch.entries[0].failure != nil)
        #expect(batch.entries[1].blocked)
        #expect(batch.entries[2].instance != nil)
        await #expect(throws: WorkspaceTemplateError.self) { try await preview.launchServices() }
        #expect(fixture.commands.runs.count == 2)
    }

    @Test func cancellationWhileWaitingPreservesAStoppableInstance() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let socket = try listen()
        close(socket.descriptor)
        let core = try fixture.add("Core", port: socket.port)
        let blog = try fixture.add("Blog")
        let template = try fixture.template([core, blog], dependencies: [blog.command.id: [core.command.id]])
        let preview = try await fixture.preview(template)
        let launch = Task { try await preview.launchServices() }
        defer { launch.cancel() }
        for _ in 0..<200 where fixture.commands.runs.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        let batch = try #require(preview.batch)
        batch.cancelled = true
        await #expect(throws: CancellationError.self) { try await launch.value }
        #expect(fixture.commands.runs.count == 1)
        try await batch.stop(batch.stopPlan(in: fixture.commands), in: fixture.commands)
        #expect(!fixture.commands.runs.contains(where: { $0.state.active }))
    }
}
