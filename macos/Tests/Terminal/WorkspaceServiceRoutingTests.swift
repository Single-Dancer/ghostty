import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceServiceRoutingTests {
    private func makeWindow() throws -> (TerminalController, TerminalWindow) {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null"
        let controller = TerminalController(app, withBaseConfig: config)
        let window = try #require(controller.window as? TerminalWindow)
        controller.sidebar.setMode(.workspace)
        return (controller, window)
    }

    @Test func servicesBlockUnderlyingActionsAndCloseReturnsToTheSameSplit() throws {
        let (owner, window) = try makeWindow()
        defer { window.close() }
        let original = try #require(owner.surfaceTree.first)
        owner.focusedSurface = original
        owner.commandPaletteIsShowing = true
        owner.sidebar.openServices()
        #expect(!owner.commandPaletteIsShowing)
        owner.toggleCommandPalette(nil)
        #expect(!owner.commandPaletteIsShowing)
        #expect(WorkspacePendingNavigation.obstruction(in: owner) != nil)
        #expect(owner.sidebar.serviceReturnTarget === original)
        #expect(!window.makeFirstResponder(original))
        for action in [#selector(BaseTerminalController.toggleCommandPalette(_:)), #selector(BaseTerminalController.splitRight(_:))] {
            #expect(!owner.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")))
        }
        let closeItem = NSMenuItem(title: "", action: #selector(BaseTerminalController.close(_:)), keyEquivalent: "w")
        #expect(owner.validateMenuItem(closeItem))
        func closeKey(_ type: NSEvent.EventType, repeatPress: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "w", charactersIgnoringModifiers: "w",
                isARepeat: repeatPress, keyCode: 13
            ))
        }
        let press = try closeKey(.keyDown)
        let held = try closeKey(.keyDown, repeatPress: true)
        let release = try closeKey(.keyUp)
        #expect(window.performKeyEquivalent(with: press))
        #expect(!owner.sidebar.showsServices)
        #expect(window.performKeyEquivalent(with: held))
        #expect(window.consumeShortcutKeyContinuation(release))
        #expect(owner.surfaceTree.first === original)
        #expect(owner.focusedSurface === original)
        owner.sidebar.openServices()
        owner.close(closeItem)
        #expect(!owner.sidebar.showsServices)
        #expect(owner.surfaceTree.first === original)
    }

    @Test func serviceProtectionCoversTheNativeGroupUntilEveryOwnerReleasesIt() throws {
        let (owner, window) = try makeWindow()
        let (other, sibling) = try makeWindow()
        defer { sibling.close(); window.close() }
        window.tabbingIdentifier = UUID().uuidString
        sibling.tabbingIdentifier = window.tabbingIdentifier
        try #require(window.addTabbedWindowSafely(sibling, ordered: .above))
        window.tabGroup?.selectedWindow = window
        let sidebar = owner.sidebar
        sidebar.setVisible(false)
        sidebar.openServices()
        #expect(sidebar.overviewTabsToCover(hidden: false).map(\.id) == [sidebar.current.id])
        let group = [sidebar.current.id, other.sidebar.current.id]
        #expect(sidebar.overviewTabsToCover(hidden: true).map(\.id) == group)
        #expect(sidebar.overviewTabsToCover(hidden: false, secure: true).map(\.id) == group)
        let tab = other.sidebar.current
        other.titleOverride = "private"
        let updated = URL(fileURLWithPath: "/usr/bin", isDirectory: true)
        other.pwdDidChange(to: updated)
        let visibleProxy = sibling.representedURL
        sibling.representedURL = FileManager.default.temporaryDirectory
        tab.setOverviewTitleCovered(true, by: sidebar.current)
        #expect(sibling.representedURL == nil)
        tab.setOverviewTitleCovered(true, by: tab)
        other.titleOverride = "updated"
        other.pwdDidChange(to: updated)
        tab.setOverviewTitleCovered(false, by: sidebar.current)
        #expect(sibling.title != "updated")
        #expect(sibling.representedURL == nil)
        tab.setOverviewTitleCovered(false, by: tab)
        #expect(sibling.title == "updated")
        #expect(sibling.representedURL == visibleProxy)
    }
}
