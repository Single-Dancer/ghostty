import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceMergeTests {
    @Test(
        .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate },
        arguments: [TerminalSidebarMode.workspace, .light], [true, false]
    )
    func mergedTabsAdoptDestinationEvenWhenHidden(mode: TerminalSidebarMode, visible: Bool) throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        func makeTab() -> TerminalController {
            // Use an empty split tree so exercising AppKit tabbing starts no shell.
            let controller = TerminalController(app, withSurfaceTree: .init())
            let window = TerminalWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 240),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.tabbingIdentifier = identifier
            controller.window = window
            controller.sidebar.attach(to: window, config: Ghostty.Config(config: nil), defaults: defaults)
            return controller
        }

        let destination = makeTab()
        let incoming = makeTab()
        defer {
            destination.window?.close()
            incoming.window?.close()
        }
        let previousMode: TerminalSidebarMode = mode == .workspace ? .light : .workspace
        destination.sidebar.setMode(mode)
        destination.sidebar.setVisible(visible)
        incoming.sidebar.setMode(previousMode)
        incoming.sidebar.setVisible(!visible)

        let receiver = try #require(destination.window)
        let moved = try #require(incoming.window)
        // Join only these windows instead of merging every window in the test host.
        try #require(receiver.addTabbedWindowSafely(moved, ordered: .above))
        let group = try #require(receiver.tabGroup)
        group.selectedWindow = moved
        destination.syncMergedSidebars()
        incoming.sidebar.refresh()
        #expect(incoming.sidebar.mode == mode)
        #expect(incoming.sidebar.isVisible == visible)

        incoming.toggleTerminalSidebar(nil)
        #expect(destination.sidebar.isVisible == !visible)
        incoming.toggleTerminalSidebar(nil)
        #expect(destination.sidebar.mode == mode)
        #expect(destination.sidebar.isVisible == visible)
        group.removeWindow(moved)
        incoming.sidebar.setMode(previousMode)
        destination.syncMergedSidebars()
        #expect(incoming.sidebar.mode == previousMode)
        #expect(destination.sidebar.mode == mode)
        #expect(destination.sidebar.isVisible == visible)
    }
}
