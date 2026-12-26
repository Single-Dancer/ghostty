import AppKit
import Testing
@testable import Ghostty

@MainActor
struct TerminalTabGroupTests {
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
