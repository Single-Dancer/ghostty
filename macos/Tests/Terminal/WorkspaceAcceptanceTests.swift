import AppKit
import Testing
@testable import Ghostty

struct WorkspaceAcceptanceVersionTests {
    @Test func movingAnUnstagedSubmoduleHeadInvalidatesReview() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.git("init", "-b", "main", "nested")
        let module = WorkspaceGitChangesTests.Repository(folder: repo.folder, root: repo.root.appendingPathComponent("nested"))
        try module.git("commit", "--allow-empty", "-m", "original")
        let pinned = try #require(try await WorkspaceReviewBase.head(in: module.root))
        try repo.git("update-index", "--add", "--cacheinfo", "160000,\(pinned),nested")
        try repo.git("commit", "-m", "pin")
        let base = try await WorkspaceReviewBase.capture(in: repo.root)
        try module.git("commit", "--allow-empty", "-m", "first")
        let reviewed = try await WorkspaceAgentReview.read(from: base)
        try await reviewed.validate()
        try module.git("commit", "--allow-empty", "-m", "second")
        let current = try await WorkspaceAgentReview.read(from: base)
        #expect(reviewed.version != current.version)
        await #expect(throws: GitChangeReadError.self) { try await reviewed.validate() }
    }

    @Test func sameLineCountsAndUntrackedEditsStillInvalidateReview() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.write("base\n", "file")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        let base = try await WorkspaceReviewBase.capture(in: repo.root)
        try repo.write("left\n", "file")
        let original = try await WorkspaceAgentReview.read(from: base)
        try await original.validate()
        try repo.write("else\n", "file")
        let updated = try await WorkspaceAgentReview.read(from: base)
        #expect(original.working == updated.working)
        await #expect(throws: GitChangeReadError.self) { try await original.validate() }
        try repo.write("first", "notes")
        let untracked = try await WorkspaceAgentReview.read(from: base)
        try repo.write("other", "notes")
        await #expect(throws: GitChangeReadError.self) { try await untracked.validate() }
    }
}

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceAcceptanceTests {
    private final class AgentSurface: Ghostty.SurfaceView {
        var agent: WorkspaceAgentSession?
        override var workspaceAgent: WorkspaceAgentSession? { agent }
    }

    @Test func aReadErrorSuspendsApprovalButOnlyUndoClearsTheHistoricalDecision() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let history = WorkspaceTaskHistory(defaults: defaults, catalog: catalog)
        let decisions = WorkspaceAcceptanceStore(history: history)
        let (session, agent) = try makeSession(catalog.add(repo.root))
        defer { withExtendedLifetime(session) {} }
        agent.exit(failed: false)
        let item = try await decisions.read(for: agent, revision: agent.reviewRevision)
        let snapshot = try #require(history.records.first?.changes)
        #expect(history.records.first?.decision == nil)
        decisions.set(.accepted, for: agent, item: item)
        let git = repo.root.appendingPathComponent(".git")
        let moved = repo.folder.appendingPathComponent("backup")
        try FileManager.default.moveItem(at: git, to: moved)
        await #expect(throws: (any Error).self) {
            try await decisions.read(for: agent, revision: agent.reviewRevision)
        }
        #expect(decisions.decision(for: agent) == nil)
        #expect(history.records.first?.decision == .accepted)
        #expect(history.records.first?.changes == snapshot)
        try FileManager.default.moveItem(at: moved, to: git)
        try repo.write("new", "newer")
        let refreshed = try await decisions.read(for: agent, revision: agent.reviewRevision)
        #expect(history.records.first?.changes == snapshot)
        decisions.set(.accepted, for: agent, item: refreshed)
        decisions.undo(for: agent)
        #expect(history.records.first?.decision == nil)
        #expect(history.records.first?.changes?.paths == ["newer"])
    }

    @Test func failedReviewCannotAuthorizeActionsInAReplacementRepository() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo.root)
        let commands = WorkspaceCommandsStore(defaults: defaults)
        let test = WorkspaceCommand(name: "Check", text: "exit 0", kind: .test)
        try commands.change(projectID: project.id, from: nil, to: test)
        let (session, agent) = try makeSession(project)
        _ = try await agent.reviewBase.value
        try FileManager.default.moveItem(at: repo.root.appendingPathComponent(".git"),
                                         to: repo.folder.appendingPathComponent("previous"))
        let item = WorkspaceHandoff.Item(review: nil, revision: agent.reviewRevision)
        await #expect(throws: WorkspaceGitError.self) { try await agent.reviewIfRepository() }
        await #expect(throws: (any Error).self) { try await item.validate(for: session, in: catalog) }
        try repo.git("init", "-b", "main")
        await #expect(throws: WorkspaceGitError.self) { try await agent.reviewIfRepository() }
        await #expect(throws: (any Error).self) { try await item.validate(for: session, in: catalog) }
        await #expect(throws: (any Error).self) {
            try await item.run(test, for: session, in: catalog, commands: commands)
        }
        #expect(commands.runs.isEmpty)
    }

    @Test func plainDirectoriesRemainReviewableUntilGitIsInitialized() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        try FileManager.default.moveItem(at: repo.root.appendingPathComponent(".git"),
                                         to: repo.folder.appendingPathComponent("previous"))
        let project = try catalog.add(repo.root)
        let (session, agent) = try makeSession(project)
        #expect(try await agent.reviewIfRepository() == nil)
        let item = WorkspaceHandoff.Item(review: nil, revision: agent.reviewRevision)
        try await item.validate(for: session, in: catalog)
        try repo.git("init", "-b", "main")
        await #expect(throws: (any Error).self) { try await item.validate(for: session, in: catalog) }
    }

    @Test func decisionsFollowTheSessionAndReviewedRevision() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let project = WorkspaceProject(id: UUID(), directory: repo.root, name: "App")
        let (session, agent) = try makeSession(project)
        let (_, other) = try makeSession(project)
        let review = try await agent.readReview()
        let item = WorkspaceHandoff.Item(review: review, revision: agent.reviewRevision)
        let decisions = WorkspaceAcceptanceStore()
        decisions.set(.changesRequested, for: agent, item: item)
        #expect(decisions.decision(for: agent) == .changesRequested)
        #expect(decisions.decision(for: other) == nil)
        decisions.undo(for: agent)
        #expect(decisions.decision(for: agent) == nil)
        decisions.set(.accepted, for: agent, item: item)
        let head = try #require(review.head)
        #expect(decisions.accepted(for: agent, head: head, branch: review.branch))
        #expect(!decisions.accepted(for: agent, head: head, branch: "other"))
        #expect(!decisions.accepted(for: agent, head: "other", branch: review.branch))
        agent.exit(failed: false)
        #expect(decisions.decision(for: agent) == nil)
        decisions.set(.accepted, for: agent, item: item)
        #expect(decisions.decision(for: agent) == nil)
        #expect(item.summary(for: session) == nil)
        let current = WorkspaceHandoff.Item(review: review, revision: agent.reviewRevision)
        decisions.set(.accepted, for: agent, item: current)
        try repo.write("note", "untracked")
        let dirty = try await agent.readReview()
        let latest = WorkspaceHandoff.Item(review: dirty, revision: agent.reviewRevision)
        decisions.reconcile(latest, for: agent)
        #expect(decisions.decision(for: agent) == nil)
        decisions.set(.accepted, for: agent, item: latest)
        #expect(decisions.decision(for: agent) == .accepted)
        #expect(!decisions.accepted(for: agent, head: head, branch: review.branch))
    }

    @Test func testsRunOnlyForTheReviewedSessionAndNeverTransferAcrossTurns() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            repo.cleanUp()
            defaults.removePersistentDomain(forName: suite)
        }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo.root)
        let commands = WorkspaceCommandsStore(defaults: defaults)
        let test = WorkspaceCommand(name: "Check", text: "exit 0", kind: .test)
        try commands.change(projectID: project.id, from: nil, to: test)
        let (session, agent) = try makeSession(project)
        let (_, other) = try makeSession(project)
        let review = try await agent.readReview()
        let item = WorkspaceHandoff.Item(review: review, revision: agent.reviewRevision)
        try commands.run(test, projectID: project.id, root: agent.launchRoot)
        try await finish(commands)
        #expect(item.test(for: agent, in: commands)?.scope == .directory)
        try await item.run(test, for: session, in: catalog, commands: commands)
        try await finish(commands)
        let head = try #require(review.head)
        #expect(item.test(for: agent, in: commands)?.scope == .commit(head))
        #expect(item.test(for: other, in: commands)?.scope == .directory)
        let selection = WorkspaceHandoff.Selection(sessions: [session], items: [session.id: item])
        let handoff = try await selection.prepare(in: catalog)
        #expect(handoff.initialDraft == nil)
        #expect(handoff.context.contains(head))
        try repo.write("later", "note")
        await #expect(throws: GitChangeReadError.self) { try await selection.prepare(in: catalog) }
        await #expect(throws: GitChangeReadError.self) {
            try await item.run(test, for: session, in: catalog, commands: commands)
        }
        let edited = try await agent.readReview()
        let updated = WorkspaceHandoff.Item(review: edited, revision: agent.reviewRevision)
        #expect(updated.test(for: agent, in: commands)?.scope == .directory)
        try await updated.run(test, for: session, in: catalog, commands: commands)
        try await finish(commands)
        #expect(updated.test(for: agent, in: commands)?.scope == .task)
        agent.exit(failed: false)
        #expect(updated.test(for: agent, in: commands) == nil)
        let latest = WorkspaceHandoff.Item(review: edited, revision: agent.reviewRevision)
        #expect(latest.test(for: agent, in: commands)?.scope == .directory)
        try catalog.relocate(project.id, to: repo.folder)
        await #expect(throws: WorkspaceLaunchError.self) {
            try await latest.run(test, for: session, in: catalog, commands: commands)
        }
        #expect(commands.runs.count == 3)
    }

    @Test(arguments: [false, true])
    func reworkKeepsTheOriginalWorkingDirectory(linked: Bool) async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo.root)
        try repo.git("commit", "--allow-empty", "-m", "base")
        let checkout = try #require(try await WorkspaceRepository.inspect(project.directory))
        var trees = [WorkspaceWorktree]()
        if linked { trees.append(try await checkout.create(branch: "task", sessionDirectory: project.directory)) }
        let directory = (trees.first?.directory ?? repo.root).appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let (session, agent) = try makeSession(project, worktree: trees.first, directory: directory)
        agent.exit(failed: false)
        let review = try await agent.readReview()
        let item = WorkspaceHandoff.Item(review: review, revision: agent.reviewRevision)
        var draft = try #require(item.reworkDraft(for: session))
        #expect(draft.instruction.isEmpty)
        draft.instruction = "fix"
        let dispatch = try WorkspaceDispatch(project: project, groupID: nil, trees: trees, drafts: [draft], context: "")
        let task = try #require(dispatch.recipients.first)
        #expect(task.root.directory.path == directory.path)
        try dispatch.check(in: catalog)
        let assignment = WorkspaceAssignment(task.prompt, root: task.root)
        let (_, replacement) = try makeSession(
            project, worktree: task.tree, directory: task.root.directory, assignment: assignment
        )
        #expect(replacement.launchDirectory == agent.launchDirectory)
        #expect(replacement.launchRoot == agent.launchRoot)
        #expect(assignment.take() == nil)
        try FileManager.default.moveItem(at: directory, to: repo.folder.appendingPathComponent("moved"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(!agent.hasOriginalRoot)
        #expect(throws: (any Error).self) { try dispatch.check(in: catalog) }
    }

    @Test func reworkPreservesTheToolAndWorktreeWithoutReplayingInstructions() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            repo.cleanUp()
            defaults.removePersistentDomain(forName: suite)
        }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let linked = repo.folder.appendingPathComponent("task")
        try repo.git("worktree", "add", "-b", "task", linked.path)
        let identity = try WorkspaceCheckoutIdentity(linked)
        let tree = WorkspaceWorktree(directory: linked, gitDirectory: identity.gitDirectory, identity: identity)
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo.root)
        let (session, agent) = try makeSession(project, tool: .claude, worktree: tree)
        let review = try await agent.readReview()
        let original = WorkspaceHandoff.Item(review: review, revision: agent.reviewRevision)
        #expect(original.reworkDraft(for: session) == nil)
        agent.exit(failed: false)
        #expect(original.reworkDraft(for: session) == nil)
        let current = WorkspaceHandoff.Item(review: review, revision: agent.reviewRevision)
        let request = WorkspaceHandoff.Selection(sessions: [session], items: [session.id: current], reassign: true)
        let handoff = try await request.prepare(in: catalog)
        let draft = try #require(handoff.initialDraft)
        #expect(draft.tool == .claude)
        #expect(draft.checkout == linked)
        #expect(draft.instruction.isEmpty)
    }

    private func finish(_ commands: WorkspaceCommandsStore) async throws {
        let run = try #require(commands.runs.first)
        for _ in 0..<150 where run.state.active { try await Task.sleep(for: .milliseconds(20)) }
        try #require(run.state == .exited(0))
    }

    private func makeSession(
        _ project: WorkspaceProject, tool: WorkspaceAgent = .codex, worktree: WorkspaceWorktree? = nil,
        directory: URL? = nil, assignment: WorkspaceAssignment? = nil
    ) throws -> (WorkspaceOverview.Session, WorkspaceAgentSession) {
        let app = try #require((NSApp.delegate as? AppDelegate)?.ghostty.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = project.id
        config.workingDirectory = "/dev/null"
        let surface = AgentSurface(app, baseConfig: config)
        config.workingDirectory = (directory ?? worktree?.directory ?? project.directory).path
        config.workspaceWorktree = worktree
        config.workspaceProjectDirectory = project.directory
        config.workspaceAssignment = assignment
        let agent = try WorkspaceAgentSession(tool, surface: surface, config: &config)
        surface.agent = agent
        return (.init(surface: surface, number: 1), agent)
    }
}
