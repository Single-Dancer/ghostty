import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceContextTitleTests {
    @Test(arguments: [false, true])
    func longTitleFitsBesideWorkspaceAndExpandsInLightMode(customFont: Bool) throws {
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 300),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let model = TerminalSidebarModel()
        model.current.window = window
        model.refresh()
        model.current.location = .init(id: UUID(), path: nil, pending: true)
        model.setMode(.workspace)
        window.installWorkspaceContext(model)
        let accessory = try #require(window.titlebarAccessoryViewControllers.last?.view)
        if customFont { window.titlebarFont = NSFont(name: "Menlo", size: NSFont.systemFontSize) }
        let title = String(repeating: "搜索优化分词与历史排序", count: 4)
        window.title = title
        let bar = try #require(window.titlebarContainer)
        // An offscreen window does not apply its hosting view's fitting size.
        accessory.setFrameSize(accessory.fittingSize)
        bar.layoutSubtreeIfNeeded()
        let field = try #require(bar.descendants(withClassName: "NSTextField")
            .compactMap { $0 as? NSTextField }
            .first { $0.superview?.className == "NSTitlebarView" })
        let compact = field.convert(field.bounds, to: bar)
        #expect(accessory.bounds.width > 0)
        #expect(compact.width > 0)
        #expect(compact.maxX <= accessory.convert(accessory.bounds, to: bar).minX)
        #expect(window.title == title)

        model.setMode(.light)
        accessory.setFrameSize(accessory.fittingSize)
        bar.layoutSubtreeIfNeeded()
        #expect(accessory.bounds.width == 0)
        #expect(field.frame.width > compact.width)
        #expect(window.title == title)
    }
}
