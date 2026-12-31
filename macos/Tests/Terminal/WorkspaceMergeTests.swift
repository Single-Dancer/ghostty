import AppKit
import Combine
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceMergeTests {
    private func makeTab(
        identifier: String, defaults: UserDefaults, themeStore: TerminalThemeStore? = nil
    ) throws -> TerminalController {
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
        controller.sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: themeStore, defaults: defaults)
        return controller
    }

    private func waitForSidebarRefresh() async {
        // Tab group KVO queues its refresh on the main queue.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func projectClickReusesTabBeforeSidebarRefresh() throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        defaults.set("workspace", forKey: "TerminalSidebarMode")
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let first = try makeTab(identifier: identifier, defaults: defaults)
        defer { first.window?.close() }
        let second = try makeTab(identifier: identifier, defaults: defaults)
        defer { second.window?.close() }
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null" // No shell is needed for the new project tab.
        config.workspaceSession.projectID = project.id
        let surface = Ghostty.SurfaceView(try #require(second.ghostty.app), baseConfig: config)
        second.surfaceTree = .init(view: surface)

        let probe = ControlFeedbackProbe(host: NSHostingView(rootView:
            TerminalWorkspaceView(model: first.sidebar, catalog: catalog)
                .environment(\.sidebarRowSize, .medium)
                .frame(width: 236, height: 400)))
        let host = probe.show()
        defer { host.close() }

        // The first click has added a native tab, but the next click still
        // hits the project header rendered before the tab group changed.
        let parent = try #require(first.window)
        let child = try #require(second.window)
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        let group = try #require(parent.tabGroup)
        group.selectedWindow = parent
        try #require(first.sidebar.workspaceSections(in: catalog).first?.entries.isEmpty == true)
        try probe.send(.leftMouseDown, x: 70, y: 90)
        try probe.send(.leftMouseUp, x: 70, y: 90)
        #expect(group.selectedWindow === child)
        #expect(parent.attachedSheet == nil)
        #expect(group.windows.count == 2)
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

    @Test func inactiveWorkspaceAppliesOnlyTheLatestVisibilityBeforePresentation() async throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        defaults.set("workspace", forKey: "TerminalSidebarMode")
        let first = try makeTab(identifier: identifier, defaults: defaults)
        defer { first.window?.close() }
        let second = try makeTab(identifier: identifier, defaults: defaults)
        defer { second.window?.close() }
        let parent = try #require(first.window)
        let child = try #require(second.window)
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        let group = try #require(parent.tabGroup)
        group.selectedWindow = parent
        first.sidebar.refresh()
        second.sidebar.refresh()
        await waitForSidebarRefresh()
        let originalWidth = second.sidebar.layoutWidth
        try #require(originalWidth > 0)
        var updates = 0
        let observer = second.sidebar.objectWillChange.sink { updates += 1 }
        defer { observer.cancel() }
        first.toggleTerminalSidebar(nil)
        #expect(!second.sidebar.isVisible)
        first.toggleTerminalSidebar(nil)
        #expect(second.sidebar.isVisible)
        first.toggleTerminalSidebar(nil)
        #expect(updates == 0)
        #expect(second.sidebar.layoutWidth == originalWidth)

        var prepared = false
        let selection = NotificationCenter.default.publisher(for: TerminalWindow.willSelectTab, object: child)
            .sink { _ in
                prepared = true
                #expect(second.sidebar.layoutWidth == 0)
                #expect(second.sidebar.tabs.isEmpty)
            }
        defer { selection.cancel() }
        second.sidebar.current.select()
        #expect(prepared)
        second.toggleTerminalSidebar(nil)
        #expect(second.sidebar.layoutWidth == originalWidth)
        #expect(second.sidebar.animatesWorkspaceEntrance)
        // Going back to the window that hid the sidebar must not change its
        // terminal's column count in the middle of AppKit's tab selection.
        #expect(first.sidebar.layoutWidth == originalWidth)
        #expect(first.sidebar.tabs.isEmpty)
        group.selectedWindow = parent
        await waitForSidebarRefresh()
        #expect(first.sidebar.layoutWidth == originalWidth)
        #expect(first.sidebar.tabs.count == 2)
        #expect(!first.sidebar.animatesWorkspaceEntrance)
    }

    @Test func reopeningOnlyPreparesTheWindowThatCollapsedTheWorkspace() async throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        defaults.set("workspace", forKey: "TerminalSidebarMode")
        let tabs = try (0..<3).map { _ in try makeTab(identifier: identifier, defaults: defaults) }
        defer { tabs.forEach { $0.window?.close() } }
        let windows = try tabs.map { try #require($0.window) }
        try #require(windows[0].addTabbedWindowSafely(windows[1], ordered: .above))
        try #require(windows[1].addTabbedWindowSafely(windows[2], ordered: .above))
        let group = try #require(windows[0].tabGroup)
        group.selectedWindow = windows[0]
        tabs.forEach { $0.sidebar.refresh() }
        await waitForSidebarRefresh()
        tabs[0].toggleTerminalSidebar(nil)
        for tab in tabs.dropFirst() {
            tab.sidebar.current.select()
            await waitForSidebarRefresh()
            try #require(tab.sidebar.layoutWidth == 0)
        }
        tabs[2].toggleTerminalSidebar(nil)
        #expect(tabs[0].sidebar.layoutWidth == tabs[2].sidebar.layoutWidth)
        #expect(tabs[0].sidebar.tabs.isEmpty)
        #expect(tabs[1].sidebar.isVisible)
        #expect(tabs[1].sidebar.layoutWidth == 0)
        tabs[1].sidebar.current.select()
        #expect(tabs[1].sidebar.layoutWidth == tabs[2].sidebar.layoutWidth)
        #expect(!tabs[1].sidebar.animatesWorkspaceEntrance)
    }

    @Test func cachingRowsDetachesInactiveWorkspaceContext() throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        defaults.set("workspace", forKey: "TerminalSidebarMode")
        let store = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: false)
        let first = try makeTab(identifier: identifier, defaults: defaults, themeStore: store)
        defer { first.window?.close() }
        let second = try makeTab(identifier: identifier, defaults: defaults, themeStore: store)
        defer { second.window?.close() }
        let window = try #require(first.window as? TerminalWindow)
        let other = try #require(second.window)
        try #require(window.addTabbedWindowSafely(other, ordered: .above))
        let group = try #require(window.tabGroup)
        group.selectedWindow = window
        first.sidebar.refresh()
        first.sidebar.current.location = .init(id: UUID(), path: "/tmp", pending: false)
        window.installWorkspaceContext(first.sidebar)
        let context = try #require(window.workspaceContextView)
        // AppKit doesn't lay out an offscreen accessory between tab changes.
        func contextWidth() -> CGFloat {
            context.setFrameSize(context.fittingSize)
            context.needsLayout = true
            context.layoutSubtreeIfNeeded()
            return context.fittingSize.width
        }
        try #require(contextWidth() > 0)

        var updates = 0
        let observer = first.sidebar.objectWillChange.sink { updates += 1 }
        defer { observer.cancel() }
        group.selectedWindow = other
        first.sidebar.refresh()
        #expect(first.sidebar.tabs.isEmpty)
        #expect(updates == 0)
        #expect(contextWidth() == 0)

        group.selectedWindow = window
        first.sidebar.refresh()
        #expect(contextWidth() > 0)
    }

    @Test func switchingAwayKeepsOnlyTheLastWorkspaceUntilMembershipChanges() async throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        defaults.set("workspace", forKey: "TerminalSidebarMode")
        let tabs = try (0..<3).map { _ in try makeTab(identifier: identifier, defaults: defaults) }
        defer { tabs.forEach { $0.window?.close() } }
        let windows = try tabs.map { try #require($0.window) }
        try #require(windows[0].addTabbedWindowSafely(windows[1], ordered: .above))
        try #require(windows[1].addTabbedWindowSafely(windows[2], ordered: .above))
        let group = try #require(windows[0].tabGroup)
        group.selectedWindow = windows[0]
        tabs.forEach { $0.sidebar.refresh() }
        await waitForSidebarRefresh()

        var updates = [0, 0, 0]
        let observers = tabs.enumerated().map { index, controller in
            controller.sidebar.objectWillChange.sink { updates[index] += 1 }
        }
        defer { observers.forEach { $0.cancel() } }
        // Another tab group can evict the one shared previous workspace at
        // any suspension point. Count these two transitions in one main turn.
        tabs[1].sidebar.current.select()
        tabs[0].sidebar.refresh()
        #expect(tabs[0].sidebar.tabs.isEmpty)
        #expect(updates[0] == 0)

        // The inactive window has not changed its layout. Hiding and showing
        // the active sidebar must not unmount its predecessor's rows.
        tabs[1].toggleTerminalSidebar(nil)
        #expect(!tabs[0].sidebar.isVisible && tabs[0].sidebar.isPresented)
        #expect(tabs[0].sidebar.tabs.isEmpty)
        tabs[1].toggleTerminalSidebar(nil)
        #expect(tabs[0].sidebar.isVisible && tabs[0].sidebar.tabs.isEmpty)
        #expect(updates[0] == 0)

        let secondUpdates = updates[1]
        tabs[2].sidebar.current.select()
        tabs[1].sidebar.refresh()
        #expect(updates[0] > 0)
        #expect(tabs[1].sidebar.tabs.isEmpty)
        #expect(updates[1] == secondUpdates)
        tabs[2].sidebar.workspaceTreeDidChange()
        #expect(updates[1] > secondUpdates)

        // Drain those changes, then let AppKit's selection observer alone
        // clear the outgoing tab while the incoming rows are ready immediately.
        await waitForSidebarRefresh()
        try #require(tabs[2].sidebar.tabs.count == 3)
        try #require(tabs[1].sidebar.tabs.isEmpty)
        tabs[1].sidebar.current.select()
        #expect(tabs[1].sidebar.tabs.count == 3)
        await waitForSidebarRefresh()
        #expect(tabs[2].sidebar.tabs.isEmpty)
        #expect(tabs[1].sidebar.tabs.count == 3)
    }

    @Test func nativeTabReorderUpdatesShortcutsWithTheSidebarHidden() async throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let first = try makeTab(identifier: identifier, defaults: defaults)
        defer { first.window?.close() }
        let second = try makeTab(identifier: identifier, defaults: defaults)
        defer { second.window?.close() }
        let third = try makeTab(identifier: identifier, defaults: defaults)
        defer { third.window?.close() }
        let parent = try #require(first.window as? TerminalWindow)
        let middle = try #require(second.window as? TerminalWindow)
        let last = try #require(third.window as? TerminalWindow)
        try #require(parent.addTabbedWindowSafely(middle, ordered: .above))
        try #require(middle.addTabbedWindowSafely(last, ordered: .above))
        let group = try #require(parent.tabGroup)
        group.selectedWindow = parent
        first.toggleTerminalSidebar(nil)
        first.relabelTabs()
        let shortcuts = group.windows.map { ($0 as? TerminalWindow)?.keyEquivalent }
        try #require(shortcuts.count == 3 && shortcuts[1] != shortcuts[2])
        group.removeWindow(last)
        try #require(parent.addTabbedWindowSafely(last, ordered: .above))
        group.selectedWindow = parent
        await waitForSidebarRefresh()
        #expect(group.windows == [parent, last, middle])
        #expect(group.windows.map { ($0 as? TerminalWindow)?.keyEquivalent } == shortcuts)
        #expect(first.sidebar.tabs.isEmpty)
    }

    @Test func resizingOnlyInvalidatesSidebarRowsWhenTheColumnChanges() throws {
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let controller = try makeTab(identifier: identifier, defaults: defaults)
        defer { controller.window?.close() }
        let sidebar = controller.sidebar
        sidebar.setMode(.workspace)
        sidebar.updateWindowWidth(800)
        var updates = 0
        let observer = sidebar.objectWillChange.sink { updates += 1 }
        defer { observer.cancel() }

        sidebar.updateWindowWidth(900)
        #expect(sidebar.windowWidth == 900)
        #expect(updates == 0)
        sidebar.updateWindowWidth(490)
        #expect(sidebar.layoutWidth == 210)
        #expect(updates == 1)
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
