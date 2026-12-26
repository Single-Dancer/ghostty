import AppKit
import Testing
@testable import Ghostty

extension WorkspaceWorktreeTests {
    @MainActor
    @Test func missingCheckoutSubdirectoryCanBeCorrectedOnlyInsideTheCreatedTree() async throws {
        try await withRecoveryProject { catalog, project, plan in
            let tree = try await plan.create(branch: "audit", sessionDirectory: project.directory)
            var launch = WorkspaceLaunchDirectory()
            launch.use(tree, subdirectory: "excluded")
            #expect(throws: (any Error).self) { try launch.validated(in: project, catalog: catalog) }
            #expect(throws: (any Error).self) {
                try launch.select(project.directory, in: project, catalog: catalog)
            }
            #expect(launch.directory?.lastPathComponent == "excluded")
            let visible = tree.directory.appendingPathComponent("visible")
            try FileManager.default.createDirectory(at: visible, withIntermediateDirectories: false)
            try launch.select(visible, in: project, catalog: catalog)
            #expect(try launch.validated(in: project, catalog: catalog).path == visible.path)
            #expect(launch.worktree == tree)
            try launch.select(tree.directory, in: project, catalog: catalog)
            #expect(try launch.validated(in: project, catalog: catalog).path == tree.directory.path)
        }
    }

    @MainActor
    @Test func relocatedHistoryKeepsItsGroupAndRelativePathAndRejectsOtherCheckouts() async throws {
        try await withRecoveryProject { catalog, project, plan in
            let tree = try await plan.create(branch: "old", sessionDirectory: project.directory)
            let other = try await plan.create(branch: "other", sessionDirectory: project.directory)
            let child = tree.directory.appendingPathComponent("app")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let group = try catalog.saveGroup(in: project.id, name: "Review")
            let id = UUID()
            catalog.recordConversation(id, tool: .codex, title: "Initial", projectID: project.id,
                                       directory: child, groupID: group, worktree: tree)
            let original = try #require(catalog.projects.first?.conversations?.first)
            let moved = project.directory.deletingLastPathComponent().appendingPathComponent("moved")
            try git("worktree", "move", tree.directory.path, moved.path, in: project.directory)
            for invalid in [project.directory, other.directory] {
                await #expect(throws: (any Error).self) {
                    try await catalog.relocateConversation(original, in: project, to: invalid)
                }
            }
            #expect(catalog.projects.first?.conversations?.first == original)
            try git("config", "extensions.worktreeConfig", "true", in: project.directory)
            try git("config", "--worktree", "core.worktree", project.directory.path, in: moved)
            await #expect(throws: WorkspaceGitError.self) {
                try await catalog.relocateConversation(original, in: project, to: moved)
            }
            #expect(catalog.projects.first?.conversations?.first == original)
            try git("config", "--worktree", "--unset", "core.worktree", in: moved)
            catalog.renameConversation(id, tool: .codex, projectID: project.id, to: "Current")
            let updated = try await catalog.relocateConversation(original, in: project, to: moved)
            #expect(updated.groupID == group)
            #expect(updated.name == "Current")
            #expect(updated.updated == original.updated)
            #expect(updated.sessionID == id)
            #expect(try updated.directory(in: project).path == moved.appendingPathComponent("app").path)
            let renamed = moved.appendingPathComponent("renamed")
            try FileManager.default.moveItem(at: moved.appendingPathComponent("app"), to: renamed)
            let relocated = try await catalog.relocateConversation(updated, in: project, to: renamed)
            #expect(try relocated.directory(in: project).path == renamed.path)
            #expect(catalog.projects.first?.conversations?.first == relocated)
            await #expect(throws: WorkspaceLaunchError.directoryChanged) {
                try await catalog.relocateConversation(original, in: project, to: moved)
            }
        }
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func nativeRestoreRejectsGitRedirectedToSharedProject() async throws {
        try await withRecoveryProject { _, project, plan in
            let tree = try await plan.create(branch: "other", sessionDirectory: project.directory)
            try git("config", "extensions.worktreeConfig", "true", in: project.directory)
            try git("config", "--worktree", "core.worktree", project.directory.path, in: tree.directory)
            var config = Ghostty.SurfaceConfiguration()
            config.inheritWorkspaceCheckout(.init(projectID: project.id, projectDirectory: project.directory, worktree: tree))
            config.command = "/usr/bin/true"
            let app = try #require((NSApp?.delegate as? AppDelegate)?.ghostty)
            let view = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
            let owner = BaseTerminalController(app, surfaceTree: .init(view: view))
            for _ in 0..<200 where view.isCheckingWorkspace {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(!view.isCheckingWorkspace)
            #expect(view.workspaceCheckFailure != nil)
            #expect(owner.surfaceTree.first === view)
            #expect(view.surface == nil)
            #expect(view.pendingWorkspaceLaunch?.workspaceWorktree == tree)
        }
    }

    @MainActor
    private func withRecoveryProject(
        _ body: @MainActor (WorkspaceCatalog, WorkspaceProject, WorkspaceRepository) async throws -> Void
    ) async throws {
        try await withRepository { directory in
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let catalog = WorkspaceCatalog(defaults: defaults)
            let project = try catalog.add(directory)
            let snapshot = try await WorkspaceRepository.inspect(directory)
            let plan = try #require(snapshot)
            try await body(catalog, project, plan)
        }
    }
}
