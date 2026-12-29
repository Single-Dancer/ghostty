import Darwin
import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceServicesTests {
    @MainActor
    struct Fixture {
        let files: WorkspaceFilesFixture
        let project: WorkspaceProject
        let catalog: WorkspaceCatalog
        let store: WorkspaceTemplateStore
        let commands: WorkspaceCommandsStore
        let defaults: UserDefaults
        private let suite = UUID().uuidString

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            files = try WorkspaceFilesFixture()
            catalog = WorkspaceCatalog(defaults: defaults)
            project = try catalog.add(files.root.directory)
            store = WorkspaceTemplateStore(defaults: defaults)
            commands = WorkspaceCommandsStore(defaults: defaults, catalog: catalog)
        }

        // The test stops the service. This safety cap must outlast a busy host
        // running the other suites on the main actor before our next assertion.
        func add(_ name: String, text: String = "exec /bin/sleep 120", port: Int? = nil) throws -> WorkspaceServiceTarget {
            let command = WorkspaceCommand(name: name, text: text, kind: .start, expectedPort: port)
            try commands.change(projectID: project.id, from: nil, to: command)
            return try WorkspaceServiceTarget(project: project, command: command, root: files.root)
        }

        func template(_ targets: [WorkspaceServiceTarget], dependencies: [UUID: [UUID]] = [:]) throws -> WorkspaceTemplate {
            var draft = WorkspaceTemplateDraft(project: project)
            draft.name = UUID().uuidString
            draft.services = targets.map(\.command.id)
            draft.dependencies = dependencies
            return try WorkspaceTemplate(draft: draft, project: project, catalog: catalog)
        }

        func preview(_ template: WorkspaceTemplate) async throws -> WorkspaceTemplatePreview {
            try store.insert(template)
            return try await WorkspaceTemplatePreview(template: template, store: store, catalog: catalog, commands: commands)
        }

        func rows(_ snapshot: WorkspaceServiceSnapshot?, sources: [WorkspaceServiceSource] = []) -> [WorkspaceServiceRow] {
            WorkspaceServiceRow.collect(projects: [project], commands: commands, snapshot: snapshot, sources: sources,
                                        unavailable: snapshot == nil)
        }

        // Like WorkspaceCommandsTests, count polls for fixture cleanup. Other
        // suites can occupy the main actor before the first exit callback.
        func stop(_ run: WorkspaceCommandRun) async throws {
            try #require(run.ownsLeader)
            run.stop()
            for _ in 0..<125 where run.state.active && run.stopFailure == nil {
                try await Task.sleep(for: .milliseconds(40))
            }
            try #require(run.stopFailure == nil)
            try #require(run.state == .stopped)
            #expect(!run.ownsLeader)
        }

        func cleanUp() {
            commands.runs.forEach { $0.stop(immediately: true) }
            defaults.removePersistentDomain(forName: suite)
            files.cleanUp()
        }
    }

    @Test func legacyStartupAndDamagedPreferencesNeverExecuteOrOverwrite() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let legacy = try fixture.add("Legacy").command
        let restored = WorkspaceCommandsStore(defaults: fixture.defaults)
        #expect(restored.commands(for: fixture.project.id) == [legacy])
        #expect(restored.runs.isEmpty)
        #expect(legacy.expectedEndpoint == nil)
        var invalid = legacy
        invalid.expectedPort = 65536
        let corrupt = try PropertyListEncoder().encode([fixture.project.id: [invalid]])
        fixture.defaults.set(corrupt, forKey: "TerminalWorkspaceCommands")
        let broken = WorkspaceCommandsStore(defaults: fixture.defaults)
        #expect(broken.storageError != nil)
        #expect(throws: WorkspaceCommandsError.storage) {
            try broken.change(projectID: fixture.project.id, from: nil, to: legacy)
        }
        #expect(fixture.defaults.data(forKey: "TerminalWorkspaceCommands") == corrupt)
    }

    @Test func webAddressesRequireDeclaredProtocolAndVerifiedBinding() throws {
        var command = WorkspaceCommand(name: "Web", text: "echo http://localhost:9000", kind: .start, expectedPort: 9000)
        let loopback = try #require(command.expectedEndpoint)
        let wildcard = WorkspaceServiceEndpoint(host: "0.0.0.0", port: 9000)
        let ipv6 = WorkspaceServiceEndpoint(host: "::", port: 9000)
        #expect(!ipv6.conflicts(with: wildcard))
        #expect(!loopback.covers(wildcard))
        #expect(wildcard.covers(loopback))
        #expect(!loopback.conflicts(with: .init(host: "127.0.0.2", port: 9000)))
        #expect(loopback.webURL(for: command) == nil)
        command.serviceProtocol = .tcp
        #expect(loopback.webURL(for: command) == nil)
        command.serviceProtocol = .http
        #expect(wildcard.webURL(for: command)?.absoluteString == "http://127.0.0.1:9000")
        #expect(WorkspaceServiceEndpoint(host: "localhost.example", port: 9000).webURL(for: command) == nil)
        command.serviceProtocol = .https
        command.serviceBind = .ipv6
        #expect(ipv6.webURL(for: command)?.absoluteString == "https://[::1]:9000")
        #expect(loopback.webURL(for: command) == nil)
    }

    @Test func manualSourceRequiresUniqueSessionAndMatchingTerminal() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let source = WorkspaceServiceSource(window: ObjectIdentifier(fixture.commands), surface: UUID(),
                                            projectID: fixture.project.id, foreground: 234, tty: 34,
                                            agentID: UUID(), taskID: UUID(), title: "Agent", checkout: nil)
        let identity = WorkspaceProcessID(pid: 333, seconds: 100, microseconds: 0)
        let endpoints: Set<WorkspaceServiceEndpoint> = [.init(host: "::1", port: 4000), .init(host: "127.0.0.1", port: 4001)]
        let process = WorkspaceServiceProcess(id: identity, group: 333, tty: 34, foreground: 234,
                                              ancestors: [getpid(), 234], name: "Demo", directory: nil, memory: 500, cpu: nil,
                                              endpoints: endpoints)
        let sample = WorkspaceServiceSnapshot(processes: [identity: process])
        let rows = fixture.rows(sample, sources: [source])
        try #require(rows.count == 1)
        #expect(rows[0].source == source)
        #expect(rows[0].matches(.running, search: ":4001"))
        #expect(!rows[0].matches(.stopped, search: "demo"))
        #expect(rows[0].cpu == "—")
        #expect(rows[0].run == nil && rows[0].command == nil)
        #expect(fixture.rows(sample, sources: [source, source]).isEmpty)
        #expect(fixture.rows(sample).isEmpty)
        let external = WorkspaceServiceProcess(id: identity, group: 234, tty: 34, foreground: 234, ancestors: [],
                                               name: "Demo", directory: nil, memory: nil, cpu: nil, endpoints: endpoints)
        let row = try #require(fixture.rows(.init(processes: [identity: external]), sources: [source]).first)
        #expect(row.source == nil && row.project == nil)
        let endpoint = try #require(row.primary)
        #expect(row.webURL(endpoint) == nil)
    }

    @Test func boundedLogFiltersErrorsClearsAndPreviewsOnlySelectedText() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let target = try fixture.add("Blog")
        var log = WorkspaceCommandLog()
        log.append(Array(String(repeating: "成功", count: 12500).utf8)[...])
        #expect(log.truncated && log.tail.count == 65536)
        let cleared = log.received
        let line = "GET /account HTTP/1.1\" 401"
        log.append(Array(("\u{1b}" + line).utf8)[...])
        let output = try #require(String(bytes: log.tail.drop(while: { $0 & 0xc0 == 0x80 }), encoding: .utf8))
        #expect(WorkspaceServiceLog.visible(output, received: log.received, cleared: cleared) == line)
        #expect(WorkspaceServiceLog.isError(line))
        #expect(WorkspaceServiceLog.isError("[ERROR] start failed"))
        #expect(WorkspaceServiceLog.isError("POST /login 503"))
        #expect(!WorkspaceServiceLog.isError("GET /posts HTTP/1.1\" 200"))
        #expect(!WorkspaceServiceLog.isError("read 401 bytes"))
        let draft = try WorkspaceServiceLog.draft(selection: line, command: target.command, root: target.root)
        #expect(draft.instruction.hasSuffix(line))
        #expect(!draft.instruction.contains("成功"))
        #expect(throws: WorkspaceDispatchError.self) {
            try WorkspaceServiceLog.draft(selection: String(repeating: "字", count: 12000), command: target.command, root: target.root)
        }
    }

    @Test func dependencyGraphPreservesOrderRejectsForeignReferencesDuplicatesAndCycles() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = try fixture.add("Blog")
        let second = try fixture.add("Core")
        let blog = first.command.id
        let core = second.command.id
        let legacy = try fixture.template([first, second])
        #expect(legacy.dependencies == nil)
        #expect(try legacy.orderedServices() == [blog, core])
        let ordered = try fixture.template([first, second], dependencies: [blog: [core]])
        #expect(try ordered.orderedServices() == [core, blog])
        for graph in [[blog: [core], core: [blog]], [core: [core]], [blog: [UUID()]], [blog: [core, core]]] {
            #expect(throws: WorkspaceServiceError.self) { try fixture.template([first, second], dependencies: graph) }
        }
    }
}
