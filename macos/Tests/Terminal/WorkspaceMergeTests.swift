import AppKit
import Combine
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceMergeTests {
    private func makeTab(identifier: String, defaults: UserDefaults) throws -> TerminalController {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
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

    private func waitForSidebarRefresh() async {
        // Tab group KVO queues its refresh on the main queue.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func sidebarHasRowsBeforeAppKitPresentsAnInactiveTab() async throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let first = try makeTab(identifier: identifier, defaults: defaults)
        defer { first.window?.close() }
        let second = try makeTab(identifier: identifier, defaults: defaults)
        defer { second.window?.close() }
        let parent = try #require(first.window)
        let child = try #require(second.window as? TerminalWindow)
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        let group = try #require(parent.tabGroup)
        group.selectedWindow = parent
        first.sidebar.refresh()
        second.sidebar.refresh()
        await waitForSidebarRefresh()
        let expected = [first.sidebar.current, second.sidebar.current]
        try #require(first.sidebar.tabs.elementsEqual(expected, by: { $0 === $1 }))
        try #require(second.sidebar.tabs.isEmpty)

        var prepared = false
        let observer = NotificationCenter.default.publisher(for: TerminalWindow.willSelectTab, object: child)
            .sink { _ in
                #expect(group.selectedWindow === parent)
                #expect(child.isSelectingTab)
                #expect(second.sidebar.tabs.elementsEqual(expected, by: { $0 === $1 }))
                prepared = true
            }
        defer { observer.cancel() }

        second.sidebar.current.select()

        #expect(prepared)
        #expect(!child.isSelectingTab)
        #expect(group.selectedWindow === child)
        await waitForSidebarRefresh()
        #expect(first.sidebar.tabs.isEmpty)
        #expect(second.sidebar.tabs.elementsEqual(expected, by: { $0 === $1 }))
    }

    @Test func sidebarWidthsFollowTabsAndPersistSeparatelyByMode() throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let first = try makeTab(identifier: identifier, defaults: defaults)
        defer { first.window?.close() }
        let second = try makeTab(identifier: identifier, defaults: defaults)
        defer { second.window?.close() }
        let parent = try #require(first.window)
        let child = try #require(second.window)
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        first.sidebar.resize(to: 222)
        first.sidebar.saveWidth()
        #expect(second.sidebar.layoutWidth == 222)

        second.showProjectWorkspace(nil)
        #expect(first.sidebar.layoutWidth == 236)
        second.sidebar.resize(to: 500)
        second.sidebar.saveWidth()
        #expect(first.sidebar.layoutWidth == 320)
        first.sidebar.updateWindowWidth(490)
        #expect(first.sidebar.layoutWidth == 210)
        first.sidebar.updateWindowWidth(800)
        #expect(first.sidebar.layoutWidth == 320)

        let saved = try #require(UserDefaults(suiteName: identifier))
        let fresh = try makeTab(identifier: identifier, defaults: saved)
        defer { fresh.window?.close() }
        #expect(fresh.sidebar.mode == .workspace)
        #expect(fresh.sidebar.layoutWidth == 320)
        second.sidebar.resetWidth()
        #expect(first.sidebar.layoutWidth == 236)
        first.showLightSidebar(nil)
        #expect(second.sidebar.layoutWidth == 222)
        let restored = try makeTab(identifier: identifier, defaults: saved)
        defer { restored.window?.close() }
        #expect(restored.sidebar.mode == .light)
        #expect(restored.sidebar.layoutWidth == 222)
        restored.showProjectWorkspace(nil)
        #expect(restored.sidebar.layoutWidth == 236)
    }

    @Test(arguments: [true, false])
    func mergedWorkspacesKeepDestinationLightPosition(visible: Bool) throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let destination = try makeTab(identifier: identifier, defaults: defaults)
        defer { destination.window?.close() }
        destination.setLightTabPosition(.top)
        destination.showProjectWorkspace(nil)
        let incoming = try makeTab(identifier: identifier, defaults: defaults)
        defer { incoming.window?.close() }
        incoming.showLightSidebar(nil)
        incoming.setLightTabPosition(.left)
        incoming.showProjectWorkspace(nil)
        if !visible {
            destination.toggleTerminalSidebar(nil)
            incoming.toggleTerminalSidebar(nil)
        }

        let receiver = try #require(destination.window)
        let moved = try #require(incoming.window)
        try #require(receiver.addTabbedWindowSafely(moved, ordered: .above))
        let group = try #require(receiver.tabGroup)
        group.selectedWindow = moved
        destination.syncMergedSidebars()
        #expect(incoming.sidebar.isVisible == visible)
        #expect(incoming.sidebar.lightTabPosition == .top)
        incoming.showLightSidebar(nil)
        #expect(!incoming.sidebar.isVisible && !destination.sidebar.isVisible)
        #expect(defaults.string(forKey: "TerminalLightTabPosition") == "left")
    }

    @Test(arguments: [TerminalSidebarMode.workspace, .light], [true, false])
    func mergedTabsAdoptDestinationEvenWhenHidden(mode: TerminalSidebarMode, visible: Bool) throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let destination = try makeTab(identifier: identifier, defaults: defaults)
        let incoming = try makeTab(identifier: identifier, defaults: defaults)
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
