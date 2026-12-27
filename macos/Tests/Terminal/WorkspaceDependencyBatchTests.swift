import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceDependencyBatchTests {
    final class AgentSurface: Ghostty.SurfaceView {
        var agent: WorkspaceAgentSession?
        override var workspaceAgent: WorkspaceAgentSession? { agent }
    }

    @Test func twoApprovalsAreRequiredAndTheSameReleaseCannotRunTwice() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = try fixture.session()
        let second = try fixture.session()
        let batch = fixture.batch(first, second)
        let visible: Set<UUID> = [first.id, second.id]
        try await fixture.decide(.accepted, on: first)
        #expect(try await batch.prepare(in: visible, catalog: fixture.catalog, decisions: fixture.decisions) == nil)
        try await fixture.decide(.changesRequested, on: second)
        #expect(try await batch.prepare(in: visible, catalog: fixture.catalog, decisions: fixture.decisions) == nil)
        try await fixture.decide(.accepted, on: second)
        #expect(try await batch.prepare(in: [first.id], catalog: fixture.catalog, decisions: fixture.decisions) == nil)
        let release = try #require(try await batch.prepare(in: visible, catalog: fixture.catalog, decisions: fixture.decisions))
        let task = try #require(release.dispatch.recipients.first)
        let assignments = try await batch.assignments(release, in: fixture.catalog, decisions: fixture.decisions)
        let prompt = try #require(assignments.first?.prompt)
        #expect(prompt.contains("Left") && prompt.contains("Right"))
        #expect(!prompt.contains("sensitive"))
        batch.didLaunch(task, on: try fixture.session())
        #expect(batch.pending.recipients.isEmpty)
        await #expect(throws: WorkspaceDispatchError.invalidDependencies) {
            try await batch.assignments(release, in: fixture.catalog, decisions: fixture.decisions)
        }
    }

    @Test func anEditAfterApprovalChecksStopsTheWholeWaveBeforeOpeningAnyTab() async throws {
        let fixture = try Fixture(parallel: true)
        defer { fixture.cleanUp() }
        let first = try fixture.session()
        let second = try fixture.session()
        let batch = fixture.batch(first, second)
        let visible: Set<UUID> = [first.id, second.id]
        try fixture.repo.write("before", "notes")
        try await fixture.decide(.accepted, on: first)
        try await fixture.decide(.accepted, on: second)
        let release = try #require(try await batch.prepare(in: visible, catalog: fixture.catalog, decisions: fixture.decisions))
        try fixture.repo.write("edited", "notes")
        // Do not yield to file notifications. The final Git version must catch the edit.
        await #expect(throws: GitChangeReadError.self) {
            try await batch.assignments(release, in: fixture.catalog, decisions: fixture.decisions)
        }
        #expect(batch.pending.recipients.count == 2)
    }

    @Test func editingTheFirstCheckoutWhileReadingTheSecondInvalidatesTheJoin() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let linked = fixture.repo.folder.appendingPathComponent("right")
        try fixture.repo.git("worktree", "add", "-b", "right", linked.path)
        let identity = try WorkspaceCheckoutIdentity(linked)
        let tree = WorkspaceWorktree(directory: linked, gitDirectory: identity.gitDirectory, identity: identity)
        var right = fixture.right
        right.checkout = linked
        let join = WorkspaceTaskDraft(instruction: "review", prerequisites: [fixture.left.id, right.id])
        let dispatch = try WorkspaceDispatch(
            project: fixture.dispatch.project, groupID: nil, trees: [tree], drafts: [fixture.left, right, join], context: ""
        )
        let first = try fixture.session()
        let second = try fixture.session(tree: tree)
        let batch = WorkspaceDependencyBatch(dispatch: dispatch, opened: [fixture.left.id: first, right.id: second])
        let decisions = WorkspaceAcceptanceStore { agent, revision in
            let result = try await agent.result(for: revision)
            // Hold the second result until a write in the first checkout has completed.
            if agent === second.agent { try fixture.repo.write("during right", "left") }
            return result
        }
        for surface in [first, second] {
            let agent = try #require(surface.agent)
            let item = try await agent.result(for: agent.reviewRevision)
            decisions.set(.accepted, for: agent, item: item)
        }
        let visible: Set<UUID> = [first.id, second.id]
        let release = try #require(try await batch.prepare(in: visible, catalog: fixture.catalog, decisions: decisions))
        await #expect(throws: GitChangeReadError.self) {
            try await batch.assignments(release, in: fixture.catalog, decisions: decisions)
        }
        #expect(batch.pending.recipients.map(\.id) == [join.id])
    }

    @Test func changedGitAndAnUndoneDecisionInvalidateARelease() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = try fixture.session()
        let second = try fixture.session()
        let visible: Set<UUID> = [first.id, second.id]
        let batch = fixture.batch(first, second)
        try await fixture.decide(.accepted, on: first)
        try await fixture.decide(.accepted, on: second)
        let release = try #require(try await batch.prepare(in: visible, catalog: fixture.catalog, decisions: fixture.decisions))
        let agent = try #require(first.agent)
        fixture.decisions.undo(for: agent)
        await #expect(throws: GitChangeReadError.self) {
            try await batch.assignments(release, in: fixture.catalog, decisions: fixture.decisions)
        }
        try await fixture.decide(.accepted, on: first)
        try fixture.repo.write("new", "file")
        await #expect(throws: GitChangeReadError.self) {
            try await batch.prepare(in: visible, catalog: fixture.catalog, decisions: fixture.decisions)
        }
        #expect(fixture.decisions.decision(for: agent) == nil)
    }

    @Test func onlyExplicitReassignmentInTheSameDirectoryCanRecoverFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let failed = try fixture.session(failed: true)
        let second = try fixture.session()
        let replacement = try fixture.session()
        let batch = fixture.batch(failed, second)
        let visible: Set<UUID> = [failed.id, second.id, replacement.id]
        try await fixture.decide(.accepted, on: second)
        try await fixture.decide(.accepted, on: replacement)
        batch.replace(failed.id, with: replacement, in: try WorkspaceFilesRoot(fixture.repo.folder))
        #expect(try await batch.prepare(in: visible, catalog: fixture.catalog, decisions: fixture.decisions) == nil)
        let agent = try #require(failed.agent)
        let item = WorkspaceHandoff.Item(review: nil, revision: agent.reviewRevision)
        let draft = try #require(item.reworkDraft(for: .init(surface: failed, number: 1)))
        #expect(draft.replacingSessionID == failed.id)
        batch.replace(failed.id, with: replacement, in: try #require(draft.workingDirectory))
        let prepared = try #require(try await batch.prepare(in: visible, catalog: fixture.catalog, decisions: fixture.decisions))
        let newer = try fixture.session()
        try await fixture.decide(.accepted, on: newer)
        batch.replace(replacement.id, with: newer, in: try #require(draft.workingDirectory))
        await #expect(throws: GitChangeReadError.self) {
            try await batch.assignments(prepared, in: fixture.catalog, decisions: fixture.decisions)
        }
    }

    @MainActor
    struct Fixture {
        let suite = UUID().uuidString
        let repo: WorkspaceGitChangesTests.Repository
        let catalog: WorkspaceCatalog
        let decisions = WorkspaceAcceptanceStore()
        let left = WorkspaceTaskDraft(name: "Left", instruction: "sensitive left")
        let right = WorkspaceTaskDraft(name: "Right", instruction: "sensitive right")
        let dispatch: WorkspaceDispatch

        init(parallel: Bool = false) throws {
            repo = try WorkspaceGitChangesTests.Repository()
            try repo.git("commit", "--allow-empty", "-m", "base")
            let defaults = try #require(UserDefaults(suiteName: suite))
            catalog = WorkspaceCatalog(defaults: defaults)
            let join = WorkspaceTaskDraft(instruction: "review", prerequisites: [left.id, right.id])
            var drafts = [left, right, join]
            if parallel { drafts.append(.init(instruction: "verify", prerequisites: [left.id, right.id])) }
            dispatch = try WorkspaceDispatch(
                project: catalog.add(repo.root), groupID: nil, trees: [], drafts: drafts, context: ""
            )
        }

        func cleanUp() {
            repo.cleanUp()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        func session(failed: Bool = false, tree: WorkspaceWorktree? = nil) throws -> AgentSurface {
            let app = try #require((NSApp.delegate as? AppDelegate)?.ghostty.app)
            var config = Ghostty.SurfaceConfiguration()
            config.workspaceSession.projectID = dispatch.project.id
            config.workingDirectory = "/dev/null"
            let surface = AgentSurface(app, baseConfig: config)
            config.workspaceProjectDirectory = dispatch.project.directory
            config.workspaceWorktree = tree
            config.workingDirectory = (tree?.directory ?? dispatch.project.directory).path
            let agent = try WorkspaceAgentSession(.codex, surface: surface, config: &config)
            surface.agent = agent
            agent.exit(failed: failed)
            return surface
        }

        func decide(_ decision: WorkspaceAcceptanceDecision, on surface: AgentSurface) async throws {
            let agent = try #require(surface.agent)
            let item = WorkspaceHandoff.Item(review: try await agent.readReview(), revision: agent.reviewRevision)
            decisions.set(decision, for: agent, item: item)
        }

        func batch(_ first: AgentSurface, _ second: AgentSurface) -> WorkspaceDependencyBatch {
            WorkspaceDependencyBatch(dispatch: dispatch, opened: [left.id: first, right.id: second])
        }
    }
}
