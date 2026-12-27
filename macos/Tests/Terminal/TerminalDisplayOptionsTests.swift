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

    @Test(arguments: [false, true])
    func displayOptionsSwitchSidebarAndThemeIndependently(supportsLiquidGlass: Bool) async throws {
        func choose<Value>(_ selection: Binding<Value>, _ value: Value) async {
            selection.wrappedValue = value
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: supportsLiquidGlass)
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let sidebar = controller.sidebar
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store)
        let buttons = window.titlebarAccessoryViewControllers.compactMap {
            $0.view as? NonDraggableHostingView<TerminalDisplayOptions>
        }
        #expect(buttons.count == 1)
        let button = try #require(buttons.first)
        let options: TerminalDisplayOptions = button.rootView
        #expect(options.sidebarMode.wrappedValue == .light)
        await choose(options.sidebarMode, .workspace)
        #expect(sidebar.mode == .workspace)
        #expect(store.selection == .classic)
        await choose(options.theme, .liquidGlass)
        let expected: TerminalInterfaceTheme = supportsLiquidGlass ? .liquidGlass : .classic
        #expect(store.selection == expected)
        #expect(sidebar.mode == .workspace)
        controller.toggleTerminalSidebar(nil)
        #expect(!sidebar.isVisible)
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
