import AppKit
import SwiftUI
import Testing
@testable import Ghostty

/// Injected into the isolated test target only by macos-capture.
@MainActor
struct CaptureTitlebarTests {
    private let directory = URL(fileURLWithPath: "CAPTURE_DIR")

    // Skip the nib and shared workspace preferences. toggleFullscreen initializes
    // the native style and routes the actual AppKit notifications to this controller.
    private final class CaptureController: TerminalController {
        override var windowNibName: NSNib.Name? { nil }
        private(set) var completedFullscreen: Bool?

        override func fullscreenDidChange() {
            super.fullscreenDidChange()
            completedFullscreen = fullscreenStyle?.isFullscreen
        }

        func transition(to fullscreen: Bool) async throws {
            completedFullscreen = nil
            toggleFullscreen(mode: .native)
            let deadline = ProcessInfo.processInfo.systemUptime + 8
            while completedFullscreen == nil && ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(40))
            }
            try #require(completedFullscreen == fullscreen, "Native fullscreen transition did not complete")
        }
    }

    @Test func capture() async throws {
        try #require(TerminalInterfaceTheme.supportsLiquidGlass)
        guard #available(macOS 27, *) else { return }
        for width: CGFloat in [1100, 768, 390] {
            try await capture(width: width, dark: true)
        }
        try await capture(width: 768, dark: false)
    }

    @available(macOS 27, *)
    private func capture(width: CGFloat, dark: Bool) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let screen = try #require(NSScreen.screens.first)
        let frame = CGRect(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.maxY - 400,
                           width: width, height: 360)
        try #require(screen.visibleFrame.contains(frame), "The requested window needs more visible screen space")
        let fullscreen = width == 1100 && FileManager.default.fileExists(atPath: directory.appendingPathComponent("fullscreen").path)
        let mask: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
        let window: TerminalWindow
        let controller: CaptureController?
        if fullscreen {
            window = TransparentTitlebarTerminalWindow(contentRect: frame, styleMask: mask, backing: .buffered, defer: false)
            window.collectionBehavior = [.fullScreenPrimary]
            let app = try #require(NSApp.delegate as? AppDelegate).ghostty
            controller = CaptureController(app, withSurfaceTree: .init())
            controller?.window = window
        } else {
            window = TerminalWindow(contentRect: frame, styleMask: mask, backing: .buffered, defer: false)
            controller = nil
        }
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.backgroundColor = dark ? NSColor(srgbRed: 0.38, green: 0.42, blue: 0.51, alpha: 1)
            : NSColor(srgbRed: 0.84, green: 0.86, blue: 0.92, alpha: 1)
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.liquidGlass)
        let model = controller?.sidebar ?? TerminalSidebarModel()
        model.setMode(.workspace)
        model.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        window.setFrame(frame, display: true)
        let content = try #require(window.contentView)
        content.superview?.layoutSubtreeIfNeeded()
        let titleHeight = content.bounds.height - window.contentLayoutRect.maxY
        let wallpaper = NSImageView(frame: CGRect(x: 0, y: -120, width: 768, height: 480))
        let image = try #require(NSImage(contentsOf: directory.appendingPathComponent("wallpaper.png")))
        wallpaper.image = image
        wallpaper.imageScaling = .scaleProportionallyUpOrDown
        wallpaper.imageAlignment = .alignTop
        content.addSubview(wallpaper)
        let backdrop = WorkspaceGlassBackdrop(frame: content.bounds)
        content.addSubview(backdrop)
        backdrop.update(sidebarWidth: model.glassColumnWidth, titleHeight: titleHeight,
                        background: window.backgroundColor.withAlphaComponent(0.86), scale: window.backingScaleFactor)
        let sidebar = NSHostingView(rootView: TerminalWorkspaceView(model: model, catalog: WorkspaceCatalog(defaults: defaults))
            .foregroundStyle(model.foreground).interfaceLanguage())
        sidebar.frame = CGRect(x: 0, y: 0, width: model.glassColumnWidth, height: content.bounds.height - titleHeight - 4)
        content.addSubview(sidebar)

        NSApp.setActivationPolicy(.regular)
        window.level = .statusBar
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        try String(ProcessInfo.processInfo.processIdentifier).write(to: directory.appendingPathComponent("pid"),
                                                                   atomically: true, encoding: .utf8)
        window.makeKeyAndOrderFront(nil)
        let search = try await waitForSearch(in: window, frame: frame)
        let probe = ControlFeedbackProbe(host: search)
        let center = search.bounds.midX
        let prefix = "\(dark ? "dark" : "light")-\(Int(width))"
        try await save(window, name: prefix + "-idle")
        try probe.hover(true, x: center)
        try await save(window, name: prefix + "-hover")
        try probe.send(.leftMouseDown, x: center)
        try await save(window, name: prefix + "-pressed")
        try probe.cancelPress()
        try probe.hover(false, x: center)
        try await save(window, name: prefix + "-cancel")
        guard let controller else { return }
        window.level = .normal
        try await controller.transition(to: true)
        try #require(window.styleMask.contains(.fullScreen))
        try await save(window, name: "fullscreen-idle")
        try await controller.transition(to: false)
        window.level = .statusBar
        try #require(!window.styleMask.contains(.fullScreen) && window.frame == frame)
        try await save(window, name: "restored-1100-idle")
    }

    private func waitForSearch(in window: NSWindow, frame: CGRect) async throws -> NSView {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var search: NSView?
        let activated = directory.appendingPathComponent("activated")
        var readySince: TimeInterval?
        repeat {
            try await Task.sleep(nanoseconds: 40_000_000)
            guard FileManager.default.fileExists(atPath: activated.path), NSApp.isActive, window.isVisible,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier else {
                readySince = nil
                continue
            }
            if !window.isKeyWindow {
                readySince = nil
                window.makeKeyAndOrderFront(nil)
                continue
            }
            // Activation can briefly make the app's startup window key again.
            let now = ProcessInfo.processInfo.systemUptime
            if readySince == nil { readySince = now }
            guard let readySince, now - readySince >= 0.5 else { continue }
            let leading = window.titlebarAccessoryViewControllers.first { $0.layoutAttribute == .left && $0.view is NSStackView }
            guard let stack = leading?.view as? NSStackView else { continue }
            stack.layoutSubtreeIfNeeded()
            guard window.frame == frame, let button = stack.arrangedSubviews.dropFirst().first,
                  button.window === window, !button.isHiddenOrHasHiddenAncestor, !button.visibleRect.isEmpty else { continue }
            search = button
            break
        } while ProcessInfo.processInfo.systemUptime < deadline
        return try #require(search, "Timed out waiting for the active key window and visible search button")
    }

    // Fullscreen can move the titlebar into a separate window. Measure both
    // groups from the main window's sides and the actual titlebar's top.
    private func geometry(_ window: TerminalWindow) throws -> [String: [CGFloat]] {
        let controls = try #require(window.displayOptionsView)
        let host = try #require(controls.window)
        try #require(host.isVisible && host.frame.minX == window.frame.minX)
        try #require(host === window || (window.styleMask.contains(.fullScreen) && host.parent === window))
        let accessories = window.titlebarAccessoryViewControllers
        let leading = try #require(accessories.first { $0.layoutAttribute == .left }?.view as? NSStackView)
        let trailing = try #require(accessories.first { $0.layoutAttribute == .right && $0.view is NSStackView }?.view as? NSStackView)
        let clock = try #require(accessories.first {
            $0.layoutAttribute == .right && $0.view !== controls && $0.view !== trailing
        }?.view)
        try #require(leading.arrangedSubviews.count == 3)
        let search = leading.arrangedSubviews[1]
        let title = leading.arrangedSubviews[2]
        let actions = try #require(trailing.arrangedSubviews.last)
        func position(_ view: NSView, fromRight: Bool = false) throws -> [CGFloat] {
            try #require(view.window === host && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty)
            let rect = host.convertToScreen(view.convert(view.bounds, to: nil))
            let offset = fromRight ? window.frame.maxX - rect.maxX : rect.minX - window.frame.minX
            return [offset, host.frame.maxY - rect.maxY, rect.width, rect.height]
        }
        return try ["search": position(search), "title": position(title), "actions": position(actions, fromRight: true),
                    "clock": position(clock, fromRight: true), "display": position(controls, fromRight: true)]
    }

    private func verifiedFrame(_ window: TerminalWindow) throws -> CGRect {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        try #require(session?[kCGSessionOnConsoleKey] as? Bool == true)
        try #require(session?["CGSSessionScreenIsLocked"] as? Bool != true)
        try #require(NSApp.isActive && window.isKeyWindow && window.isVisible, "Test window lost focus")
        try #require(NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier)
        let screen = try #require(NSScreen.screens.first)
        let fullscreen = window.styleMask.contains(.fullScreen)
        let available = fullscreen ? screen.frame : screen.visibleFrame
        try #require(window.screen == screen && available.contains(window.frame))
        let windows = try #require(CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]])
        let index = try #require(windows.firstIndex { $0[kCGWindowNumber as String] as? Int == window.windowNumber })
        try #require(windows[index][kCGWindowOwnerPID as String] as? Int32 == ProcessInfo.processInfo.processIdentifier)
        func rect(_ entry: [String: Any]) throws -> CGRect {
            let bounds = try #require(entry[kCGWindowBounds as String] as? [String: CGFloat])
            return CGRect(x: try #require(bounds["X"]), y: try #require(bounds["Y"]),
                          width: try #require(bounds["Width"]), height: try #require(bounds["Height"]))
        }
        var frame = try rect(windows[index])
        try #require(frame.size == window.frame.size && frame == frame.integral)
        // Showing the system menu moves the whole fullscreen toolbar down.
        // Exclude the menu itself from both the screenshot and occlusion check.
        if fullscreen, let host = window.displayOptionsView?.window, host.parent === window {
            let offset = window.frame.maxY - host.frame.maxY
            let menuHeight = NSApp.mainMenu?.menuBarHeight ?? 0
            try #require(offset == 0 || (NSMenu.menuBarVisible() && offset > 0 && offset <= menuHeight))
            frame.origin.y += offset
            frame.size.height -= offset
            try #require(frame == frame.integral && frame.height >= 64)
        }
        for entry in windows.prefix(index) {
            // WindowServer's cursor layers are omitted by screencapture without -C.
            if entry[kCGWindowLayer as String] as? Int32 == CGWindowLevelForKey(.cursorWindow) { continue }
            if fullscreen, let host = window.displayOptionsView?.window, host.parent === window,
               entry[kCGWindowNumber as String] as? Int == host.windowNumber,
               entry[kCGWindowOwnerPID as String] as? Int32 == ProcessInfo.processInfo.processIdentifier { continue }
            try #require(!rect(entry).intersects(frame), "Another window obscured the test window")
        }
        return frame
    }

    private func save(_ window: TerminalWindow, name: String) async throws {
        // SwiftUI feedback animations and WindowServer glass compositing finish after AppKit layout.
        try await Task.sleep(nanoseconds: 250_000_000)
        let frame = try verifiedFrame(window)
        let positions = window.terminalController is CaptureController && name.hasSuffix("-idle") ? try geometry(window) : nil
        // Keep the rounded corners and everything outside the test window out of the evidence.
        let region = [frame.minX + 18, frame.minY, frame.width - 36, 64].map { String(Int($0)) }.joined(separator: ",")
        let request = "\(name).png \(region)"
        try request.write(to: directory.appendingPathComponent("request"), atomically: true, encoding: .utf8)
        let ready = directory.appendingPathComponent(name + ".png.ready")
        let deadline = Date(timeIntervalSinceNow: 6)
        while !FileManager.default.fileExists(atPath: ready.path) && Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        try #require(FileManager.default.fileExists(atPath: ready.path), "Timed out waiting for the screen capture")
        try #require(verifiedFrame(window) == frame)
        var record: [String: Any] = ["name": name, "pid": ProcessInfo.processInfo.processIdentifier, "window": window.windowNumber,
                                     "region": region, "scale": window.backingScaleFactor, "active": true, "key": true, "covered": false]
        if let positions {
            try #require(geometry(window) == positions, "Titlebar moved during capture")
            record["positions"] = positions
        }
        let line = try JSONSerialization.data(withJSONObject: record)
        try line.write(to: directory.appendingPathComponent(name + ".json"))
    }
}
