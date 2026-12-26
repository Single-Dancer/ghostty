import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceGroupHistoryTests {
    // A missing directory keeps the host from starting a child process. Attach
    // an agent to exercise the registry's live branch without running a CLI.
    private final class AgentSurface: Ghostty.SurfaceView {
        var agent: WorkspaceAgentSession?
        override var workspaceAgent: WorkspaceAgentSession? { agent }
        override var pendingWorkspaceLaunch: Ghostty.SurfaceConfiguration? {
            agent == nil ? super.pendingWorkspaceLaunch : nil
        }
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func onlyAnUnclaimedConversationAcceptsMovesFromAnExitedSurface() throws {
        let app = try #require((NSApp?.delegate as? AppDelegate)?.ghostty.app)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let first = try catalog.saveGroup(in: project.id, name: "第一组")
        let second = try catalog.saveGroup(in: project.id, name: "第二组")
        let id = UUID()
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession = WorkspaceSession(projectID: project.id, groupID: first)
        config.workingDirectory = "/dev/null"
        let old = AgentSurface(app, baseConfig: config)
        config.workspaceResumeID = id
        config.workingDirectory = project.directory.path
        let previous = try WorkspaceAgentSession(.codex, surface: old, config: &config)
        old.agent = previous
        previous.exit(failed: false)
        catalog.recordConversation(id, tool: .codex, title: nil, projectID: project.id,
                                   directory: project.directory, groupID: second)
        old.workspaceSession.groupID = nil

        config.workspaceAgent = .codex
        config.workspaceSession.groupID = second
        config.workingDirectory = "/dev/null"
        let owner = AgentSurface(app, baseConfig: config)
        let registry = WorkspaceConversationRegistry.shared
        #expect(owner.pendingWorkspaceLaunch != nil)
        #expect(registry.surface(for: .codex, sessionID: id) === owner)
        old.updateLaunchGroup(in: catalog)
        #expect(catalog.projects.first?.conversations?.first?.groupID == second)
        config.workingDirectory = project.directory.path
        owner.agent = try WorkspaceAgentSession(.codex, surface: owner, config: &config)
        #expect(owner.pendingWorkspaceLaunch == nil)
        #expect(registry.surface(for: .codex, sessionID: id) === owner)
        old.updateLaunchGroup(in: catalog)
        config.workingDirectory = "/dev/null"
        let blocked = Ghostty.SurfaceView(app, baseConfig: config)
        #expect(blocked.pendingWorkspaceLaunch?.workspaceResumeID == id)
        blocked.workspaceSession.groupID = first
        blocked.updateLaunchGroup(in: catalog)
        #expect(blocked.pendingWorkspaceLaunch?.workspaceSession.groupID == first)
        #expect(catalog.projects.first?.conversations?.first?.groupID == second)
        owner.agent?.exit(failed: false)
        #expect(registry.surface(for: .codex, sessionID: id) == nil)
        old.updateLaunchGroup(in: catalog)
        #expect(catalog.projects.first?.conversations?.first?.groupID == nil)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func crossProjectEventsRetainOnlyTheLastValidLaunchGroup() throws {
        let app = try #require((NSApp?.delegate as? AppDelegate)?.ghostty.app)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let first = try catalog.saveGroup(in: project.id, name: "第一组")
        let second = try catalog.saveGroup(in: project.id, name: "第二组")
        let id = UUID()
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession = WorkspaceSession(projectID: project.id, groupID: first)
        config.workingDirectory = "/dev/null"
        let surface = AgentSurface(app, baseConfig: config)
        config.workspaceResumeID = id
        config.workingDirectory = project.directory.path
        let agent = try WorkspaceAgentSession(.codex, surface: surface, config: &config)
        surface.agent = agent
        func record() {
            catalog.recordConversation(id, tool: .codex, title: nil, projectID: project.id,
                                       directory: project.directory, groupID: agent.launchGroupID)
        }
        record()
        surface.workspaceSession.groupID = second
        surface.updateLaunchGroup(in: catalog)
        surface.workspaceSession = WorkspaceSession(projectID: UUID(), groupID: UUID())
        surface.updateLaunchGroup(in: catalog)
        #expect(catalog.projects.first?.conversations?.first?.groupID == second)
        record()
        #expect(catalog.projects.first?.conversations?.first?.groupID == second)
        #expect(surface.launchGroupID(in: catalog.projects[0]) == second)
        catalog.dissolveGroup(in: project.id, groupID: second)
        #expect(surface.launchGroupID(in: catalog.projects[0]) == nil)
        record()
        #expect(catalog.projects.first?.conversations?.first?.groupID == nil)
    }

    @Test(
        .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate },
        arguments: [true, false]
    )
    func regroupingAPendingLaunchSurvivesProjectMoves(resuming: Bool) throws {
        let app = try #require((NSApp?.delegate as? AppDelegate)?.ghostty.app)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let first = try catalog.saveGroup(in: project.id, name: "第一组")
        let second = try catalog.saveGroup(in: project.id, name: "第二组")
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceAgent = .codex
        config.workspaceSession = WorkspaceSession(projectID: project.id, groupID: first)
        config.workingDirectory = "/dev/null"
        if resuming {
            let id = UUID()
            config.workspaceResumeID = id
            catalog.recordConversation(id, tool: .codex, title: nil, projectID: project.id,
                                       directory: project.directory, groupID: first)
        }
        let pending = Ghostty.SurfaceView(app, baseConfig: config)
        #expect(pending.workspaceAgent == nil)
        pending.workspaceSession.groupID = second
        pending.updateLaunchGroup(in: catalog)
        pending.workspaceSession = WorkspaceSession(projectID: UUID(), groupID: UUID())
        pending.updateLaunchGroup(in: catalog)
        var restart = try #require(pending.pendingWorkspaceLaunch)
        #expect(restart.workspaceSession.projectID == project.id)
        #expect(restart.workspaceSession.groupID == second)
        #expect(catalog.projects.first?.conversations?.first?.groupID == (resuming ? second : nil))
        #expect(pending.launchGroupID(in: catalog.projects[0]) == second)
        restart.workingDirectory = project.directory.path
        let agent = try WorkspaceAgentSession(.codex, surface: pending, config: &restart)
        #expect(agent.launchGroupID == second)
        catalog.dissolveGroup(in: project.id, groupID: second)
        #expect(pending.launchGroupID(in: catalog.projects[0]) == nil)
    }
}
