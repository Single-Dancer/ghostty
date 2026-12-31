import AppKit
import Combine
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct TerminalInterfaceThemeTests {
    @Test func themePersistsAndOnlyPublishesChanges() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: true)
        var changes: [TerminalInterfaceTheme] = []
        let subscription = store.$selection.sink { changes.append($0) }
        defer { subscription.cancel() }

        #expect(store.selection == .liquidGlass)
        store.select(.liquidGlass)
        #expect(defaults.object(forKey: "TerminalInterfaceTheme") == nil)
        store.select(.classic)
        store.select(.classic)
        #expect(TerminalThemeStore(defaults: defaults, supportsLiquidGlass: true).selection == .classic)
        store.select(.liquidGlass)
        #expect(defaults.string(forKey: "TerminalInterfaceTheme") == "liquidGlass")
        #expect(changes == [.liquidGlass, .classic, .liquidGlass])
    }

    @Test func unsupportedAndUnknownThemesPreserveStoredPreference() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("liquidGlass", forKey: "TerminalInterfaceTheme")
        let unsupported = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: false)
        unsupported.select(.liquidGlass)
        #expect(unsupported.selection == .classic)
        #expect(defaults.string(forKey: "TerminalInterfaceTheme") == "liquidGlass")

        defaults.set("future", forKey: "TerminalInterfaceTheme")
        #expect(TerminalThemeStore(defaults: defaults, supportsLiquidGlass: true).selection == .liquidGlass)
        #expect(defaults.string(forKey: "TerminalInterfaceTheme") == "future")
    }

    @Test(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass))
    func switchingThemesPreservesTabGroupGeometryAndRestoresChrome() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.classic)
        func makeWindow() -> TerminalWindow {
            let window = TerminalWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 480),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
            )
            window.tabbingIdentifier = suite
            window.isReleasedWhenClosed = false
            return window
        }
        let first = makeWindow()
        let second = makeWindow()
        defer {
            first.close()
            second.close()
        }
        let workspace = TerminalSidebarModel()
        let light = TerminalSidebarModel()
        let config = Ghostty.Config(config: nil)
        workspace.setMode(.workspace)
        workspace.attach(to: first, config: config, themeStore: store, defaults: defaults)
        light.attach(to: second, config: config, themeStore: store, defaults: defaults)
        try #require(first.addTabbedWindowSafely(second, ordered: .above))
        let group = try #require(first.tabGroup)
        group.selectedWindow = first
        first.title = "zsh"
        first.representedURL = FileManager.default.temporaryDirectory
        let iconHidden = first.standardWindowButton(.documentIconButton)?.isHidden
        let frame = first.frame
        let style = first.toolbarStyle
        let count = first.titlebarAccessoryViewControllers.count
        let visibility = first.titleVisibility
        let transparent = first.titlebarAppearsTransparent
        let width = workspace.layoutWidth
        store.select(.liquidGlass)
        #expect(workspace.usesGlass && light.usesGlass)
        let compact = try #require(first.toolbar)
        #expect(first.toolbarStyle == .unifiedCompact)
        #expect(first.frame == frame)
        #expect(group.selectedWindow === first)
        #expect(first.titleVisibility == .hidden)
        #expect(workspace.layoutWidth == width)
        workspace.updateWindowWidth(390)
        #expect(workspace.layoutWidth == light.layoutWidth)
        workspace.setVisible(false)
        #expect(first.toolbar === compact)
        #expect(!workspace.usesGlass && workspace.layoutWidth == 0)
        #expect(first.titleVisibility == visibility)
        workspace.setVisible(true)
        #expect(workspace.usesGlass)
        first.representedURL = nil
        first.representedURL = FileManager.default.temporaryDirectory
        store.select(.classic)
        #expect(!workspace.usesGlass && !light.usesGlass)
        #expect(first.toolbar == nil && first.toolbarStyle == style)
        #expect(first.titlebarAccessoryViewControllers.count == count)
        #expect(first.titlebarAppearsTransparent == transparent)
        #expect(first.titleVisibility == visibility)
        #expect(first.standardWindowButton(.documentIconButton)?.isHidden == iconHidden)
        #expect(first.frame == frame)
    }

    @Test(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass))
    func terminalGlassReachesWindowEdgeOnFirstLayoutAfterSwitch() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).ghostty")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        let settings = "background-blur = macos-glass-regular\nmacos-titlebar-style = transparent\n"
        try settings.write(to: file, atomically: true, encoding: .utf8)
        let config = Ghostty.Config(at: file.path)
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.classic)
        let sidebar = TerminalSidebarModel()
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 480),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        sidebar.attach(to: window, config: config, themeStore: store, defaults: defaults)
        let container = TerminalViewContainer { Color.clear }
        container.sidebar = sidebar
        window.contentView = container
        container.ghosttyConfigDidChange(config, preferredBackgroundColor: nil)
        let glass = try #require(container.glassEffectView)
        func checkInset(_ width: CGFloat) {
            container.layoutSubtreeIfNeeded()
            #expect(glass.frame.minX == width)
            #expect(glass.frame.maxX == container.bounds.maxX)
        }
        checkInset(0)
        store.select(.liquidGlass)
        checkInset(sidebar.layoutWidth)
        sidebar.setMode(.workspace)
        checkInset(sidebar.layoutWidth)
        sidebar.resize(to: 310)
        checkInset(310)
        sidebar.updateWindowWidth(390)
        checkInset(172)
        sidebar.updateWindowWidth(900)
        checkInset(310)
        store.select(.classic)
        #expect(sidebar.layoutWidth == 310)
        #expect(sidebar.contentWidth == 298)
        checkInset(0)
    }

