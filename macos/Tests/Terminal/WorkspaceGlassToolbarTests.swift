import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass))
struct WorkspaceGlassToolbarTests {
    private func makeWindow() -> TerminalWindow {
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 768, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func restoresLatestToolbarAfterNonNativeFullscreen() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.classic)
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = TerminalController(app, withSurfaceTree: .init())
        let window = makeWindow()
        defer { window.close() }
        controller.window = window
        let sidebar = controller.sidebar
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let original = window.titlebarAccessoryViewControllers
        let visibility = window.titleVisibility
        let transparent = window.titlebarAppearsTransparent

        // Exercise AppKit's real titlebar teardown and the restore order in
        // NonNativeFullscreen without hiding the user's menu bar and Dock.
        func fullscreen(_ changes: () -> Void) {
            let saved = window.titlebarAccessoryViewControllers
            window.styleMask.remove(.titled)
            controller.fullscreenDidChange()
            #expect(!sidebar.showsGlassToolbar)
            changes()
            #expect(!sidebar.showsGlassToolbar)
            window.styleMask.insert(.titled)
            for accessory in saved where !window.titlebarAccessoryViewControllers.contains(accessory) {
                window.addTitlebarAccessoryViewController(accessory)
            }
            controller.fullscreenDidChange()
        }

        fullscreen { store.select(.liquidGlass) }
        #expect(sidebar.showsGlassToolbar)
        #expect(window.titlebarAccessoryViewControllers.count == original.count + 2)
        let controls = try #require(window.workspaceControls)
        fullscreen {
            sidebar.setVisible(false)
            store.select(.classic)
            sidebar.setVisible(true)
            store.select(.liquidGlass)
        }
        #expect(sidebar.showsGlassToolbar)
        #expect(window.workspaceControls === controls)
        #expect(window.titlebarAccessoryViewControllers.count == original.count + 2)
        #expect(window.titleVisibility == .hidden)
        fullscreen { sidebar.setVisible(false) }
        #expect(!sidebar.showsGlassToolbar)
        #expect(window.titlebarAccessoryViewControllers == original)
        fullscreen { sidebar.setVisible(true) }
        #expect(sidebar.showsGlassToolbar)
        fullscreen { store.select(.classic) }
        #expect(!sidebar.showsGlassToolbar)
        #expect(window.workspaceControls == nil)
        #expect(window.titlebarAccessoryViewControllers == original)
        #expect(window.titleVisibility == visibility)
        #expect(window.titlebarAppearsTransparent == transparent)
    }

    @Test func onlyToolbarButtonsBlockDragging() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.classic)
        let window = makeWindow()
        defer { window.close() }
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        sidebar.current.title = "Workspace"
        sidebar.current.location = .init(id: UUID(), path: nil, pending: true)
        let original = window.titlebarAccessoryViewControllers
        store.select(.liquidGlass)
        let accessories = window.titlebarAccessoryViewControllers.filter { !original.contains($0) }
        let leading = try #require(accessories.first { $0.layoutAttribute == .left }).view
        let trailing = try #require(accessories.first { $0.layoutAttribute == .right }).view
        let titlebar = try #require(window.titlebarContainer)
        titlebar.superview?.layoutSubtreeIfNeeded()

        func canDrag(_ view: NSView, at x: CGFloat) throws -> Bool {
            let point = NSPoint(x: x, y: view.bounds.midY)
            try #require(view.bounds.contains(point))
            let hit = try #require(titlebar.hitTest(view.convert(point, to: titlebar.superview)))
            return hit.mouseDownCanMoveWindow
        }

        let searchEdge = sidebar.layoutWidth - 92
        #expect(try canDrag(leading, at: 20))
        #expect(try !canDrag(leading, at: searchEdge - 17))
        #expect(try canDrag(leading, at: searchEdge + 60))
        #expect(try canDrag(trailing, at: 60))
        #expect(try !canDrag(trailing, at: trailing.bounds.width - 64))
        #expect(try !canDrag(trailing, at: trailing.bounds.width - 29))
    }
}
