import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct TerminalWindowOpacityTests {
    private final class RecordingWindow: TerminalWindow {
        var opacityChanges: [Bool] = []

        override var isOpaque: Bool {
            didSet { opacityChanges.append(isOpaque) }
        }
    }

    @Test func regainingFocusKeepsTransparentWindowTranslucent() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = TerminalController(app, withSurfaceTree: .init())
        let window = RecordingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 768, height: 480),
            styleMask: [.titled, .resizable, .miniaturizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        controller.window = window
        defer { window.close() }
        window.isOpaque = false
        window.opacityChanges.removeAll()

        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))

        #expect(!window.opacityChanges.contains(true))
    }
}
