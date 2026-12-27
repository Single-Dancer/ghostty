import AppKit
import SwiftUI
import Testing
@testable import Ghostty

#if compiler(>=6.2)
@MainActor
struct WorkspaceGitPreviewGlassTests {
    @Test(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass), arguments: [CGFloat(172), 332])
    func previewAlignsGlassWithFilesAndRestoresTerminalWidth(sidebarWidth: CGFloat) throws {
        guard #available(macOS 27.0, *) else { return }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.liquidGlass)
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 480),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        let config = MockConfig(backgroundBlur: .macosGlassRegular, backgroundColor: .black, backgroundOpacity: 1)
        sidebar.attach(to: window, config: config, themeStore: store, defaults: defaults)
        let container = TerminalViewContainer { Color.clear }
        container.sidebar = sidebar
        window.contentView = container
        container.ghosttyConfigDidChange(config, preferredBackgroundColor: nil)
        sidebar.resize(to: sidebarWidth)
        container.layoutSubtreeIfNeeded()
        let backdrop = try #require(container.subviews.compactMap { $0 as? WorkspaceGlassBackdrop }.first)
        let glass = try #require(backdrop.subviews.compactMap { $0 as? NSGlassEffectView }.first)
        let terminalGlass = try #require(container.glassEffectView)
        let leading = try #require(window.titlebarAccessoryViewControllers.first { $0.layoutAttribute == .left })
        let toolbar = try #require(leading.view as? NSStackView)
        let searchButton = try #require(toolbar.arrangedSubviews.dropFirst().first)
        func checkBoundary(_ expected: CGFloat) {
            window.titlebarContainer?.superview?.layoutSubtreeIfNeeded()
            container.layoutSubtreeIfNeeded()
            #expect(glass.frame.maxX == expected)
            #expect(terminalGlass.frame.minX == expected)
            #expect(searchButton.frame.maxX == expected - 92)
            #expect(sidebar.preferredLayoutWidth == sidebarWidth)
        }

        checkBoundary(sidebarWidth)
        let preview = WorkspaceGitPreview(source: UUID(), directory: FileManager.default.temporaryDirectory)
        sidebar.gitPreview = preview
        container.showGitPreview(NSHostingView(rootView: WorkspaceGitPreviewView(review: preview, sidebar: sidebar)))
        let layout = WorkspaceGitPreviewLayout(width: container.bounds.width, detail: false, hideFiles: false)
        checkBoundary(layout.filesWidth)
        #expect(sidebar.layoutWidth == sidebarWidth)
        sidebar.updateWindowWidth(490)
        checkBoundary(210)
        #expect(sidebar.layoutWidth == min(sidebarWidth, 210))
        sidebar.updateWindowWidth(container.bounds.width)
        checkBoundary(layout.filesWidth)
        container.showGitPreview(nil)
        sidebar.gitPreview = nil
        checkBoundary(sidebarWidth)
    }
}
#endif
