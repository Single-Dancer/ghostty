import AppKit
import GhosttyKit
import Testing
@testable import Ghostty

extension WorkspaceWorktreeTests {
    @MainActor
    private func withWorkspaceShell(
        _ body: @MainActor (WorkspaceCatalog, WorkspaceProject, WorkspaceWorktree, Ghostty.SurfaceConfiguration) throws -> Void
    ) async throws {
        try await withRepository { directory in
            let snapshot = try await WorkspaceRepository.inspect(directory)
            let plan = try #require(snapshot)
            let tree = try await plan.create(branch: "shell", sessionDirectory: directory)
            try await MainActor.run {
                let suite = UUID().uuidString
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let catalog = WorkspaceCatalog(defaults: defaults)
                let project = try catalog.add(directory)
                var config = Ghostty.SurfaceConfiguration()
                config.workspaceSession = WorkspaceSession(projectID: project.id, groupID: UUID())
                config.workspaceProjectDirectory = project.directory
                config.workspaceWorktree = tree
                config.workingDirectory = tree.directory.path
                try config.prepareWorkspaceDirectory(in: catalog)
                try body(catalog, project, tree, config)
            }
        }
    }

    @MainActor
    @Test func nativeSplitWithoutCWDUsesCheckoutAndRespectsExplicitPanelTargets() async throws {
        try await withWorkspaceShell { catalog, project, tree, config in
            var split = Ghostty.SurfaceConfiguration()
            split.inheritSplitWorkspace(config.workspaceSession, checkout: config.workspaceCheckout)
            try split.prepareWorkspaceDirectory(in: catalog)
            #expect(split.workspaceSession == config.workspaceSession)
            #expect(split.workspaceWorktree == tree)
            #expect(split.workingDirectory == tree.directory.path)

            var explicit = Ghostty.SurfaceConfiguration()
            explicit.workspaceSession.projectID = project.id
            explicit.workingDirectory = project.directory.path
            explicit.inheritSplitWorkspace(config.workspaceSession, checkout: config.workspaceCheckout)
            try explicit.prepareWorkspaceDirectory(in: catalog)
            #expect(explicit.workspaceWorktree == nil)
            #expect(explicit.workingDirectory == project.directory.path)
        }
    }

    @MainActor
    @Test func nativeTabsAndWindowsKeepTheSourceCheckoutEvenWithoutCWD() async throws {
        try await withWorkspaceShell { catalog, project, tree, config in
            var candidates: [Ghostty.SurfaceConfiguration] = []
            for context in [GHOSTTY_SURFACE_CONTEXT_TAB, GHOSTTY_SURFACE_CONTEXT_WINDOW] {
                var native = ghostty_surface_config_s()
                native.context = context
                let plain = Ghostty.App.inheritedSurfaceConfiguration(native, checkout: nil)
                #expect(plain.workingDirectory == nil)
                #expect(plain.workspaceCheckout == nil)
                var child = Ghostty.App.inheritedSurfaceConfiguration(native, checkout: config.workspaceCheckout)
                if context == GHOSTTY_SURFACE_CONTEXT_TAB { child.workspaceSession.projectID = project.id }
                try child.prepareWorkspaceDirectory(in: catalog)
                #expect(child.workspaceCheckout == config.workspaceCheckout)
                #expect(child.workingDirectory == tree.directory.path)
                candidates.append(child)
            }
            let moved = tree.directory.deletingLastPathComponent().appendingPathComponent("moved")
            try FileManager.default.moveItem(at: tree.directory, to: moved)
            try FileManager.default.createSymbolicLink(at: tree.directory, withDestinationURL: project.directory)
            for var candidate in candidates {
                candidate.workingDirectory = tree.directory.path
                #expect(throws: (any Error).self) { try candidate.prepareWorkspaceDirectory(in: catalog) }
            }
        }
    }

    @MainActor
    @Test func nativeShellRestorationAndSplitRejectRedirectedCheckout() async throws {
        try await withWorkspaceShell { catalog, project, tree, config in
            var restored = Ghostty.SurfaceConfiguration()
            restored.workspaceSession = try JSONDecoder().decode(
                WorkspaceSession.self, from: JSONEncoder().encode(config.workspaceSession)
            )
            restored.workingDirectory = config.workingDirectory
            restored.inheritWorkspaceCheckout(try JSONDecoder().decode(
                WorkspaceCheckout.self, from: JSONEncoder().encode(config.workspaceCheckout)
            ))
            var split = Ghostty.SurfaceConfiguration()
            split.workingDirectory = config.workingDirectory
            split.inheritSplitWorkspace(config.workspaceSession, checkout: config.workspaceCheckout)
            let moved = tree.directory.deletingLastPathComponent().appendingPathComponent("moved")
            try FileManager.default.moveItem(at: tree.directory, to: moved)
            try FileManager.default.createSymbolicLink(at: tree.directory, withDestinationURL: project.directory)
            for var candidate in [restored, split] {
                #expect(throws: (any Error).self) { try candidate.prepareWorkspaceDirectory(in: catalog) }
                #expect(candidate.workingDirectory == tree.directory.path)
            }
        }
    }

