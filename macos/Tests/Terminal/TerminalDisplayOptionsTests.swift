import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct TerminalDisplayOptionsTests {
    private func makeWindow() throws -> (TerminalController, TerminalWindow) {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = TerminalController(app, withSurfaceTree: .init())
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 768, height: 480),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        controller.window = window
        return (controller, window)
    }

    private func choose<Value>(_ selection: Binding<Value>, _ value: Value) async {
        selection.wrappedValue = value
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test(arguments: [TerminalSidebarMode.light, .workspace])
    func sidebarButtonAndShortcutToggleTwice(mode: TerminalSidebarMode) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let sidebar = controller.sidebar
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), defaults: defaults)
        sidebar.setMode(mode)
        let host = try #require(window.displayOptionsView as? NonDraggableHostingView<TerminalDisplayOptions>)
        let controls = NSHostingView(rootView: host.rootView)
        window.contentView = controls
        window.orderFront(nil)
        controls.layoutSubtreeIfNeeded()
        for visible in [false, true] {
            let leading = controls.bounds.midX - TerminalDisplayOptions.accessoryWidth / 2
            let point = NSPoint(x: leading + 15, y: controls.bounds.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                window.sendEvent(event)
            }
            await Task.yield()
            #expect(sidebar.isVisible == visible)
        }

        let menu = NSMenu()
        TerminalController.installSidebarMenuItem(in: menu)
        let toggle = try #require(menu.items.first)
        toggle.target = controller
        func key(_ type: NSEvent.EventType, repeatKey: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: repeatKey, keyCode: 1
            ))
        }
        for visible in [false, true] {
            let press = try key(.keyDown)
            // AppKit sets currentEvent when it dequeues the shortcut, before menu dispatch.
            NSApp.postEvent(press, atStart: true)
            let event = try #require(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
            #expect(menu.performKeyEquivalent(with: event))
            try #require(sidebar.isVisible == visible)
            #expect(window.performKeyEquivalent(with: try key(.keyDown, repeatKey: true)))
            #expect(sidebar.isVisible == visible)
            #expect(window.consumeShortcutKeyContinuation(try key(.keyUp)))
            #expect(sidebar.mode == mode)
        }
    }

    @Test(arguments: [false, true])
    func displayOptionsSwitchSidebarAndThemeIndependently(supportsLiquidGlass: Bool) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: supportsLiquidGlass)
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let sidebar = controller.sidebar
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let buttons = window.titlebarAccessoryViewControllers.compactMap {
            $0.view as? NonDraggableHostingView<TerminalDisplayOptions>
        }
        #expect(buttons.count == 1)
        let button = try #require(buttons.first)
        let options: TerminalDisplayOptions = button.rootView
        let expected: TerminalInterfaceTheme = supportsLiquidGlass ? .liquidGlass : .classic
        #expect(options.theme.wrappedValue == expected)
        #expect(sidebar.theme == expected)
        await choose(options.theme, .classic)
        #expect(options.sidebarMode.wrappedValue == .light)
        await choose(options.sidebarMode, .workspace)
        #expect(sidebar.mode == .workspace)
        #expect(store.selection == .classic)
        await choose(options.theme, .liquidGlass)
        #expect(store.selection == expected)
        #expect(sidebar.mode == .workspace)
        controller.toggleTerminalSidebar(nil)
        #expect(!sidebar.isVisible)
        #expect(window.displayOptionsView === button)
        await choose(options.sidebarMode, .light)
        #expect(sidebar.isVisible && sidebar.mode == .light)
        #expect(sidebar.theme == expected)
        controller.showProjectWorkspace(nil)
        store.select(.classic)
        #expect(options.sidebarMode.wrappedValue == .workspace)
        #expect(options.theme.wrappedValue == .classic)
        #expect(window.titlebarAccessoryViewControllers.contains { $0.view === button })
    }

    @Test(arguments: [false, true])
    func lightTabPositionSurvivesModeChangesAndRestarts(supportsLiquidGlass: Bool) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: supportsLiquidGlass)
        let config = Ghostty.Config(config: nil)
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let sidebar = controller.sidebar
        sidebar.attach(to: window, config: config, themeStore: store, defaults: defaults)
        let button = try #require(window.displayOptionsView as? NonDraggableHostingView<TerminalDisplayOptions>)
        let options: TerminalDisplayOptions = button.rootView
        #expect(options.tabPosition.wrappedValue == .left)
        await choose(options.tabPosition, .top)
        #expect(sidebar.mode == .light && !sidebar.isVisible && sidebar.layoutWidth == 0)
        #expect(options.tabPosition.wrappedValue == .top)
        await choose(options.sidebarMode, .workspace)
        #expect(sidebar.mode == .workspace && sidebar.isVisible)
        // A delayed picker write from the dismissed row must not switch the workspace.
        await choose(options.tabPosition, .left)
        #expect(sidebar.mode == .workspace && sidebar.isVisible)
        await choose(options.sidebarMode, .light)
        #expect(!sidebar.isVisible && options.tabPosition.wrappedValue == .top)
        #expect(window.displayOptionsView === button)

        let (restored, restoredWindow) = try makeWindow()
        defer { restoredWindow.close() }
        restored.sidebar.setVisible(true)
        restored.sidebar.attach(to: restoredWindow, config: config, themeStore: store, defaults: defaults)
        #expect(restored.sidebar.isVisible)
        let (fresh, freshWindow) = try makeWindow()
        defer { freshWindow.close() }
        let saved = try #require(UserDefaults(suiteName: suite))
        fresh.sidebar.attach(to: freshWindow, config: config, themeStore: store, defaults: saved)
        #expect(!fresh.sidebar.isVisible && fresh.sidebar.lightTabPosition == .top)
        fresh.toggleTerminalSidebar(nil)
        #expect(fresh.sidebar.isVisible && fresh.sidebar.lightTabPosition == .left)
        #expect(!sidebar.isVisible)
    }

    @Test(arguments: [false, true])
    func escapeDismissesOptionsBeforeReachingTerminal(missingRelease: Bool) throws {
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let input = KeyReceiver()
        window.contentView = input
        try #require(window.makeFirstResponder(input))
        func sendEscape(_ type: NSEvent.EventType, repeating: Bool = false, flags: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                isARepeat: repeating, keyCode: 53
            ))
            window.sendEvent(event)
        }

        controller.sidebar.showsDisplayOptions = true
        try sendEscape(.keyDown)
        #expect(!controller.sidebar.showsDisplayOptions)
        try sendEscape(.keyDown, repeating: true)
        try sendEscape(.keyDown, repeating: true, flags: .shift)
        if !missingRelease { try sendEscape(.keyUp, flags: .shift) }
        #expect(input.received.isEmpty)

        try sendEscape(.keyDown)
        try sendEscape(.keyDown, repeating: true)
        try sendEscape(.keyUp)
        #expect(input.received == [.keyDown, .keyDown, .keyUp])
    }

    private final class KeyReceiver: NSView {
        override var acceptsFirstResponder: Bool { true }
        var received: [NSEvent.EventType] = []

        override func keyDown(with event: NSEvent) {
            received.append(event.type)
        }

        override func keyUp(with event: NSEvent) {
            received.append(event.type)
        }
    }
}
