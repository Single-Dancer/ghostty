import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceHandoffTests {
    private final class AgentSurface: Ghostty.SurfaceView {
        var agent: WorkspaceAgentSession?
        override var workspaceAgent: WorkspaceAgentSession? { agent }
    }

    @Test func handoffUsesCurrentStatusAndRejectsRelocatedProject() throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo.root)
        let (session, agent) = try makeSession(in: project)
        let item = WorkspaceHandoff.Item(review: nil, revision: agent.reviewRevision)
        #expect(WorkspaceHandoff.project(for: [session], in: catalog) == project)
        agent.exit(failed: true)
        let summary = try #require(item.summary(for: session))
        #expect(summary.contains(WorkspaceAgentStatus.Phase.failed.title))
        #expect(!summary.contains(project.directory.path))
        try catalog.relocate(project.id, to: repo.folder)
        #expect(WorkspaceHandoff.project(for: [session], in: catalog) == nil)
    }

    @Test func replacementDirectoryCannotSupplyTestsOrReceiveAHandoff() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo.root)
        let (session, agent) = try makeSession(in: project)
        let review = try await agent.readReview()
        let cached = WorkspaceHandoff.Item(review: review, revision: agent.reviewRevision)
        #expect(WorkspaceHandoff.project(for: [session], in: catalog) == project)

        try FileManager.default.moveItem(at: repo.root, to: repo.folder.appendingPathComponent("previous"))
        try FileManager.default.createDirectory(at: repo.root, withIntermediateDirectories: true)
        try repo.git("init", "-b", "main")
        let commands = WorkspaceCommandsStore(defaults: defaults)
        let check = WorkspaceCommand(name: "Test B", text: "/usr/bin/true", kind: .test)
        try commands.change(projectID: project.id, from: nil, to: check)
        let run = try commands.run(check, projectID: project.id, root: WorkspaceFilesRoot(project.directory))
        for _ in 0..<100 where run.state.active { try await Task.sleep(for: .milliseconds(20)) }
        #expect(run.state == .exited(0))
        #expect(commands.latestTest(projectID: project.id, directory: project.directory)?.name == check.name)
        for item in [cached, WorkspaceHandoff.Item(review: nil, revision: agent.reviewRevision)] {
            #expect(item.test(for: agent, in: commands) == nil)
            #expect(item.summary(for: session) == nil)
        }
        #expect(WorkspaceHandoff.project(for: [session], in: catalog) == nil)
    }

    @Test func reviewCanRecoverWithoutInventingALaunchRevision() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try FileManager.default.moveItem(at: repo.root.appendingPathComponent(".git"),
                                         to: repo.folder.appendingPathComponent("previous"))
        let project = WorkspaceProject(id: UUID(), directory: repo.root, name: "Plain")
        let (session, agent) = try makeSession(in: project)
        await #expect(throws: WorkspaceGitError.self) { try await agent.reviewBase.value }
        try repo.git("init", "-b", "main")
        try repo.write("base\n", "file")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "unknown baseline")
        try repo.write("edit\n", "file")
        let result = try await agent.readReview()
        #expect(result.working.paths == ["file"])
        let notice = try #require(result.historyNotice)
        #expect(result.committed == nil)
        #expect(result.commits.isEmpty)
        #expect(result.comparison == nil)
        let summary = try #require(WorkspaceHandoff.Item(review: result, revision: agent.reviewRevision).summary(for: session))
        #expect(summary.contains(notice))
        #expect(!summary.contains("unknown baseline"))
        try FileManager.default.moveItem(at: repo.root.appendingPathComponent(".git"),
                                         to: repo.folder.appendingPathComponent("recovered"))
        try repo.git("init", "-b", "main")
        await #expect(throws: WorkspaceGitError.self) { try await agent.readReview() }
    }

    @Test func linkedSessionCannotHandOffToAReplacementMainProject() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo.root)
        try repo.git("commit", "--allow-empty", "-m", "base")
        let linked = repo.folder.appendingPathComponent("linked")
        try repo.git("worktree", "add", "-b", "linked", linked.path)
        let identity = try WorkspaceCheckoutIdentity(linked)
        let tree = WorkspaceWorktree(directory: linked, gitDirectory: identity.gitDirectory, identity: identity)
        let (session, agent) = try makeSession(in: project, worktree: tree)
        let item = try await WorkspaceHandoff.Item(review: agent.readReview(), revision: agent.reviewRevision)
        #expect(WorkspaceHandoff.project(for: [session], in: catalog) == project)
        #expect(item.summary(for: session) != nil)

        try FileManager.default.moveItem(at: repo.root, to: repo.folder.appendingPathComponent("previous"))
        try FileManager.default.createDirectory(at: repo.root, withIntermediateDirectories: true)
        try repo.git("init", "-b", "main")
        #expect(WorkspaceHandoff.project(for: [session], in: catalog) == nil)
        #expect(item.summary(for: session) == nil)
    }

    @Test func finishedAgentCannotHandOffItsOldGitReport() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "start")
        let project = WorkspaceProject(id: UUID(), directory: repo.root, name: "App")
        let (session, agent) = try makeSession(in: project)
        let first = try await agent.readReview()
        let stale = WorkspaceHandoff.Item(review: first, revision: agent.reviewRevision)
        #expect(stale.summary(for: session) != nil)
        try repo.git("commit", "--allow-empty", "-m", "finished work")
        agent.exit(failed: false)
        #expect(stale.revision != agent.reviewRevision)
        #expect(stale.summary(for: session) == nil)
        let current = try await agent.readReview()
        let fresh = WorkspaceHandoff.Item(review: current, revision: agent.reviewRevision)
        #expect(fresh.summary(for: session)?.contains("finished work") == true)
    }

    private func makeSession(
        in project: WorkspaceProject, worktree: WorkspaceWorktree? = nil
    ) throws -> (WorkspaceOverview.Session, WorkspaceAgentSession) {
        let app = try #require((NSApp.delegate as? AppDelegate)?.ghostty.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = project.id
        config.workingDirectory = "/dev/null" // Never run a CLI.
        let surface = AgentSurface(app, baseConfig: config)
        config.workingDirectory = (worktree?.directory ?? project.directory).path
        config.workspaceWorktree = worktree
        config.workspaceProjectDirectory = project.directory
        let agent = try WorkspaceAgentSession(.codex, surface: surface, config: &config)
        surface.agent = agent
        return (.init(surface: surface, number: 1), agent)
    }
}
