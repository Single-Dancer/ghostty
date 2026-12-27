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
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let store = TerminalThemeStore(defaults: defaults, supportsLiquidGlass: false)
        model.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let options = try #require(window.displayOptionsView)
        options.setFrameSize(options.fittingSize)
        model.current.location = .init(id: UUID(), path: nil, pending: true)
        model.setMode(.workspace)
        window.installWorkspaceContext(model)
        let accessory = try #require(window.workspaceContextView)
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
        #expect(options.bounds.width > 0)
        #expect(field.convert(field.bounds, to: bar).maxX <= options.convert(options.bounds, to: bar).minX)
        model.setVisible(false)
        bar.layoutSubtreeIfNeeded()
        #expect(field.convert(field.bounds, to: bar).maxX <= options.convert(options.bounds, to: bar).minX)
        #expect(window.title == title)
    }
}
