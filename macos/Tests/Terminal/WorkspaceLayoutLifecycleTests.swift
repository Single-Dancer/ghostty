import AppKit
import GhosttyKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized)
struct WorkspaceLayoutLifecycleTests {
    private final class Controller: TerminalController {
        let history = ExpiringUndoManager()
        override var undoManager: ExpiringUndoManager? { history }
        override var undoExpiration: Duration { .seconds(30) }
    }

    private func placeholder() -> Ghostty.SurfaceConfiguration {
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null" // Keep every launch pending so no process starts.
        return config
    }

    @Test func restorationRespectsWindowSaveStateOnConfigReload() throws {
        let config = try TemporaryConfig("window-save-state = never")
        #expect(!TerminalController.DerivedConfig(config).saveWindowState)
        try config.reload("window-save-state = always")
        #expect(TerminalController.DerivedConfig(config).saveWindowState)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func retainedClosedTabDoesNotHandleNotificationsAfterTransferOrTabRestoration() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let original = Controller(app, withBaseConfig: placeholder())
        let source = try #require(original.surfaceTree.first)
        let state = try #require(original.undoState)
        let closedWindow = try #require(original.window)
        closedWindow.close()
        try #require(closedWindow.contentView == nil)
        #expect(TerminalController.controller(owning: source) == nil)
        NotificationCenter.default.post(name: .ghosttyCommandPaletteDidToggle, object: source)
        #expect(!original.commandPaletteIsShowing)

        let current = Controller(app, withBaseConfig: placeholder())
        defer { current.window?.close() }
        let target = try #require(current.surfaceTree.first)
        current.surfaceTree = try current.surfaceTree.inserting(view: source, at: target, direction: .right)
        NotificationCenter.default.post(
            name: Ghostty.Notification.ghosttyNewSplit,
            object: source,
            userInfo: [
                "direction": GHOSTTY_SPLIT_DIRECTION_RIGHT,
                Ghostty.Notification.NewSurfaceConfigKey: placeholder()
            ]
        )
        #expect(Array(current.surfaceTree).count == 3)
        #expect(!original.surfaceTree.isSplit)
        #expect(TerminalController.controller(owning: source) === current)

        current.surfaceTree = .init(view: target)
        let restored = TerminalController(app, with: state)
        defer { restored.window?.close() }
        NotificationCenter.default.post(name: .ghosttyCommandPaletteDidToggle, object: source)
        #expect(restored.commandPaletteIsShowing)
        #expect(!original.commandPaletteIsShowing)
        #expect(!current.commandPaletteIsShowing)
    }

    @Test(
        .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate },
        arguments: [true, false]
    )
    func restorationFollowsShellThroughTreeChangesAndUndo(isAgent: Bool) throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var launch = placeholder()
        if isAgent {
            launch.workspaceAgent = .codex
            launch.workspaceResumeID = UUID()
        } else {
            launch.command = "test-custom-command"
        }
        let controller = Controller(app, withBaseConfig: launch)
        let history = controller.history
        history.groupsByEvent = false
        let window = try #require(controller.window)
        defer { window.close() }
        let command = try #require(controller.surfaceTree.first)
        try #require(command.pendingWorkspaceLaunch != nil)
        #expect(!window.isRestorable)
        let archive = try JSONEncoder().encode(command)
        let decoded = try JSONDecoder().decode(Ghostty.SurfaceView.self, from: archive)
        let pending = try #require(decoded.pendingWorkspaceLaunch)
        #expect(pending.command == nil)
        #expect(pending.workspaceAgent == nil)
        #expect(pending.workspaceResumeID == nil)
        #expect(!decoded.hasCustomCommand)

        let shell = Ghostty.SurfaceView(try #require(app.app), baseConfig: placeholder())
        let mixed = try controller.surfaceTree.inserting(view: shell, at: command, direction: .right)
        controller.surfaceTree = mixed
        let saveShell = app.config.windowSaveState != "never"
        #expect(window.isRestorable == saveShell)
        controller.surfaceTree = .init(view: shell)
        #expect(window.isRestorable == saveShell)

        let detached = Controller(app, withSurfaceTree: .init(view: command))
        let detachedWindow = try #require(detached.window)
        #expect(!detachedWindow.isRestorable)
        detachedWindow.close()
        controller.surfaceTree = mixed
        history.beginUndoGrouping()
        controller.replaceSurfaceTree(.init(view: command))
        history.endUndoGrouping()
        #expect(!window.isRestorable)
        history.undo()
        #expect(window.isRestorable == saveShell)
        history.redo()
        #expect(!window.isRestorable)
    }
}
