import AppKit
import Testing
@testable import Ghostty

@MainActor
struct TerminalTabGroupTests {
    private final class RecordingWindow: TerminalWindow {
        var shortcutUpdates = 0
        override var keyEquivalent: String? {
            didSet { shortcutUpdates += 1 }
        }
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func keyboardLayoutChangeUpdatesEachTabOncePerNotification() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var controllers: [TerminalController] = []
        var windows: [RecordingWindow] = []
        defer { windows.forEach { $0.close() } }

        for count in [3, 2] {
            let identifier = UUID().uuidString
            var group: [RecordingWindow] = []
            for _ in 0..<count {
                let controller = TerminalController(app, withSurfaceTree: .init())
                let window = RecordingWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 600, height: 240),
                    styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
                )
                window.isReleasedWhenClosed = false
                window.tabbingIdentifier = identifier
                controller.window = window
                controllers.append(controller)
                windows.append(window)
                group.append(window)
            }
            TerminalController.restoreTabOrder(group)
            try #require(group.first?.tabbedWindows?.count == count)
        }

        try #require(controllers.allSatisfy { TerminalController.all.contains($0) })
        windows.forEach { $0.shortcutUpdates = 0 }
        withExtendedLifetime(controllers) {
            for count in 1...2 {
                NotificationCenter.default.post(name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
                #expect(windows.map(\.shortcutUpdates) == Array(repeating: count, count: windows.count))
            }
        }
    }

    @Test(
        .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate },
        arguments: [NSUserInterfaceLayoutDirection.leftToRight, .rightToLeft]
    )
    func tabAccessoryKeepsShortcutAlignmentWhenZoomChanges(direction: NSUserInterfaceLayoutDirection) throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = TerminalController(app, withSurfaceTree: .init())
        let window = try #require(controller.window as? TerminalWindow)
        defer { window.close() }
        let accessory = try #require(window.tab.accessoryView)
        accessory.userInterfaceLayoutDirection = direction
        let label = try #require(accessory.subviews.compactMap { $0 as? NSTextField }.first)

        for shortcut in ["⌘1", "⇧⌘9", ""] {
            window.keyEquivalent = shortcut
            #expect(label.stringValue == shortcut + " ")
            let text = label.intrinsicContentSize
            let normal = NSSize(width: text.width + 10, height: text.height)
            for zoomed in [false, true, false] {
                window.surfaceIsZoomed = zoomed
                let size = NSSize(width: normal.width + (zoomed ? 24 : 0), height: zoomed ? 20 : normal.height)
                // AppKit moves the strip to each incoming window. The accessory
                // must be measurable before that window lays out its tab bar.
                #expect(accessory.intrinsicContentSize == size)
                accessory.setFrameSize(size)
                accessory.layoutSubtreeIfNeeded()
                let alignment = label.alignmentRect(forFrame: label.frame)
                #expect(alignment.size == text)
                #expect(alignment.midY == size.height / 2)
                let rtl = direction == .rightToLeft
                #expect(rtl ? alignment.maxX == size.width - 10 : alignment.minX == 10)
                let reset = accessory.subviews.compactMap { $0 as? NSButton }.first { !$0.isHidden }
                #expect((reset != nil) == zoomed)
                if let reset {
                    #expect(reset.frame == NSRect(x: rtl ? 0 : size.width - 20, y: 0, width: 20, height: 20))
                    #expect(reset.action == #selector(TerminalController.splitZoom(_:)))
                    #expect(reset.target === controller)
                    let center = NSPoint(x: reset.frame.midX, y: reset.frame.midY)
                    #expect(accessory.hitTest(accessory.convert(center, to: accessory.superview)) === reset)
                    // The inline title editor temporarily hides the button.
                    reset.isHidden = true
                    #expect(accessory.intrinsicContentSize == size)
                    reset.isHidden = false
                }
                window.tabColor = zoomed ? .blue : .none
                #expect(accessory.intrinsicContentSize == size)
            }
        }
    }

    @Test(arguments: [2, 3, 5])
    func restoringClosedWindowPreservesTabOrder(count: Int) throws {
        let identifier = UUID().uuidString
        let windows = (0..<count).map { _ in
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 240),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.tabbingIdentifier = identifier
            return window
        }
        defer { windows.forEach { $0.close() } }

        TerminalController.restoreTabOrder(windows)

        let group = try #require(windows.first?.tabGroup)
        #expect(group.windows == windows)
    }
}
