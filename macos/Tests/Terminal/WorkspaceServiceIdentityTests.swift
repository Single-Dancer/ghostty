import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceServiceIdentityTests {
    @Test func oneDefinitionInTwoWorktreesKeepsIndependentRunsAndSockets() async throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let project = fixture.project
        let git = WorkspaceWorktreeTests()
        try git.git("init", "-b", "base", in: project.directory)
        try git.git("commit", "--allow-empty", "-m", "Base", in: project.directory)
        let repository = try await WorkspaceRepository.inspect(project.directory)
        let plan = try #require(repository)
        let command = try fixture.add("Web", text: """
        exec /usr/bin/python3 -u -c '
        import os, socket, time
        listeners = []
        for index in range(2 if os.path.exists("extra") else 1):
            listener = socket.socket()
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            listeners.append(listener)
        print("ready")
        time.sleep(120)'
        """).command
        let commands = fixture.commands
        var runs: [WorkspaceCommandRun] = []
        for branch in ["first", "second"] {
            let tree = try await plan.create(branch: branch, sessionDirectory: project.directory)
            if branch == "first" {
                try "".write(to: tree.directory.appendingPathComponent("extra"), atomically: true, encoding: .utf8)
            }
            let target = try WorkspaceServiceTarget(project: project, command: command,
                                                    root: WorkspaceFilesRoot(tree.directory), tree: tree)
            let run = try await commands.startService(target, in: fixture.catalog)
            runs.append(run)
        }
        for _ in 0..<120 where runs.contains(where: { $0.output.isEmpty }) { try await Task.sleep(for: .milliseconds(30)) }
        let sample = try await commands.serviceSnapshot()
        let rows = fixture.rows(sample).filter { $0.project?.id == project.id }
        try #require(rows.count == 2)
        #expect(Set(rows.map(\.id)).count == 2)
        #expect(Set(rows.compactMap(\.checkout)).count == 2)
        #expect(rows.map(\.endpoints.count).sorted() == [1, 2])
        #expect(Set(rows.flatMap(\.endpoints)).count == 3)
        #expect(rows.allSatisfy { $0.state == .running && $0.command?.id == command.id })
        try await runs[0].stopAndWait()
        #expect(runs[1].ownsLeader)
        try await runs[1].stopAndWait()
    }

    @Test func directoryReplacementInvalidatesRestartAndLogHandoffButNotStop() async throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let target = try fixture.add("Legacy")
        let run = try await fixture.commands.startService(target, in: fixture.catalog)
        var draft = try WorkspaceServiceLog.draft(selection: "before\nCUT\nlast", command: target.command, root: target.root)
        draft.instruction = "last"
        let dispatch = try WorkspaceDispatch(project: fixture.project, groupID: nil, trees: [], drafts: [draft], context: "")
        try dispatch.check(in: fixture.catalog)
        #expect(dispatch.recipients.map(\.prompt) == ["last"])
        let directory = target.root.directory
        try FileManager.default.moveItem(at: directory, to: fixture.files.base.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(throws: WorkspaceLaunchError.directoryChanged) { try dispatch.check(in: fixture.catalog) }
        await #expect(throws: WorkspaceLaunchError.directoryChanged) {
            try await fixture.commands.startService(target, in: fixture.catalog, replacing: run)
        }
        // A new command sheet can capture the replacement as a fresh root.
        let replacement = try WorkspaceServiceTarget(project: fixture.project, command: target.command,
                                                     root: WorkspaceFilesRoot(directory))
        await #expect(throws: WorkspaceLaunchError.directoryChanged) {
            try await fixture.commands.startService(replacement, in: fixture.catalog)
        }
        #expect(run.ownsLeader)
        #expect(fixture.commands.runs.count == 1)
        try await run.stopAndWait()
    }

    @Test func relocatingAnActiveServiceDoesNotGrantASecondLaunch() async throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let target = try fixture.add("Worker")
        let commands = fixture.commands
        let run = try await commands.startService(target, in: fixture.catalog)
        let moved = fixture.files.base.appendingPathComponent("relocated", isDirectory: true)
        try FileManager.default.moveItem(at: target.root.directory, to: moved)
        try fixture.catalog.relocate(fixture.project.id, to: moved)
        let project = try #require(fixture.catalog.projects.first)
        let relocated = try WorkspaceServiceTarget(project: project, command: target.command, root: WorkspaceFilesRoot(moved))
        #expect(relocated.root != target.root)
        #expect(relocated.key == target.key)
        #expect(commands.activeService(relocated.key) === run)
        #expect(commands.usesServiceDirectory(relocated.root))
        await #expect(throws: WorkspaceCommandsError.busy) {
            try await commands.startService(relocated, in: fixture.catalog)
        }
        #expect(throws: WorkspaceCommandsError.busy) {
            try commands.run(target.command, projectID: project.id, root: relocated.root)
        }
        try await fixture.stop(run)
        #expect(!commands.usesServiceDirectory(relocated.root))
        let next = try await commands.startService(relocated, in: fixture.catalog)
        #expect(next.instanceID != run.instanceID)
        #expect(fixture.rows(nil).filter { $0.command?.id == target.command.id }.count == 1)
        try await fixture.stop(next)
    }

    @Test func concurrentConfirmationsReserveOnlyOneInstanceAndPIDReuseCannotProveReadiness() async throws {
        let fixture = try WorkspaceServicesTests.Fixture()
        defer { fixture.cleanUp() }
        let target = try fixture.add("Server")
        let first = Task { try await fixture.commands.startService(target, in: fixture.catalog) }
        let second = Task { try await fixture.commands.startService(target, in: fixture.catalog) }
        let results = await [first.result, second.result]
        #expect(results.compactMap { try? $0.get() }.count == 1)
        let run = try #require(fixture.commands.runs.first)
        let leader = try #require(run.leader)
        var sample = try await fixture.commands.serviceSnapshot()
        #expect(run.ready(in: sample))
        let reused = WorkspaceProcessID(pid: leader.pid, seconds: leader.seconds + 1, microseconds: leader.microseconds)
        sample.processes[reused] = sample.processes.removeValue(forKey: leader)
        #expect(!run.ready(in: sample))
        #expect(fixture.rows(sample).first?.state == .unreadable)
        try await run.stopAndWait()
    }
}
