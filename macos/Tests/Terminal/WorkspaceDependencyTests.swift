import AppKit
import Testing
@testable import Ghostty

struct WorkspaceDependencyTests {
    @Test func forwardReferencesAreValidButCyclesMissingAndDuplicateIDsAreNot() throws {
        var first = WorkspaceTaskDraft(instruction: "first")
        let second = WorkspaceTaskDraft(instruction: "second", prerequisites: [first.id])
        let third = WorkspaceTaskDraft(instruction: "third", prerequisites: [second.id])
        let fourth = WorkspaceTaskDraft(instruction: "fourth", prerequisites: [second.id, third.id])
        let tasks = [fourth, third, first, second]
        try WorkspaceDependencyGraph.validate(tasks)
        #expect(WorkspaceDependencyGraph.excluded(for: second.id, in: tasks) == [second.id, third.id, fourth.id])
        first.prerequisites = [fourth.id]
        for invalid in [[first, second, third, fourth], [third], [second, second]] {
            #expect(throws: WorkspaceDispatchError.invalidDependencies) {
                try WorkspaceDependencyGraph.validate(invalid)
            }
        }
        first.prerequisites = [first.id]
        #expect(throws: WorkspaceDispatchError.invalidDependencies) { try WorkspaceDependencyGraph.validate([first]) }
    }

    @Test func onlyACompletedAndAcceptedTurnReleasesWork() {
        var status = WorkspaceAgentStatus()
        status.apply(.init(.started))
        #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .waiting)
        status.apply(.init(.submitted))
        status.apply(.init(.interrupted))
        #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .waiting)
        status.apply(.init(.submitted))
        status.apply(.init(.turnFailed))
        #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .blocked)
        status.apply(.init(.submitted))
        status.apply(.init(.stopped))
        #expect(WorkspaceDependencyState(status: status, decision: nil) == .review)
        #expect(WorkspaceDependencyState(status: status, decision: .changesRequested) == .blocked)
        #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .accepted)
        status.apply(.init(.ended))
        #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .accepted)
        status.exit(failed: true)
        #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .blocked)
    }

    @Test func aDelayedConversationIDBindsBeforeTheQueueIsFirstInspected() {
        let original = UUID()
        let other = UUID()
        var status = WorkspaceAgentStatus()
        status.apply(.init(.submitted))
        status.apply(.init(.stopped, sessionID: original))
        status.apply(.init(.started, sessionID: other))
        status.apply(.init(.submitted, sessionID: other))
        status.apply(.init(.stopped, sessionID: other))
        #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .blocked)
        status.exit(failed: false)
        #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .blocked)
    }

    @Test func reworkInTheOriginalConversationCanStillReleaseDependencies() {
        let original = UUID()
        var status = WorkspaceAgentStatus(resuming: original)
        for _ in 0..<2 {
            status.apply(.init(.submitted, sessionID: original))
            status.apply(.init(.stopped, sessionID: original))
            #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .accepted)
        }
        let other = UUID()
        status.apply(.init(.started, sessionID: other))
        status.apply(.init(.submitted, sessionID: other))
        status.apply(.init(.stopped, sessionID: other))
        #expect(WorkspaceDependencyState(status: status, decision: .accepted) == .blocked)
    }

    @MainActor
    @Test func aBlockedBranchDoesNotStopAnIndependentBranch() throws {
        let first = WorkspaceTaskDraft(instruction: "first")
        let second = WorkspaceTaskDraft(instruction: "second")
        let parallel = WorkspaceTaskDraft(instruction: "parallel", prerequisites: [first.id])
        let join = WorkspaceTaskDraft(instruction: "join", prerequisites: [first.id, second.id])
        let last = WorkspaceTaskDraft(instruction: "last", prerequisites: [join.id])
        let project = WorkspaceProject(
            id: UUID(), directory: FileManager.default.temporaryDirectory.resolvingSymlinksInPath(), name: "Example"
        )
        let dispatch = try WorkspaceDispatch(
            project: project, groupID: nil, trees: [], drafts: [join, first, parallel, second, last], context: ""
        )
        let batch = WorkspaceDependencyBatch(dispatch: dispatch, opened: [:])
        #expect(batch.pending.recipients.map(\.id) == [join.id, parallel.id, last.id])
        let held = batch.ready([first.id: .accepted, second.id: .blocked])
        #expect(held.recipients.map(\.id) == [parallel.id])
        let released = batch.ready([first.id: .accepted, second.id: .accepted])
        #expect(released.recipients.map(\.id) == [join.id, parallel.id])
    }

    @MainActor
    @Test func newWaveUsesCurrentHeadAndDoesNotDiscloseFileNamesOrCommitMessages() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "initial")
        let first = WorkspaceTaskDraft(instruction: "private instructions")
        let next = WorkspaceTaskDraft(instruction: "Review", prerequisites: [first.id])
        let project = WorkspaceProject(id: UUID(), directory: repo.root, name: "Example")
        let oversized = WorkspaceTaskDraft(instruction: String(repeating: "a", count: 32_768), prerequisites: [first.id])
        #expect(throws: WorkspaceDispatchError.invalidPrompt) {
            try WorkspaceDispatch(project: project, groupID: nil, trees: [], drafts: [first, oversized], context: "")
        }
        var dispatch = try WorkspaceDispatch(
            project: project, groupID: nil, trees: [], drafts: [first, next], context: ""
        )
        try await dispatch.captureBases()
        let root = try #require(dispatch.recipients.first?.root)
        let base = try #require(dispatch.bases[root]).get()
        try repo.git("commit", "--allow-empty", "-m", "private message")
        try repo.write("private file", "private.txt")
        let report = try await WorkspaceAgentReview.read(from: base)
        let result = WorkspaceDependencyResult(task: "Test", review: report)
        let prompt = try WorkspaceDependencyResult.prompt("Review", results: [result])
        let head = try #require(report.head)
        #expect(prompt.contains(head))
        #expect(!prompt.contains("private"))
        #expect(throws: WorkspaceDispatchError.invalidPrompt) {
            try WorkspaceDependencyResult.prompt(String(repeating: "a", count: 32_768), results: [result])
        }

        var wave = dispatch.selecting { !$0.prerequisites.isEmpty }
        try await wave.refreshBases()
        #expect(try wave.bases[root]?.get().commit == report.head)
        try FileManager.default.moveItem(at: repo.root.appendingPathComponent(".git"),
                                         to: repo.folder.appendingPathComponent("old"))
        try repo.git("init", "-b", "main")
        await #expect(throws: WorkspaceGitError.self) { try await wave.refreshBases() }
        #expect(try wave.bases[root]?.get().commit == report.head)
    }

    @MainActor
    @Test func isolatedTasksKeepTheirEdgesAndRejectEditsToDeferredTargets() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        try repo.git("commit", "--allow-empty", "-m", "initial")
        let first = WorkspaceTaskDraft(instruction: "first")
        let next = WorkspaceTaskDraft(instruction: "review", prerequisites: [first.id])
        let dispatch = try WorkspaceDispatch(
            project: catalog.add(repo.root), groupID: nil, trees: [], drafts: [first, next], context: ""
        )
        let isolation = try await WorkspaceIsolation(dispatch: dispatch)
        let ready = try await isolation.provision(dispatch, in: catalog)
        let batch = WorkspaceDependencyBatch(dispatch: ready, opened: [:])
        let task = try #require(batch.pending.recipients.first)
        #expect(task.prerequisites == [first.id])
        let root = try #require(ready.recipients.first?.root.directory)
        try "accepted".write(to: root.appendingPathComponent("work"), atomically: true, encoding: .utf8)
        try await batch.pending.validateLaunch(in: catalog)
        try "unexpected".write(to: task.root.directory.appendingPathComponent("work"), atomically: true, encoding: .utf8)
        await #expect(throws: WorkspaceGitError.self) { try await batch.pending.validateLaunch(in: catalog) }
    }
}