    @MainActor
    @Test func shellChangingDirectoriesOrSidebarProjectsKeepsItsLaunchCheckout() async throws {
        try await withWorkspaceShell { catalog, project, tree, config in
            let child = tree.directory.appendingPathComponent("child")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let regrouped = WorkspaceSession(projectID: UUID(), groupID: UUID())
            catalog.remove(project.id)
            for directory in [child, project.directory] {
                var split = Ghostty.SurfaceConfiguration()
                split.workingDirectory = directory.path
                split.inheritSplitWorkspace(regrouped, checkout: config.workspaceCheckout)
                try split.prepareWorkspaceDirectory(in: catalog)
                #expect(split.workspaceSession == regrouped)
                #expect(split.workspaceCheckout == config.workspaceCheckout)
                #expect(split.workingDirectory == directory.path)

                var unassigned = Ghostty.SurfaceConfiguration()
                unassigned.inheritSplitWorkspace(WorkspaceSession(), checkout: split.workspaceCheckout)
                try unassigned.prepareWorkspaceDirectory(in: catalog)
                #expect(unassigned.workspaceSession.projectID == nil)
                #expect(unassigned.workingDirectory == tree.directory.path)
            }

            var restored = Ghostty.SurfaceConfiguration()
            restored.workingDirectory = child.path
            restored.inheritWorkspaceCheckout(config.workspaceCheckout)
            try FileManager.default.moveItem(at: child, to: tree.directory.appendingPathComponent("renamed"))
            try FileManager.default.createSymbolicLink(at: child, withDestinationURL: project.directory)
            #expect(throws: (any Error).self) { try restored.prepareWorkspaceDirectory(in: catalog) }
        }
    }

    @MainActor
    @Test func inheritedShellAcceptsPhysicalPWDAndNeverReusesRejectedSelections() async throws {
        try await withWorkspaceShell { catalog, project, tree, config in
            let physical = try #require(realpath(tree.directory.path, nil))
            defer { free(physical) }
            var split = Ghostty.SurfaceConfiguration()
            split.workingDirectory = String(cString: physical)
            split.inheritSplitWorkspace(config.workspaceSession, checkout: config.workspaceCheckout)
            try split.prepareWorkspaceDirectory(in: catalog)
            #expect(split.workingDirectory == tree.directory.path)
            #expect(throws: (any Error).self) {
                try split.prepareWorkspaceDirectory(in: catalog, selection: project.directory)
            }
            try split.prepareWorkspaceDirectory(in: catalog)
            #expect(split.workingDirectory == tree.directory.path)
        }
    }

    @MainActor
    @Test func nativeRecoveryAcceptsOnlyTheOriginalWorktreeAfterMoving() async throws {
        try await withWorkspaceShell { catalog, project, tree, config in
            let moved = project.directory.deletingLastPathComponent().appendingPathComponent("moved")
            let child = moved.appendingPathComponent("renamed")
            try git("worktree", "move", tree.directory.path, moved.path, in: project.directory)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let other = moved.deletingLastPathComponent().appendingPathComponent("other")
            try git("worktree", "add", "-b", "other", other.path, in: project.directory)
            for selection in [nil, project.directory, other] {
                var retry = config
                #expect(throws: (any Error).self) {
                    try retry.prepareWorkspaceDirectory(in: catalog, selection: selection)
                }
            }
            for selection in [moved, child] {
                var retry = config
                try retry.prepareWorkspaceDirectory(in: catalog, selection: selection)
                #expect(retry.workingDirectory == selection.path)
                #expect(retry.workspaceWorktree?.directory.path == moved.path)
                try retry.prepareWorkspaceDirectory(in: catalog)
            }
        }
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func nativeRestorationAndSplittingPreservePendingCheckoutWithoutReplayingCommands() async throws {
        try await withWorkspaceShell { _, project, tree, config in
            let app = try #require(NSApp.delegate as? AppDelegate).ghostty
            var launch = config
            launch.workingDirectory = tree.directory.appendingPathComponent("missing").path
            launch.workspaceAgent = .codex
            launch.workspaceResumeID = UUID()
            launch.command = "false"
            let original = Ghostty.SurfaceView(try #require(app.app), baseConfig: launch)
            try #require(original.surface == nil)
            original.workspaceSession = WorkspaceSession(projectID: UUID(), groupID: UUID())
            try git("worktree", "remove", tree.directory.path, in: project.directory)
            let saved = try JSONEncoder().encode(original)
            let restored = try JSONDecoder().decode(Ghostty.SurfaceView.self, from: saved)
            let controller = BaseTerminalController(app, surfaceTree: .init(view: restored))
            let split = try #require(controller.newSplit(at: restored, direction: .right))
            for surface in [restored, split] {
                #expect(surface.surface == nil)
                #expect(surface.workspaceSession == original.workspaceSession)
                let pending = try #require(surface.pendingWorkspaceLaunch)
                #expect(pending.workspaceWorktree == tree)
                #expect(pending.workspaceProjectDirectory == project.directory)
                #expect(pending.workspaceAgent == nil)
                #expect(pending.workspaceResumeID == nil)
                #expect(pending.command == nil)
            }
            #expect(restored.pwd == launch.workingDirectory)
            #expect(split.pwd == tree.directory.path)
        }
    }
}
