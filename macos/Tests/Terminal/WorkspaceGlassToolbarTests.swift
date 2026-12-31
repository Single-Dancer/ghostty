import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass))
struct WorkspaceGlassToolbarTests {
    // Loading the app's nib during controller initialization would attach
    // the sidebar to another window and apply the user's theme first.
    private final class ProgrammaticController: TerminalController {
        override var windowNibName: NSNib.Name? { nil }
    }

    private func makeWindow() -> TerminalWindow {
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 768, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    @Test(arguments: [false, true])
    func collapsingWorkspaceKeepsTransparentTabBarUntilLeavingGlass(original: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.classic)
        let window = TransparentTitlebarTerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 768, height: 480),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.titlebarAppearsTransparent = original
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = TerminalController(app, withSurfaceTree: .init())
        controller.window = window
        window.title = "Workspace"
        let sidebar = controller.sidebar
        sidebar.setMode(.workspace)
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let accessories = window.titlebarAccessoryViewControllers
        let visibility = window.titleVisibility
        store.select(.liquidGlass)
        for _ in 0..<2 {
            try #require(sidebar.showsGlassToolbar && window.titlebarAppearsTransparent)
            sidebar.setVisible(false)
            #expect(window.titlebarAppearsTransparent)
            if !original {
                let title = try #require(window.tab.attributedTitle)
                #expect(title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .windowFrameTextColor)
            }
            #expect(window.titleVisibility == visibility)
            #expect(window.titlebarAccessoryViewControllers == accessories)
            #expect(!sidebar.showsGlassToolbar && sidebar.layoutWidth == 0)
            sidebar.setVisible(true)
        }
        sidebar.setVisible(false)
        store.select(.classic)
        #expect(window.titlebarAppearsTransparent == original)
        #expect(window.tab.attributedTitle == nil)

