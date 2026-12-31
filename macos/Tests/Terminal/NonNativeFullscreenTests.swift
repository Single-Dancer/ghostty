import AppKit
import Testing
@testable import Ghostty

@MainActor
struct NonNativeFullscreenTests {
    @Test(arguments: [false, true])
    func repeatedExitsPreserveWindowFrame(compactToolbar: Bool) throws {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 768, height: 400),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        if compactToolbar {
            window.toolbarStyle = .unifiedCompact
            window.toolbar = NSToolbar(identifier: "TestCompactToolbar")
        }
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        accessory.view = NSView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        window.addTitlebarAccessoryViewController(accessory)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let originalFrame = window.frame
        let originalToolbar = window.toolbar
        let originalStyle = window.toolbarStyle

        // Exercise AppKit's teardown without changing the user's menu bar or Dock.
        for _ in 0..<3 {
            let saved = try #require(NonNativeFullscreen.SavedState(window))
            window.styleMask.remove([.titled, .resizable])
            window.setFrame(NSRect(x: 0, y: 0, width: 900, height: 600), display: false)
            saved.restoreWindow(window)
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            #expect(window.frame == originalFrame)
            #expect(window.toolbar === originalToolbar)
            #expect(window.toolbarStyle == originalStyle)
            #expect(window.titlebarAccessoryViewControllers.contains(accessory))
        }
    }

    @Test(
        .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate },
        arguments: [TerminalSidebarMode.light, .workspace]
    )
    func returningTabInheritsCurrentGroupLayout(mode: TerminalSidebarMode) throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let identifier = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: identifier))
        defer { defaults.removePersistentDomain(forName: identifier) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.liquidGlass)
        let controllers = (0..<3).map { _ in
            let controller = TerminalController(app, withSurfaceTree: .init())
            let window = TerminalWindow(
                contentRect: NSRect(x: 0, y: 0, width: 768, height: 480),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.tabbingIdentifier = identifier
            controller.window = window
            controller.sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
            return controller
        }
        defer { controllers.forEach { $0.window?.close() } }
        let windows = try controllers.map { controller in try #require(controller.window) }
        TerminalController.restoreTabOrder(windows)
        let returning = controllers[0]
        let remaining = controllers[1]
        let saved = try #require(NonNativeFullscreen.SavedState(windows[0]))
        let group = try #require(saved.tabGroup)

        // Exercise the real group transition without hiding the menu bar or Dock.
        group.removeWindow(windows[0])
        remaining.setLightTabPosition(.top)
        if mode == .workspace {
            remaining.showProjectWorkspace(nil)
            // The third tab inherited the mode while showing compact top tabs.
            // AppKit can select it directly, before the next group notification.
            let background = controllers[2].sidebar
            #expect(background.layoutWidth == remaining.sidebar.layoutWidth)
            #expect(!background.animatesWorkspaceEntrance)
        }
        try #require(returning.sidebar.lightTabPosition == .left)
        try #require(returning.sidebar.layoutWidth > 0)
        saved.restoreTabGroup(for: windows[0])

        #expect(group.windows == windows)
        for index in [0, 1, 2, 0] {
            group.selectedWindow = windows[index]
            let sidebar = controllers[index].sidebar
            #expect(sidebar.mode == mode)
            #expect(sidebar.isVisible == (mode == .workspace))
            #expect(sidebar.lightTabPosition == .top)
            #expect(sidebar.layoutWidth == remaining.sidebar.layoutWidth)
        }
        returning.showLightSidebar(nil)
        #expect(controllers.allSatisfy { $0.sidebar.layoutWidth == 0 })
    }
}
