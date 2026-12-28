import AppKit
import SwiftUI
import Testing
@testable import Ghostty

struct WorkspaceSessionContextTests {
    private final class PaletteWindow: TerminalWindow {
        override var isKeyWindow: Bool { true }
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func paletteGitCommandsRequireTheSameReadyFocusedDirectory() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null"
        config.command = "/usr/bin/true"
        config.waitAfterCommand = true
        let surface = Ghostty.SurfaceView(handle, baseConfig: config)
        let controller = TerminalController(app, withSurfaceTree: .init(view: surface))
        // Exercise the real preview guards without taking focus from another test.
        let window = PaletteWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 560),
                                   styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.window = window
        defer {
            controller.closeGitPreview(restoreFocus: false)
            window.close()
        }
        window.contentView = TerminalViewContainer { EmptyView() }
        controller.sidebar.attach(to: window, config: Ghostty.Config(config: nil))
        controller.sidebar.applyLayout(mode: .workspace, visible: false, lightTabPosition: nil)
        controller.bindFocusedSurface(surface)
        controller.commandPaletteIsShowing = true

        func gitOptions() -> [CommandOption] {
            WorkspaceCommandPalette.options(for: surface, config: app.config).filter {
                $0.id == .workspace("git-changes") || $0.id == .workspace("manage-worktrees")
            }
        }
        func drainPaletteActions() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        try #require(controller.sidebar.current.location?.pending == true)
        #expect(gitOptions().isEmpty)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try surface.retryWorkspaceLaunch(in: folder)
        let options = gitOptions()
        try #require(options.count == 2)
        controller.commandPaletteIsShowing = false
        for option in options { option.action() }
        surface.pwd = folder.appendingPathComponent("changed").path
        await drainPaletteActions()
        #expect(controller.sidebar.gitPreview == nil)
        surface.pwd = folder.path
        for option in options {
            option.action()
            await drainPaletteActions()
            let preview = try #require(controller.sidebar.gitPreview)
            #expect(preview.source == surface.id)
            #expect(preview.directory.path == folder.path)
            #expect(preview.openWorktreesAfterRefresh == (option.id == .workspace("manage-worktrees")))
            controller.closeGitPreview(restoreFocus: false)
        }
        controller.bindFocusedSurface(nil)
        #expect(gitOptions().isEmpty)
        controller.bindFocusedSurface(surface)
        surface.error = Ghostty.Error.apiFailed
        #expect(gitOptions().isEmpty)
    }

    @Test func unavailableAndPendingPathsNeverSelectTheLaunchRepository() {
        let id = UUID()
        for path in [nil, "", "relative/path", "/wrong\0folder"] {
            #expect(WorkspaceSessionLocation(id: id, path: path, pending: false).directory == nil)
        }
        #expect(WorkspaceSessionLocation(id: id, path: "/repo", pending: true).directory == nil)
        let path = "/Users/test/projects/a-long-parent-directory/example/apps/site"
        let location = WorkspaceSessionLocation(id: id, path: path, pending: false)
        #expect(location.directory == path)
        #expect(WorkspaceSessionLocation.shortPath(path) == "…/example/apps/site")
        #expect(WorkspaceSessionLocation.shortPath("/") == "/")
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func failedLaunchAndLateUpdatesCannotReplaceTheFocusedSplit() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null" // Trigger directory recovery before starting a process.
        config.command = "/usr/bin/true"
        config.waitAfterCommand = true
        let first = Ghostty.SurfaceView(handle, baseConfig: config)
        config.workingDirectory = folder.path
        let second = Ghostty.SurfaceView(handle, baseConfig: config)
        let tree = try SplitTree(view: first).inserting(view: second, at: first, direction: .right)
        let controller = TerminalController(app, withSurfaceTree: tree)
        defer { controller.window?.close() }
        let tab = controller.sidebar.current
        controller.bindFocusedSurface(first)
        try #require(tab.location?.pending == true)
        try first.retryWorkspaceLaunch(in: folder)
        try #require(tab.location?.directory == folder.path)
        first.pwd = "/project/app"
        #expect(tab.directory == "app")
        first.error = Ghostty.Error.apiFailed
        #expect(tab.location == nil)

        second.pwd = "/review/app"
        controller.bindFocusedSurface(second)
        first.pwd = "/late/app"
        first.error = nil
        #expect(tab.location?.id == second.id)
        #expect(tab.location?.directory == "/review/app")
        first.error = Ghostty.Error.apiFailed
        controller.bindFocusedSurface(first)
        #expect(tab.location == nil)
        controller.bindFocusedSurface(second)
        #expect(tab.directory == "app")
        controller.bindFocusedSurface(nil)
        #expect(tab.directory == nil)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder.resolvingSymlinksInPath()
    }
}