        sidebar.setVisible(true)
        store.select(.liquidGlass)
        sidebar.setMode(.light)
        #expect(window.tab.attributedTitle == nil)
        sidebar.setMode(.workspace)
        sidebar.setVisible(false)
        sidebar.setMode(.light)
        #expect(window.tab.attributedTitle == nil)
        #expect(window.titlebarAppearsTransparent == original)
        #expect(window.titlebarAccessoryViewControllers == accessories)
    }

    @Test(
        .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate },
        arguments: [false, true]
    )
    func inheritedHiddenWorkspaceUsesGlassBeforeFirstReveal(original: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.liquidGlass)
        let source = TerminalSidebarModel()
        source.applyLayout(mode: .workspace, visible: false, lightTabPosition: .top)
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = ProgrammaticController(app, withSurfaceTree: .init())
        let sidebar = controller.sidebar
        sidebar.inheritLayout(from: source)
        let window = TransparentTitlebarTerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 768, height: 480),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        controller.window = window
        defer { controller.window?.close() }
        try #require(sidebar.current.window == nil && window.terminalController === controller)
        window.title = "Workspace"
        window.titlebarAppearsTransparent = original
        let visibility = window.titleVisibility
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)

        func checkHiddenWorkspace(_ stage: Comment) {
            #expect(sidebar.mode == .workspace && sidebar.theme == .liquidGlass, stage)
            #expect(!sidebar.isPresented && !sidebar.showsGlassToolbar, stage)
            #expect(window.titleVisibility == visibility, stage)
            #expect(window.titlebarAppearsTransparent, stage)
            if original {
                #expect(window.tab.attributedTitle == nil, stage)
            } else {
                #expect(window.tab.attributedTitle?.string == window.title, stage)
            }
        }
        checkHiddenWorkspace("Attaching a new tab in a collapsed workspace")
        store.select(.classic)
        #expect(window.titlebarAppearsTransparent == original)
        #expect(window.tab.attributedTitle == nil)
        store.select(.liquidGlass)
        checkHiddenWorkspace("Switching back from Classic while collapsed")

        // Merging a compact window with top tabs does not change visibility.
        sidebar.setMode(.light)
        #expect(window.titlebarAppearsTransparent == original)
        #expect(window.tab.attributedTitle == nil)
        sidebar.inheritLayout(from: source)
        checkHiddenWorkspace("Inheriting a collapsed workspace from compact top tabs")
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func restoresLatestToolbarAfterNonNativeFullscreen() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.classic)
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = TerminalController(app, withSurfaceTree: .init())
        let window = makeWindow()
        defer { window.close() }
        controller.window = window
        let sidebar = controller.sidebar
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let original = window.titlebarAccessoryViewControllers
        let visibility = window.titleVisibility
        let transparent = window.titlebarAppearsTransparent
        window.title = "Workspace"
        window.representedURL = FileManager.default.temporaryDirectory
        let iconHidden = try #require(window.standardWindowButton(.documentIconButton)).isHidden
        let originalStyle = window.toolbarStyle
        let originalFrame = window.frame

        // Use the same restoration path as a real exit, without hiding the menu bar or Dock.
        func fullscreen(_ changes: () -> Void) throws {
            let saved = try #require(NonNativeFullscreen.SavedState(window))
            window.styleMask.remove([.titled, .resizable])
            controller.fullscreenDidChange()
            #expect(!sidebar.showsGlassToolbar)
            changes()
            #expect(!sidebar.showsGlassToolbar)
            saved.restoreWindow(window)
            controller.fullscreenDidChange()
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            #expect(window.frame == originalFrame)
        }

        try fullscreen { store.select(.liquidGlass) }
        #expect(sidebar.showsGlassToolbar)
        #expect(window.titlebarAccessoryViewControllers.count == original.count + 2)
        let controls = try #require(window.workspaceControls)
        let compact = try #require(window.toolbar)
        try fullscreen {
            sidebar.setVisible(false)
            store.select(.classic)
            sidebar.setVisible(true)
            store.select(.liquidGlass)
        }
        #expect(sidebar.showsGlassToolbar)
        #expect(window.workspaceControls === controls)
        #expect(window.toolbar === compact)
        #expect(window.titlebarAccessoryViewControllers.count == original.count + 2)
        #expect(window.titleVisibility == .hidden)
        try fullscreen { sidebar.setVisible(false) }
        #expect(!sidebar.showsGlassToolbar)
        #expect(window.titlebarAccessoryViewControllers == original)
        try fullscreen { sidebar.setVisible(true) }
        #expect(sidebar.showsGlassToolbar)
        try fullscreen { store.select(.classic) }
        #expect(!sidebar.showsGlassToolbar)
        #expect(window.workspaceControls == nil)
        #expect(window.toolbar == nil && window.toolbarStyle == originalStyle)
        #expect(window.standardWindowButton(.documentIconButton)?.isHidden == iconHidden)
        #expect(window.titlebarAccessoryViewControllers == original)
        #expect(window.titleVisibility == visibility)
        #expect(window.titlebarAppearsTransparent == transparent)
    }

    @Test func searchStaysAlignedWhenWindowControlsMove() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = makeWindow()
        defer { window.close() }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.liquidGlass)
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let leading = try #require(window.titlebarAccessoryViewControllers.first {
            $0.layoutAttribute == .left
        }?.view as? NSStackView)
        let search = try #require(leading.arrangedSubviews.dropFirst().first)
        let title = try #require(leading.arrangedSubviews.dropFirst(2).first)
        let searchEdge = sidebar.glassColumnWidth - 11
        let expectedSearch = CGRect(x: searchEdge - 28, y: 6, width: 28, height: 28)

        func checkAlignment() throws -> CGFloat {
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            let titlebar = try #require(window.titlebarContainer)
            let searchFrame = search.convert(search.bounds, to: titlebar)
            let titleFrame = title.convert(title.bounds, to: titlebar)
            #expect(searchFrame == expectedSearch)
            #expect(!titleFrame.isEmpty && !title.isHiddenOrHasHiddenAncestor)
            #expect(titleFrame.minX == searchEdge)
            #expect(titleFrame.midY == titlebar.bounds.midY)
            return leading.convert(leading.bounds, to: titlebar).minX
        }

        // Change the space reserved for traffic lights without switching Spaces during tests.
        let original = try checkAlignment()
        let style = window.styleMask
        window.styleMask.remove([.closable, .miniaturizable, .resizable])
        #expect(try checkAlignment() < original)
        window.styleMask = style
        #expect(try checkAlignment() == original)
    }

    @Test func pendingBellFitsBeforeSearchAndLeavesTheGapDraggable() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = makeWindow()
        defer { window.close() }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.liquidGlass)
        let model = TerminalSidebarModel()
        model.setMode(.workspace)
        model.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let leading = try #require(window.titlebarAccessoryViewControllers.first {
            $0.layoutAttribute == .left
        }?.view as? NSStackView)
        let area = try #require(leading.arrangedSubviews.first)
        let bell = try #require(area.subviews.last)
        let search = try #require(leading.arrangedSubviews.dropFirst().first)
        for width in [CGFloat(236), 172, 200] {
            model.resize(to: width)
            // Allow the titlebar to publish the available space after AppKit layout.
            for _ in 0..<50 {
                window.contentView?.superview?.layoutSubtreeIfNeeded()
                if model.pendingFitsInTitlebar && bell.bounds.width == 28 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(bell.convert(bell.bounds, to: leading) == search.frame.offsetBy(dx: -34, dy: 0))
            #expect(!bell.mouseDownCanMoveWindow)
            let gap = NSPoint(x: search.frame.minX - 3, y: search.frame.midY)
            let hit = try #require(leading.hitTest(leading.convert(gap, to: leading.superview)))
            #expect(hit.mouseDownCanMoveWindow)
        }
        model.setMode(.light)
        for _ in 0..<50 where !bell.bounds.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(bell.bounds.isEmpty)
    }

    @Test(arguments: [CGFloat(315), 320, 350, 352])
    func narrowWindowKeepsSearchClearOfToolbarActions(width: CGFloat) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = makeWindow()
        defer { window.close() }
        window.setContentSize(NSSize(width: width, height: 480))
        // Programmatic windows skip the accessories installed by awakeFromNib.
        let viewModel = TerminalWindow.ViewModel()
        let zoom = NSHostingView(rootView: TerminalWindow.ResetZoomAccessoryView(viewModel: viewModel, action: {}))
        let updates = UpdateViewModel()
        let update = NonDraggableHostingView(rootView: TerminalWindow.UpdateAccessoryView(
            viewModel: viewModel, model: updates
        ))
        for (accessory, view) in [(NSTitlebarAccessoryViewController(), zoom as NSView), (window.updateAccessory, update)] {
            accessory.layoutAttribute = .right
            accessory.view = view
            window.addTitlebarAccessoryViewController(accessory)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.liquidGlass)
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let groups = window.titlebarAccessoryViewControllers.filter { $0.view is NSStackView }
        let leading = try #require(groups.first { $0.layoutAttribute == .left }?.view as? NSStackView)
        let trailing = try #require(groups.first { $0.layoutAttribute == .right }?.view as? NSStackView)
        let search = try #require(leading.arrangedSubviews.dropFirst().first)
        let titlebar = try #require(window.titlebarContainer)
        func checkSearch() throws -> CGFloat {
            titlebar.superview?.layoutSubtreeIfNeeded()
            let frame = search.convert(search.bounds, to: titlebar)
            #expect(frame.width == search.fittingSize.width)
            #expect(frame.maxX < trailing.convert(trailing.bounds, to: titlebar).minX)
            let point = NSPoint(x: frame.maxX - 4, y: frame.midY)
            let hit = try #require(titlebar.hitTest(titlebar.convert(point, to: titlebar.superview)))
            #expect(hit === search || hit.isDescendant(of: search))
            return frame.maxX
        }

        let normalEdge = try checkSearch()
        let normalPadding = trailing.edgeInsets.right
        viewModel.isSurfaceZoomed = true
        let zoomedEdge = try checkSearch()
        #expect(zoom.frame.width > 0)
        #expect(zoomedEdge < normalEdge)
        // More update padding exhausts the search spacer at 315pt. The gap
        // beside the actions can still shrink without compressing a button.
        viewModel.hasToolbar = true
        #expect(try checkSearch() < zoomedEdge)
        viewModel.hasToolbar = false
        window.orderFront(nil)
        updates.state = .checking(.init(cancel: {}))
        _ = try checkSearch()
        // SwiftUI measures the new label before AppKit applies the narrower hit area.
        for _ in 0..<50 where update.frame.width > 30 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let compactWidth = update.frame.width
        #expect((19...30).contains(compactWidth))
        if width == 315 { try await checkPendingLocation(sidebar, leading: leading, inTitlebar: false) }
        window.setContentSize(NSSize(width: 768, height: 480))
        _ = try checkSearch()
        #expect(update.frame.width > compactWidth)
        if width == 315 { try await checkPendingLocation(sidebar, leading: leading, inTitlebar: true) }
        window.setContentSize(NSSize(width: width, height: 480))
        _ = try checkSearch()
        #expect(update.frame.width == compactWidth)
        if width == 315 { try await checkPendingLocation(sidebar, leading: leading, inTitlebar: false) }
        updates.state = .idle
        viewModel.isSurfaceZoomed = false
        #expect(try checkSearch() == normalEdge)
        #expect(trailing.edgeInsets.right == normalPadding)
        #expect(zoom.frame.width == 0)
    }

    private func checkPendingLocation(
        _ model: TerminalSidebarModel, leading: NSStackView, inTitlebar: Bool
    ) async throws {
        let bell = try #require(leading.arrangedSubviews.first?.subviews.last)
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: model)
            .interfaceLanguage()
            .environment(\.accessibilityEnabled, true)
            .frame(width: model.contentWidth, height: 400))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        // The fallback bell immediately precedes Add Project. When the bell returns
        // to the titlebar, the same point should hit Workspace Snapshots again.
        let center = CGPoint(x: model.contentWidth - model.workspaceRowInset - 48, y: 16)
        let point = window.convertPoint(toScreen: host.convert(center, to: nil))
        let count = WorkspacePendingCenter.shared.snapshot.pending.count
        let label = inTitlebar ? localized("Workspace Snapshots") : localized("Pending, \(count)")
        // The titlebar reports available space on the next main queue turn.
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(10))
            leading.superview?.layoutSubtreeIfNeeded()
            host.layoutSubtreeIfNeeded()
            if model.pendingFitsInTitlebar == inTitlebar && bell.bounds.isEmpty != inTitlebar { break }
        }
        #expect(model.pendingFitsInTitlebar == inTitlebar)
        #expect(bell.bounds.isEmpty == !inTitlebar)
        let button = try #require(host.accessibilityHitTest(point) as AnyObject?)
        #expect(button.accessibilityLabel?() == label)
        if inTitlebar {
            let center = NSPoint(x: bell.bounds.midX, y: bell.bounds.midY)
            let hit = try #require(leading.hitTest(bell.convert(center, to: leading.superview)))
            #expect(hit === bell || hit.isDescendant(of: bell))
        }
    }

    @Test(arguments: TerminalInterfaceTheme.allCases)
    func rightAccessoriesAllowDraggingOutsideButtonTargets(theme: TerminalInterfaceTheme) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(theme)
        let window = makeWindow()
        defer { window.close() }
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let titlebar = try #require(window.titlebarContainer)
        let controls = try #require(window.displayOptionsView)
        let clock = try #require(window.titlebarAccessoryViewControllers.first {
            $0.layoutAttribute == .right && $0.view !== controls && !($0.view is NSStackView)
        }?.view)
        try ControlFeedbackProbe(host: controls).wait("Waiting for both titlebar accessories to lay out") {
            titlebar.superview?.layoutSubtreeIfNeeded()
            return controls.bounds.width == TerminalDisplayOptions.accessoryWidth && clock.bounds.width == TimelineClock.width
        }

        func check(_ host: NSView, centers: [CGFloat], gaps: [CGFloat]) throws {
            func canDrag(_ x: CGFloat, offset: CGFloat = 0) throws -> Bool {
                let position = host.userInterfaceLayoutDirection == .rightToLeft ? host.bounds.maxX - x : x
                let point = NSPoint(x: position, y: host.bounds.midY + offset)
                try #require(host.bounds.contains(point))
                let hit = try #require(titlebar.hitTest(host.convert(point, to: titlebar.superview)))
                return hit.mouseDownCanMoveWindow
            }
            for center in centers {
                for offset: CGFloat in [-15, 15] {
                    #expect(try canDrag(center, offset: offset))
                }
                for offset: CGFloat in [-13, 0, 13] {
                    #expect(try !canDrag(center, offset: offset))
                    #expect(try !canDrag(center + offset))
                }
            }
            for gap in gaps {
                #expect(try canDrag(gap))
            }
        }

        try check(clock, centers: [14], gaps: [31])
        try check(controls, centers: [14, 48], gaps: [31, 65, 75])
    }

    @Test func onlyToolbarButtonsBlockDragging() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.classic)
        let window = makeWindow()
        defer { window.close() }
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        sidebar.current.title = "Workspace"
        sidebar.current.location = .init(id: UUID(), path: nil, pending: true)
        let original = window.titlebarAccessoryViewControllers
        store.select(.liquidGlass)
        let accessories = window.titlebarAccessoryViewControllers.filter { !original.contains($0) }
        let leading = try #require(accessories.first { $0.layoutAttribute == .left }).view
        let trailing = try #require(accessories.first { $0.layoutAttribute == .right }).view
        let titlebar = try #require(window.titlebarContainer)
        titlebar.superview?.layoutSubtreeIfNeeded()

        func canDrag(_ view: NSView, at x: CGFloat) throws -> Bool {
            let point = NSPoint(x: x, y: view.bounds.midY)
            try #require(view.bounds.contains(point))
            let hit = try #require(titlebar.hitTest(view.convert(point, to: titlebar.superview)))
            return hit.mouseDownCanMoveWindow
        }

        let searchEdge = sidebar.glassColumnWidth - 11 - leading.convert(leading.bounds, to: nil).minX
        #expect(try canDrag(leading, at: 20))
        #expect(try !canDrag(leading, at: searchEdge - 17))
        #expect(try canDrag(leading, at: searchEdge + 60))
        #expect(try canDrag(trailing, at: 60))
        #expect(try !canDrag(trailing, at: trailing.bounds.width - 64))
        #expect(try !canDrag(trailing, at: trailing.bounds.width - 29))
    }
}