#if compiler(>=6.2)
    @Test(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass), arguments: [false, true])
    func glassBackdropPreservesTitleColorsAndUnshadedSidebar(dark: Bool) throws {
        guard #available(macOS 27.0, *) else { return }
        let backdrop = WorkspaceGlassBackdrop(frame: NSRect(x: 0, y: 0, width: 900, height: 480))
        let appearance = try #require(NSAppearance(named: dark ? .darkAqua : .aqua))
        backdrop.appearance = appearance
        func titleColor(_ background: NSColor) throws -> CGColor {
            backdrop.update(sidebarWidth: 160, titleHeight: 32, background: background, scale: 2)
            let titleFrame = NSRect(x: 160, y: 448, width: 740, height: 32)
            let title = backdrop.layer?.sublayers?.first { $0.frame == titleFrame }
            return try #require(title?.backgroundColor)
        }

        let adjusted = try titleColor(dark ? .white : .black)
        let color = try #require(NSColor(cgColor: adjusted))
        #expect(color.isLightColor != dark)

        let matching: NSColor = dark ? .black : .white
        let actual = try titleColor(matching.withAlphaComponent(0.5))
        #expect(actual == matching.withAlphaComponent(0.86).cgColor)

        let glass = try #require(backdrop.subviews.compactMap { $0 as? NSGlassEffectView }.first)
        #expect(glass.style == .regular)
        #expect(glass.tintColor == nil)
        let layers = try #require(backdrop.layer?.sublayers)
        #expect(!layers.contains {
            $0 !== glass.layer && $0.frame.contains(glass.frame) && ($0.backgroundColor?.alpha ?? 0) > 0
        })
    }

    @Test(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass))
    func reloadingTerminalGlassKeepsWorkspaceAboveIt() async throws {
        guard #available(macOS 27.0, *) else { return }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 480),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sidebar = TerminalSidebarModel()
        let disabled = Ghostty.Config(config: nil)
        let enabled = MockConfig(backgroundBlur: .macosGlassRegular, backgroundColor: .black, backgroundOpacity: 1)
        store.select(.classic)
        sidebar.attach(to: window, config: disabled, themeStore: store, defaults: defaults)
        let container = TerminalViewContainer { Color.clear }
        container.sidebar = sidebar
        window.contentView = container
        func checkLayerOrder() throws {
            container.layoutSubtreeIfNeeded()
            let glass = try #require(container.glassEffectView)
            let views = container.subviews
            let glassIndex = try #require(views.firstIndex(of: glass))
            let workspaceIndex = try #require(views.firstIndex { $0 is WorkspaceGlassBackdrop })
            #expect(glassIndex < workspaceIndex)
        }

        container.ghosttyConfigDidChange(enabled, preferredBackgroundColor: nil)
        store.select(.liquidGlass)
        try checkLayerOrder()
        container.ghosttyConfigDidChange(disabled, preferredBackgroundColor: nil)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        try #require(container.glassEffectView == nil)
        container.ghosttyConfigDidChange(enabled, preferredBackgroundColor: nil)
        try checkLayerOrder()
    }
#endif

    @Test(arguments: [false, true])
    func menuTargetsApplicationPreferenceAndTracksSelection(supportsLiquidGlass: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: supportsLiquidGlass)
        let menu = NSMenu()
        let anchor = try #require(TerminalController.installSidebarMenuItem(in: menu))
        store.installMenu(after: anchor)
        let themes = try #require(menu.item(withTitle: localized("Interface Theme"))?.submenu)
        #expect(themes.items.map(\.title) == [localized("Classic"), localized("Liquid Glass")])
        let classic = try #require(themes.item(at: 0))
        let glass = try #require(themes.item(at: 1))
        #expect(glass.target === store)
        themes.update()
        #expect(classic.isEnabled)
        #expect(glass.isEnabled == supportsLiquidGlass)
        #expect(classic.state == (supportsLiquidGlass ? .off : .on))
        #expect(glass.state == (supportsLiquidGlass ? .on : .off))
        guard supportsLiquidGlass else { return }
        themes.performActionForItem(at: 0)
        #expect(store.selection == .classic)
        themes.update()
        #expect(classic.state == .on && glass.state == .off)
        themes.performActionForItem(at: 1)
        #expect(store.selection == .liquidGlass)
        themes.update()
        #expect(classic.state == .off && glass.state == .on)
    }
}
