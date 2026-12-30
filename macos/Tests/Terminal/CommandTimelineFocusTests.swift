import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct CommandTimelineFocusTests {
    private func makeWindow(mode: TerminalSidebarMode = .light) throws -> (TerminalController, TerminalWindow) {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.command = "/bin/sleep 60"
        let controller = TerminalController(app, withBaseConfig: config)
        let window = try #require(controller.window as? TerminalWindow)
        window.tabbingIdentifier = UUID().uuidString
        controller.sidebar.setMode(mode)
        window.orderBack(nil)
        do {
            controller.focusedSurface = controller.surfaceTree.first
            controller.toggleCommandTimeline()
            try #require(controller.sidebar.timeline != nil)
            return (controller, window)
        } catch {
            window.close()
            throw error
        }
    }

    private func key(_ key: Ghostty.Input.Key, in window: TerminalWindow) throws -> NSEvent {
        let code = try #require(key.keyCode)
        return try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: code
        ))
    }

    @Test func anotherTextEditorKeepsItsNavigationAndCancelKeys() throws {
        let (controller, window) = try makeWindow()
        defer { window.close() }
        // Native tab renaming and other editors share the terminal window.
        let editor = NSTextField(string: "Tab title")
        window.contentView?.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        for input in [Ghostty.Input.Key.arrowDown, .arrowUp, .enter, .escape] {
            let event = try key(input, in: window)
            #expect(!window.handleTimelineKey(event))
        }
        #expect(controller.sidebar.timeline != nil)
    }

    @Test func protectedTimelineClosesWithoutASearchField() throws {
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let surface = try #require(controller.focusedSurface)
        surface.passwordInput = true
        defer { surface.passwordInput = false }
        try #require(controller.sidebar.timeline?.protected == true)
        window.sendEvent(try key(.escape, in: window))
        #expect(controller.sidebar.timeline == nil)
        #expect(window.firstResponder === surface)
    }

    @Test func openingPaletteImmediatelyReleasesTimelineKeys() throws {
        let (controller, window) = try makeWindow()
        defer { window.close() }
        controller.toggleCommandPalette(nil)
        #expect(controller.commandPaletteIsShowing)
        #expect(controller.sidebar.timeline == nil)
    }

    @Test func openingPaletteDetachesTheFocusedTimelineSearchImmediately() async throws {
        let (controller, window) = try makeWindow(mode: .workspace)
        defer { window.close() }
        let panel = try #require(controller.sidebar.timeline)
        for _ in 0..<100 where !panel.searchFocused {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(panel.searchFocused)
        let editor = try #require(window.firstResponder as? NSTextView)
        // AppKit can reuse this editor for the palette. Its old delegate
        // must stop receiving input before SwiftUI mounts the new query.
        let timelineField = try #require(editor.delegate)
        controller.toggleCommandPalette(nil)
        #expect((window.firstResponder as? NSTextView)?.delegate !== timelineField)
        #expect(window.firstResponder !== controller.focusedSurface)
    }

    @Test(arguments: [true, false])
    func replacingTimelineWithWorkspacePageReleasesKeys(showGit: Bool) throws {
        let (controller, window) = try makeWindow(mode: .workspace)
        defer { window.close() }
        if showGit {
            let surface = try #require(controller.focusedSurface)
            controller.sidebar.gitPreview = WorkspaceGitPreview(source: surface.id, directory: FileManager.default.temporaryDirectory)
        } else {
            controller.sidebar.openServices()
            try #require(controller.sidebar.showsServices)
        }
        #expect(controller.sidebar.timeline == nil)
    }
}
