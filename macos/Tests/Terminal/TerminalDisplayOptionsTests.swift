import AppKit
import SwiftUI
import Testing
@testable import Ghostty

// A click in another display-controls test can dismiss the popover being measured.
@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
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
        await waitForDeferredSelection()
    }

    private func waitForDeferredSelection() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func changingPreferenceStoresReloadsOnlyImplicitLayoutValues() throws {
        let firstSuite = UUID().uuidString
        let secondSuite = UUID().uuidString
        let first = try #require(UserDefaults(suiteName: firstSuite))
        let second = try #require(UserDefaults(suiteName: secondSuite))
        defer {
            first.removePersistentDomain(forName: firstSuite)
            second.removePersistentDomain(forName: secondSuite)
        }
        first.set("top", forKey: "TerminalLightTabPosition")
        second.set("workspace", forKey: "TerminalSidebarMode")
        second.set(212, forKey: "TerminalSidebarWidth.light")
        second.set(284, forKey: "TerminalSidebarWidth.workspace")
        let config = Ghostty.Config(config: nil)
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let sidebar = controller.sidebar
        sidebar.attach(to: window, config: config, defaults: first)
        #expect(sidebar.mode == .light && !sidebar.isVisible && sidebar.lightTabPosition == .top)
        sidebar.loadPreferences(from: second)
        #expect(sidebar.mode == .workspace && sidebar.isVisible && sidebar.lightTabPosition == .left)
        #expect(sidebar.preferredLayoutWidth == 284)
        sidebar.applyLayout(mode: .workspace, visible: false, lightTabPosition: .left)
        sidebar.loadPreferences(from: first)
        #expect(sidebar.mode == .workspace && !sidebar.isVisible && sidebar.lightTabPosition == .left)

        let (light, lightWindow) = try makeWindow()
        defer { lightWindow.close() }
        light.sidebar.attach(to: lightWindow, config: config, defaults: first)
        light.sidebar.setMode(.light)
        light.sidebar.loadPreferences(from: second)
        #expect(light.sidebar.mode == .light && light.sidebar.isVisible && light.sidebar.lightTabPosition == .left)
        #expect(light.sidebar.preferredLayoutWidth == 212)
    }

    @Test func newWindowsRememberOnlyExplicitModeSelections() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = Ghostty.Config(config: nil)
        let (first, firstWindow) = try makeWindow()
        first.sidebar.attach(to: firstWindow, config: config, defaults: defaults)
        #expect(first.sidebar.mode == .light)
        first.setLightTabPosition(.top)
        first.showProjectWorkspace(nil)
        firstWindow.close()

        let (second, secondWindow) = try makeWindow()
        defer { secondWindow.close() }
        second.sidebar.attach(to: secondWindow, config: config, defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(second.sidebar.mode == .workspace && second.sidebar.isVisible)

        let (restored, restoredWindow) = try makeWindow()
        defer { restoredWindow.close() }
        restored.sidebar.applyLayout(mode: .light, visible: true, lightTabPosition: .left)
        restored.sidebar.attach(to: restoredWindow, config: config, defaults: defaults)
        #expect(restored.sidebar.mode == .light && restored.sidebar.isVisible)
        restored.syncMergedSidebars()
        let (fresh, freshWindow) = try makeWindow()
        defer { freshWindow.close() }
        fresh.sidebar.attach(to: freshWindow, config: config, defaults: defaults)
        #expect(fresh.sidebar.mode == .workspace)
        second.showLightSidebar(nil)
        let (last, lastWindow) = try makeWindow()
        defer { lastWindow.close() }
        last.sidebar.attach(to: lastWindow, config: config, defaults: defaults)
        #expect(last.sidebar.mode == .light && !last.sidebar.isVisible)
    }

    @Test(arguments: [TerminalSidebarMode.light, .workspace])
    func timelineClockAlignsWithDisplayControls(mode: TerminalSidebarMode) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (controller, window) = try makeWindow()
        defer { window.close() }
        // The classic titlebar has just the clock and the display controls.
        let store = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: false)
        controller.sidebar.setMode(mode)
        controller.sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        // Layout the titlebar offscreen so the test does not change key windows.
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let controls = try #require(window.displayOptionsView)
        let clock = try #require(window.titlebarAccessoryViewControllers.first {
            $0.layoutAttribute == .right && $0.view !== controls
        }?.view)
        let bar = try #require(window.titlebarContainer)
        let displayFrame = controls.convert(controls.bounds, to: bar)
        let clockFrame = clock.convert(clock.bounds, to: bar)
        try #require(displayFrame.height > 0 && clockFrame.height > 0)
        if #available(macOS 26.0, *) {
            #expect(displayFrame.height == 32)
        } else {
            #expect(displayFrame.height == 28)
        }
        #expect(displayFrame.midY == bar.bounds.midY)
        #expect(clockFrame.midY == displayFrame.midY)
        #expect(clockFrame.height == displayFrame.height)
        #expect(clockFrame.maxX == displayFrame.minX)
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
        func clickButton(at offset: CGFloat) throws {
            let leading = controls.bounds.midX - TerminalDisplayOptions.accessoryWidth / 2
            let point = NSPoint(x: leading + offset, y: controls.bounds.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                window.sendEvent(event)
            }
        }

        for visible in [false, true] {
            try clickButton(at: 14)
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

        let optionsCenter: CGFloat = 48
        if #available(macOS 26.0, *) {
            // AppKit leaves another five points outside the accessory.
            let trailingInset = host.fittingSize.width - (optionsCenter + 14)
            #expect((16...20).contains(trailingInset))
        }
        try clickButton(at: optionsCenter)
        #expect(sidebar.showsDisplayOptions)
        #expect(sidebar.isVisible)
        sidebar.showsDisplayOptions = false
    }

    private func pickers(in view: NSView) -> [NSSegmentedControl] {
        if let picker = view as? NSSegmentedControl { return [picker] }
        return view.subviews.flatMap { pickers(in: $0) }
    }

    @available(macOS 26.0, *)
    @Test(arguments: TerminalInterfaceTheme.supportsLiquidGlass ? TerminalInterfaceTheme.allCases : [.classic])
    func displayOptionsPopoverClearsItsButtonWhenFlipped(theme: TerminalInterfaceTheme) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(theme)
        let screen = try #require(NSScreen.screens.first).visibleFrame

        func check(rightInset: CGFloat, nearBottom: Bool) async throws {
            let (controller, window) = try makeWindow()
            let sidebar = controller.sidebar
            defer {
                sidebar.showsDisplayOptions = false
                window.close()
            }
            sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
            try #require(sidebar.theme == theme)
            let controls = try #require(window.displayOptionsView)
            // AppKit can constrain the initial frame when ordering a window on screen.
            window.orderFront(nil)
            await waitForDeferredSelection()
            let top = nearBottom ? screen.minY + 100 : screen.maxY - 20
            window.setFrameTopLeftPoint(NSPoint(x: screen.maxX - rightInset - window.frame.width, y: top))
            try #require(abs(window.frame.maxY - top) <= 1)
            // AppKit positions the accessory in the window's frame view. Its
            // screen origin can still change while the popover is appearing.
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            var button: NSPoint {
                let center = controls.convert(NSPoint(x: 48, y: controls.bounds.midY), to: nil)
                return window.convertPoint(toScreen: center)
            }

            // SwiftUI's popover isn't necessarily a child of its presenting window.
            let existing = Set(NSApp.windows.filter(\.isVisible))
            var panel: NSWindow?
            sidebar.showsDisplayOptions = true
            for _ in 0..<100 where panel == nil {
                try await Task.sleep(for: .milliseconds(20))
                panel = NSApp.windows.first { candidate in
                    guard candidate.isVisible, !existing.contains(candidate),
                          candidate.frame.insetBy(dx: 0, dy: -28).contains(button),
                          let view = candidate.contentView else { return false }
                    return pickers(in: view).contains {
                        $0.segmentCount == 2 && $0.label(forSegment: 0) == localized("Compact") &&
                            $0.label(forSegment: 1) == localized("Standard")
                    }
                }
            }
            let popover = try #require(panel)
            let titleHeight: CGFloat = theme == .liquidGlass ? 40 : 32
            #expect(window.frame.maxY - button.y == titleHeight / 2)
            let frameView = try #require(popover.contentView?.superview)
            #expect(frameView.hitTest(popover.convertPoint(fromScreen: button)) == nil)
            // Allow one point for AppKit screen-grid rounding.
            if nearBottom {
                #expect(popover.frame.minY >= button.y + 14 - 1)
            } else {
                #expect(popover.frame.maxY <= button.y - 14 + 1)
            }
            if rightInset > 0 { #expect(abs(popover.frame.midX - button.x) <= 1) }
        }

        try await check(rightInset: 180, nearBottom: false)
        try await check(rightInset: 0, nearBottom: false)
        try await check(rightInset: 0, nearBottom: true)
    }

    private struct DisplayOptionsPanel: View {
        @ObservedObject var sidebar: TerminalSidebarModel
        let store: TerminalThemeStore
        let recordTitles: ([NSRect]) -> Void

        var body: some View {
            TerminalDisplayOptions(model: sidebar, store: store).optionRows
                .font(.system(size: 14, weight: .medium))
                .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                    GeometryReader { geometry in
                        let frames = layouts.flatMap { anchored in
                            let origin = geometry[anchored.origin]
                            return anchored.layout.map { $0.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y) }
                        }
                        Color.clear.onChange(of: frames, initial: true) { recordTitles(frames) }
                    }
                }
        }
    }

    @Test(arguments: [InterfaceLanguage.simplifiedChinese, .traditionalChinese, .english], [false, true])
    func modePickerKeepsItsSizeAndPositionAcrossModeChanges(
        language: InterfaceLanguage,
        supportsLiquidGlass: Bool
    ) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: supportsLiquidGlass)
        let (controller, window) = try makeWindow()
        defer { window.close() }
        let sidebar = controller.sidebar
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        var titleFrames: [NSRect] = []
        let panel = DisplayOptionsPanel(sidebar: sidebar, store: store) { titleFrames = $0 }
        let host = NSHostingController(rootView: panel.environment(\.locale, language.locale))
        let bundle = language.bundle

        func frame(of picker: NSSegmentedControl) -> NSRect {
            picker.convert(picker.bounds, to: host.view)
        }

        // The open popover proposes its previous size when the tabs row comes back.
        func layout(in proposal: NSSize, mode: TerminalSidebarMode) throws -> (picker: NSSegmentedControl, frame: NSRect) {
            host.view.setFrameSize(host.sizeThatFits(in: proposal))
            host.view.layoutSubtreeIfNeeded()
            let controls = pickers(in: host.view).sorted { frame(of: $0).minY < frame(of: $1).minY }
            let rows = controls.map { picker in
                (0..<picker.segmentCount).compactMap { picker.label(forSegment: $0) }
            }
            var keys = [["Compact", "Standard"]]
            if mode == .light { keys.append(["Left Sidebar", "Top Bar"]) }
            if supportsLiquidGlass { keys.append(["Classic", "Liquid Glass"]) }
            let expected = keys.map { row in row.map { bundle.localizedString(forKey: $0, value: nil, table: nil) } }
            #expect(rows == expected)
            let picker = try #require(controls.first)
            #expect(sidebar.mode == mode)
            #expect(picker.selectedSegment == (mode == .light ? 0 : 1))
            let bounds = frame(of: picker)
            // Hidden sizing labels also contribute layouts. Only compare text on the mode row.
            let titles = titleFrames.filter { $0.minY <= bounds.midY && bounds.midY <= $0.maxY }
            let title = try #require(titles.max(by: { $0.maxX < $1.maxX }))
            #expect(title.maxX < bounds.minX)
            return (picker, bounds)
        }

        var current = try layout(in: NSSize(width: 400, height: 400), mode: .light)
        let initial = current.frame
        let compactSize = host.view.frame.size
        for mode in [TerminalSidebarMode.workspace, .light, .workspace, .light] {
            let picker = current.picker
            picker.selectedSegment = mode == .light ? 0 : 1
            try #require(picker.sendAction(picker.action, to: picker.target))
            await waitForDeferredSelection()
            current = try layout(in: host.view.frame.size, mode: mode)
            #expect(current.frame == initial)
            #expect(host.view.frame.width == compactSize.width)
            if mode == .light {
                #expect(host.view.frame.height == compactSize.height)
            } else {
                #expect(host.view.frame.height < compactSize.height)
            }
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
        restored.sidebar.applyLayout(mode: .light, visible: true, lightTabPosition: .left)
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
