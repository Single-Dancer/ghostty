import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct ControlFeedbackTests {
    @Test func framedIconsRespondAcrossTheirLabelWithoutTakingAdjacentClicks() throws {
        var actions: [String] = []
        let host = NSHostingView(rootView: HStack(spacing: 4) {
            Button { actions.append("search") } label: {
                Image(systemName: "magnifyingglass").frame(width: 24, height: 24)
            }
            Capsule().fill(Color.gray).frame(width: 48, height: 24)
                .contentShape(Capsule())
                .feedbackButton(cornerRadius: 12) { actions.append("keys") }
        }.buttonStyle(.feedback))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        let size = host.intrinsicContentSize

        func click(_ x: CGFloat, _ y: CGFloat, expecting expected: [String]) throws {
            actions.removeAll()
            try probe.send(.leftMouseDown, x: x, y: y)
            #expect(actions.isEmpty)
            #expect(host.intrinsicContentSize == size)
            try probe.send(.leftMouseUp, x: x, y: y)
            #expect(actions == expected, "Unexpected action at (\(x), \(y))")
        }

        try click(3, 12, expecting: ["search"])
        try click(12, 2, expecting: ["search"])
        try click(22, 12, expecting: ["search"])
        try click(26, 12, expecting: []) // Gap between controls.
        try click(30, 2, expecting: []) // Outside the capsule's rounded end.
        try click(30, 12, expecting: ["keys"])
    }

    @Test func resetZoomUsesTheAccessoryButtonWidthButNotItsTrailingInset() throws {
        let model = TerminalWindow.ViewModel()
        model.isSurfaceZoomed = true
        var resets = 0
        let host = NSHostingView(rootView: TerminalWindow.ResetZoomAccessoryView(viewModel: model) { resets += 1 })
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        for column in [CGFloat(1), 19, 24] {
            resets = 0
            try probe.send(.leftMouseDown, x: column, y: 14)
            try probe.send(.leftMouseUp, x: column, y: 14)
            #expect(resets == (column < 20 ? 1 : 0))
        }
    }

    @Test(arguments: [false, true], TerminalInterfaceTheme.supportsLiquidGlass ? TerminalInterfaceTheme.allCases : [.classic])
    func titlebarButtonsHighlightOnlyThePressedControl(disabled: Bool, theme: TerminalInterfaceTheme) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = TerminalSidebarModel()
        let store = TerminalThemeStore(defaults: defaults)
        store.select(theme)
        let host = NSHostingView(rootView: TerminalDisplayOptions(model: model, store: store)
            .disabled(disabled)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        let size = host.intrinsicContentSize
        #expect(TerminalDisplayOptions.buttonSize == CGSize(width: 28, height: 28))
        let stride = TerminalDisplayOptions.buttonSize.width + TerminalDisplayOptions.buttonSpacing
        // Sample inside each button but outside its glyph. Dimming only the
        // symbol leaves the rest of the hit area indistinguishable.
        let columns = [CGFloat(4), stride + 4]
        let idle = try probe.sample(at: columns)
        for index in columns.indices {
            let column = CGFloat(index) * stride + 3
            try probe.hover(true, x: column)
            let hover: [CGFloat]
            if disabled {
                // Negative assertions must span the entire hover animation.
                let deadline = ProcessInfo.processInfo.systemUptime + 0.15
                try probe.wait("Disabled hover observation timed out") {
                    let pixels = try probe.sample(at: columns)
                    try #require(pixels == idle)
                    return ProcessInfo.processInfo.systemUptime >= deadline
                }
                hover = try probe.sample(at: columns)
            } else {
                hover = try probe.waitForStablePixels(
                    "Missing titlebar hover at x=\(column)",
                    read: { try probe.sample(at: columns) },
                    when: { $0[index] < idle[index] }
                )
            }
            #expect(host.intrinsicContentSize == size)
            try probe.send(.leftMouseDown, x: column)
            if !disabled {
                try probe.wait("Missing titlebar press at x=\(column)") {
                    try idle[index] - probe.sample(at: columns)[index] > 0.1
                }
            }
            let pressed = try probe.sample(at: columns)
            #expect(host.intrinsicContentSize == size)
            if disabled {
                #expect(hover == idle)
                #expect(pressed == idle)
            } else {
                #expect(idle[index] > hover[index] && hover[index] > pressed[index])
                #expect(hover[1 - index] == idle[1 - index])
                #expect(idle[index] - pressed[index] > 0.1)
                #expect(pressed[1 - index] == idle[1 - index])
            }
            try probe.cancelPress()
            try probe.hover(false, x: column)
            try probe.waitForIdle(idle, at: columns)
            #expect(!model.showsDisplayOptions)
        }
    }

    @Test(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass))
    func glassSearchDarkensToItsEdgesWithoutAnInnerRing() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.liquidGlass)
        let model = TerminalSidebarModel()
        let window = TerminalWindow(
            contentRect: CGRect(x: -3000, y: -3000, width: 768, height: 480),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        model.setMode(.workspace)
        model.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        window.orderBack(nil)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let leading = window.titlebarAccessoryViewControllers.first { $0.layoutAttribute == .left && $0.view is NSStackView }
        let stack = try #require(leading?.view as? NSStackView)
        let search = try #require(stack.arrangedSubviews.dropFirst().first)
        let probe = ControlFeedbackProbe(host: search)
        let size = search.bounds.size
        #expect(size == CGSize(width: 28, height: 28))
        let titlebar = try #require(window.titlebarContainer)
        #expect(titlebar.bounds.height == 40)
        #expect(search.convert(search.bounds, to: titlebar).midY == titlebar.bounds.midY)

        // The outer two points remain clickable but must not paint outside the glass.
        func shading() throws -> [CGFloat] {
            let bitmap = try probe.snapshot(in: search.bounds)
            let scale = CGFloat(bitmap.pixelsWide) / size.width
            let points: [(CGFloat, CGFloat)] = [(3, 14), (4, 14), (5, 14), (14, 3), (14, 25),
                                                 (1, 14), (27, 14), (14, 1), (14, 27)]
            return try points.map { x, y in
                let color = try #require(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale)))
                return color.alphaComponent * (1 - color.redComponent)
            }
        }

        let idle = try shading()
        try probe.hover(true, x: size.width / 2)
        let hover = try probe.waitForStablePixels("Search did not darken on hover", read: shading) {
            $0[0] > idle[0]
        }
        try probe.hover(false, x: size.width / 2)
        try probe.wait("Search retained hover feedback") { try shading() == idle }

        let edges: [(CGFloat, CGFloat)] = [(1, 14), (14, 14), (27, 14), (14, 1), (14, 27)]
        for (column, row) in edges {
            try probe.send(.leftMouseDown, x: column, y: row)
            let pressed = try shading()
            #expect(pressed[0] > hover[0], "Missed search at (\(column), \(row))")
            #expect(pressed.prefix(5).allSatisfy { abs($0 - pressed[0]) < 0.01 })
            #expect(pressed.suffix(4) == idle.suffix(4))
            #expect(search.bounds.size == size)
            try probe.cancelPress()
            try probe.wait("Search stayed pressed after dragging out") { try shading() == idle }
        }
    }

    @Test(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass))
    func glassSegmentsIncludeTheirMarginsButNotTheDivider() throws {
        var hits: [Int] = []
        let host = NSHostingView(rootView: HStack(spacing: 0) {
            Button { hits.append(0) } label: { Image(systemName: "rectangle.split.2x1").workspaceIconFrame() }
            Divider().frame(height: 14)
            Button { hits.append(1) } label: { Image(systemName: "plus").workspaceIconFrame() }
        }
        .terminalToolbarControl(glass: true)
        .background(Color.white))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        try probe.checkSegmentEdges(segmentWidth: 28) { hits }
    }

    @Test(arguments: TerminalInterfaceTheme.supportsLiquidGlass ? TerminalInterfaceTheme.allCases : [.classic])
    func workspaceHoverAlignsTopLevelRows(theme: TerminalInterfaceTheme) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(theme)
        let model = TerminalSidebarModel()
        let terminal = TerminalWindow(
            contentRect: CGRect(x: 0, y: 0, width: 768, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        terminal.isReleasedWhenClosed = false
        defer { terminal.close() }
        model.setMode(.workspace)
        model.attach(to: terminal, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let catalog = WorkspaceCatalog(defaults: defaults)
        _ = try catalog.add(FileManager.default.temporaryDirectory)
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: model, catalog: catalog)
            .interfaceLanguage()
            .environment(\.sidebarRowSize, .medium)
            .frame(height: 400)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }

        // Keep the same hosting view alive while crossing the glass breakpoint in both directions.
        let widths: [CGFloat] = model.usesGlass ? [172, 199, 200, 199, 236] : [172, 236]
        let project: CGFloat = model.usesGlass ? 47 : 51
        for width in widths {
            model.resize(to: width)
            try probe.resize(to: model.contentWidth)
            let inset: CGFloat = theme == .liquidGlass && width >= 200 ? 14 : 7
            try probe.checkRow(y: project, inset: inset, hoverX: 65)
            // Canvas and Local Tasks stay anchored above the resource footer.
            for row in [CGFloat(347), 377] {
                try probe.checkRow(y: row, inset: inset, hoverX: 65, height: 30)
            }
        }
    }

    @Test(arguments: [(0, nil), (1, "1"), (27, "27"), (99, "99"), (100, "99+"), (184, "99+")])
    func pendingBadgeKeepsTheSameHitArea(count: Int, badge: String?) throws {
        let bell = WorkspacePendingBell(count: count, action: {})
        #expect(bell.badgeText == badge)
        let host = NSHostingView(rootView: bell
            .buttonStyle(FeedbackButtonStyle())
            .environment(\.accessibilityEnabled, true))
        #expect(host.fittingSize == CGSize(width: 28, height: 28))
        let window = ControlFeedbackProbe(host: host).show()
        defer { window.close() }
        let point = window.convertPoint(toScreen: host.convert(CGPoint(x: 14, y: 14), to: nil))
        let button = try #require(host.accessibilityHitTest(point) as AnyObject?)
        #expect(button.accessibilityLabel?() == localized("Pending, \(count)"))
    }

    @Test(arguments: [SidebarRowSize.small, .medium, .large])
    func workspaceRowsFollowSystemSize(_ size: SidebarRowSize) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = TerminalSidebarModel()
        let catalog = WorkspaceCatalog(defaults: defaults)
        _ = try catalog.add(FileManager.default.temporaryDirectory)
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: model, catalog: catalog)
            .interfaceLanguage()
            .environment(\.accessibilityEnabled, true)
            .frame(width: 236, height: 400)
            .background(Color.white)
            .environment(\.sidebarRowSize, size)
            .environment(\.colorScheme, .light))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        let height: CGFloat = size == .small ? 28 : size == .large ? 34 : 30
        let project = 36 + height / 2
        let localTasks = 400 - 8 - height / 2
        for y in [project, localTasks - height, localTasks] {
            try probe.checkRow(y: y, inset: 7, hoverX: 65, height: height)
        }
        for (y, identifier) in [(localTasks - height, "WorkspaceCanvas"), (localTasks, "WorkspaceLocalServices")] {
            let point = window.convertPoint(toScreen: host.convert(CGPoint(x: 65, y: y), to: nil))
            let button = try #require(host.accessibilityHitTest(point) as AnyObject?)
            #expect(button.accessibilityIdentifier?() == identifier)
        }
    }

    @Test func serviceErrorKeepsNarrowWorkspaceFooterTargetsFixed() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = TerminalSidebarModel()
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: model, catalog: WorkspaceCatalog(defaults: defaults))
            .environment(\.accessibilityEnabled, true)
            .environment(\.sidebarRowSize, .medium)
            .frame(width: TerminalSidebarModel.minimumContentWidth, height: 400))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }

        func hit(at y: CGFloat) -> AnyObject? {
            let point = window.convertPoint(toScreen: host.convert(CGPoint(x: host.bounds.midX, y: y), to: nil))
            return host.accessibilityHitTest(point) as AnyObject?
        }

        for error in [nil, "Task still running.\nCheck the terminal.", nil] {
            model.servicePage.error = error
            try probe.wait("Expected the service error to appear or clear above the footer") {
                host.layoutSubtreeIfNeeded()
                let caption = hit(at: 308)?.accessibilityRole?() == NSAccessibility.Role.staticText
                return caption == (error != nil)
            }
            #expect(hit(at: 347)?.accessibilityIdentifier?() == "WorkspaceCanvas")
            #expect(hit(at: 377)?.accessibilityIdentifier?() == "WorkspaceLocalServices")
        }
    }

    private final class SidebarController: TerminalController {
        override var windowNibName: NSNib.Name? { nil }
    }

    private final class AgentSurface: Ghostty.SurfaceView {
        var agent: WorkspaceAgentSession?
        override var workspaceAgent: WorkspaceAgentSession? { agent }
    }

    @Test(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass))
    func workspaceReturnAndAgentShortcutsFollowLiveResize() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null" // Placeholder only, no shell or Agent process.
        let surface = AgentSurface(try #require(app.app), baseConfig: config)
        config.workingDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        surface.agent = try WorkspaceAgentSession(.codex, surface: surface, config: &config)
        let controller = SidebarController(app, withSurfaceTree: .init(view: surface))
        let terminal = TerminalWindow(
            contentRect: CGRect(x: 0, y: 0, width: 768, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        terminal.isReleasedWhenClosed = false
        controller.window = terminal
        defer { controller.window?.close() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        store.select(.liquidGlass)
        let model = controller.sidebar
        model.setMode(.workspace)
        model.attach(to: terminal, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        controller.focusedSurface = nil
        model.previousSession = surface
        try #require(model.returnTarget === surface && model.current.agents.first === surface)
        let host = NSHostingView(rootView: TerminalSidebarView(model: model)
            .interfaceLanguage()
            .environment(\.sidebarRowSize, .medium)
            .frame(height: 400)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        for width in [CGFloat(199), 200, 199] {
            model.resize(to: width)
            try probe.resize(to: width)
            // The return row precedes the Agent shortcut below the 6 pt top inset.
            for row in [CGFloat(22), 61] {
                try probe.checkRow(y: row, inset: width == 200 ? 14 : 7, hoverX: 65)
            }
            #expect(model.previousSession === surface)
            #expect(!model.showsAgentOverview)
        }
    }

    @Test func projectHeaderSharesRowFeedbackButKeepsActionsIndependent() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        catalog.rename(project.id, to: "Build")
        let model = TerminalSidebarModel()
        model.resize(to: 236 + 2 * TerminalSidebarModel.inset)
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: model, catalog: catalog)
            .interfaceLanguage()
            .environment(\.sidebarRowSize, .medium)
            .frame(width: 236, height: 400)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }

        // Probe blank pixels inside the chevron, title and add regions.
        let columns: [CGFloat] = [14, 125, 210]
        let idle = try probe.sample(at: columns, y: 45)
        let add = CGPoint(x: 215, y: 51)
        let addRegion = CGRect(origin: add, size: .zero).insetBy(dx: -16, dy: -16)
        let idleAdd = try probe.snapshot(in: addRegion)
        for column in [CGFloat(17), 80, add.x] {
            try probe.send(.leftMouseDown, x: column, y: add.y)
            let pressed = try probe.sample(at: columns, y: 45)
            let adding = column == add.x
            for index in columns.indices {
                let highlighted = idle[index] - pressed[index] > 0.1
                #expect(highlighted == (!adding || index == 2))
            }
            if adding {
                // Reduce Motion removes the press inset. Compare the actual
                // pixel extents so either appearance must still be square.
                let pressedAdd = try probe.snapshot(in: addRegion)
                try probe.expectSquare(from: idleAdd, to: pressedAdd)
            }
            try probe.cancelPress(y: add.y)
            try probe.waitForIdle(idle, at: columns, y: 45)
        }
        #expect(model.newSessionRequest == nil)
        #expect(catalog.projects.first?.isCollapsed == false)
        // The project action appears on row entry and stays reachable across the gap.
        let tidy = CGPoint(x: add.x - 60, y: add.y)
        let region = CGRect(origin: tidy, size: .zero).insetBy(dx: -11, dy: -11)
        let hidden = try probe.snapshot(in: region)
        try probe.hover(true, x: 55, y: tidy.y)
        try probe.wait("Expected the Tidy icon over the project") {
            try !probe.changedBounds(from: hidden, to: probe.snapshot(in: region)).isNull
        }
        // Move through the two-point gap, then off the row without exiting the host.
        for column in [tidy.x - 17, tidy.x - 15, tidy.x - 13, tidy.x] {
            try probe.move(x: column, y: tidy.y)
            let shown = try probe.snapshot(in: region)
            #expect(try !probe.changedBounds(from: hidden, to: shown).isNull)
        }
        try probe.move(x: tidy.x, y: tidy.y + 40)
        try probe.wait("Expected Tidy to disappear when leaving the project") {
            try probe.changedBounds(from: hidden, to: probe.snapshot(in: region)).isNull
        }
        try checkProjectMenu(in: probe, center: CGPoint(x: add.x - 30, y: add.y))
        #expect(model.toolRequest == nil)
        #expect(model.newSessionRequest == nil)
        try probe.send(.leftMouseDown, x: add.x, y: add.y)
        try probe.send(.leftMouseUp, x: add.x, y: add.y)
        #expect(model.newSessionRequest?.project.id == project.id)
    }

    @Test func tidyMenuHidesWhenWorkspaceLosesKeyWithoutReplacement() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = TerminalController(app, withSurfaceTree: .init())
        let window = try #require(controller.window)
        defer { window.close() }
        let menu = try #require(NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first {
            $0.action == #selector(TerminalController.tidyTerminals(_:))
        })
        controller.sidebar.setMode(.workspace)
        let center = NotificationCenter.default
        // A headless host cannot make the test window key.
        center.post(name: NSWindow.didBecomeKeyNotification, object: window)
        try #require(!menu.isHidden)
        center.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(menu.isHidden)
        controller.sidebar.setMode(.light)
        controller.sidebar.setMode(.workspace)
        #expect(menu.isHidden)
        if let key = NSApp.keyWindow { center.post(name: NSWindow.didBecomeKeyNotification, object: key) }
    }

    @Test func narrowProjectKeepsRecentConversationsInTools() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let name = "Build the project"
        catalog.rename(project.id, to: name)
        catalog.recordConversation(UUID(), tool: .codex, title: "Build", projectID: project.id, directory: project.directory)
        let model = TerminalSidebarModel()
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: model, catalog: catalog)
            .interfaceLanguage()
            .environment(\.accessibilityEnabled, true)
            .environment(\.sidebarRowSize, .medium)
            .frame(width: model.contentWidth, height: 400)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        let point = window.convertPoint(toScreen: host.convert(CGPoint(x: 45, y: 51), to: nil))
        let title = try #require(host.accessibilityHitTest(point) as AnyObject?)
        try #require(title.accessibilityLabel?() == name)
        let actions = title.accessibilityCustomActions?() ?? []
        #expect(actions.contains { $0.name == localized("Tidy terminals in \(name)") })

        // The folder and title must not jump when Tidy appears beside them.
        let titleRegion = CGRect(x: 29, y: 40, width: 29, height: 22)
        let idle = try probe.snapshot(in: titleRegion)
        let tidyRegion = CGRect(x: model.contentWidth - 92, y: 40, width: 22, height: 22)
        let hidden = try probe.snapshot(in: tidyRegion)
        try probe.hover(true, x: 45, y: 51)
        try probe.wait("Expected Tidy on the narrow project") {
            try !probe.changedBounds(from: hidden, to: probe.snapshot(in: tidyRegion)).isNull
        }
        #expect(try probe.changedBounds(from: idle, to: probe.snapshot(in: titleRegion)).isNull)
        try probe.hover(false, x: 45, y: 51)
        try checkProjectMenu(in: probe, center: CGPoint(x: model.contentWidth - 51, y: 51), includesHistory: true)
    }

    private func checkProjectMenu(in probe: ControlFeedbackProbe, center: CGPoint, includesHistory: Bool = false) throws {
        let region = CGRect(origin: center, size: .zero).insetBy(dx: -16, dy: -16)
        let idle = try probe.snapshot(in: region)
        var tracking: Result<NSBitmapImageRep, Error>?
        let capture: @MainActor () -> Void = {
            tracking = Result { try probe.snapshot(in: region) }
        }
        let notifications = NotificationCenter.default
        let observer = notifications.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                // AppKit tracks the popup in a nested run loop. Capture the
                // button there, before dismissal removes its pressed state.
                let timer = Timer(timeInterval: 0.1, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        defer { menu.cancelTracking() }
                        #expect(menu.item(withTitle: localized("Browse Files…")) != nil)
                        #expect((menu.item(withTitle: localized("Recent Conversations")) != nil) == includesHistory)
                        capture()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer { notifications.removeObserver(observer) }
        // Inside the square's corner, outside the native symbol's bounds.
        try probe.send(.leftMouseDown, x: center.x + 10, y: center.y - 10)
        // SwiftUI can defer presenting the menu until the next event loop turn.
        try probe.wait("Project menu did not begin tracking") { tracking != nil }
        try probe.send(.leftMouseUp, x: center.x + 10, y: center.y - 10)
        let pressed = try #require(tracking).get()
        try probe.expectSquare(from: idle, to: pressed)
    }

    @Test func selectedTabStillRespondsWithoutMovingItsEdge() throws {
        let model = TerminalSidebarModel()
        model.current.title = "Build"
        model.showWindowTabs()
        let host = NSHostingView(rootView: TerminalSidebarView(model: model)
            .frame(width: model.layoutWidth, height: 200)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        let centerY = TerminalSidebarModel.inset + 8 + 21
        let edge = TerminalSidebarModel.inset + 8
        let columns = [edge - 2, edge + 100]
        let idle = try probe.waitForStablePixels(
            "Selected tab did not settle at the sidebar edge",
            read: { try probe.sample(at: columns, y: centerY) },
            when: { $0[0] - $0[1] > 0.08 }
        )
        try probe.send(.leftMouseDown, x: edge + 1, y: centerY)
        let pressed = try probe.sample(at: columns, y: centerY)
        #expect(pressed[0] == idle[0])
        #expect(abs(pressed[1] - idle[1]) > 0.08)
        try probe.send(.leftMouseUp, x: edge + 1, y: centerY)
        try probe.waitForIdle(idle, at: columns, y: centerY)
    }

    @Test func switchingTitlesPreservesControlWidth() {
        func button(_ alternate: Bool) -> some View {
            Button {} label: {
                StableButtonTitle(title: "Preview", alternate: "Hide Preview", showAlternate: alternate)
            }
        }
        let host = NSHostingView(rootView: button(false))
        let original = host.intrinsicContentSize
        host.rootView = button(true)
        #expect(host.intrinsicContentSize == original)
        #expect(original.width >= NSHostingView(rootView: Button("Hide Preview") {}).intrinsicContentSize.width)
    }

    @Test(arguments: [CGFloat(160), 236])
    func projectServicesShareRowFeedback(width: CGFloat) throws {
        let model = TerminalSidebarModel()
        model.resize(to: width + 2 * TerminalSidebarModel.inset)
        let projectID = UUID()
        model.servicePage.expanded.insert(projectID)
        let process = WorkspaceServiceProcess(
            id: .init(pid: 333, seconds: 100, microseconds: 0), group: 333, tty: 34, foreground: 234,
            ancestors: [], name: "Web", directory: nil, memory: nil, cpu: nil,
            endpoints: [.init(host: "127.0.0.1", port: 5173)]
        )
        let row = WorkspaceServiceRow(
            id: .observed(process.id), project: nil, name: "Web", state: .listening, command: nil,
            run: nil, target: nil, source: nil, processes: [process], started: nil, reason: nil
        )
        let host = NSHostingView(rootView: WorkspaceServiceGroup(
            model: model, projectID: projectID, page: model.servicePage, rows: [row], protected: false
        )
        .buttonStyle(.feedback)
        .padding(.horizontal, model.workspaceRowInset)
        .padding(.vertical, 5)
        .frame(width: width)
        .background(Color.white)
        .environment(\.sidebarRowSize, .medium)
        .environment(\.colorScheme, .light))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }

        for y: CGFloat in [20, 50] {
            try probe.checkRow(y: y, inset: model.workspaceRowInset, hoverX: 65, height: 30)
        }
        // The port follows "Web" even when the sidebar grows. It shares the
        // row hover but pressing it must not press the details button.
        let portX: CGFloat = width == 160 ? 85 : 115
        try probe.checkRow(y: 50, inset: model.workspaceRowInset, hoverX: portX, height: 30)

        // Sample above the text and keep the pointer inside through mouse-down.
        // A separate hover layer would darken the press beyond the disclosure.
        func pressContrast(x: CGFloat, y: CGFloat) throws -> [CGFloat] {
            let columns: [CGFloat] = [16, portX, width - 16]
            let sampleY = y - 9
            let idle = try probe.sample(at: columns, y: sampleY)
            try probe.hover(true, x: x, y: y)
            _ = try probe.waitForStablePixels(
                "Missing row hover before pressing at (\(x), \(y))",
                read: { try probe.sample(at: columns, y: sampleY) },
                when: { idle[0] - $0[0] > 0.04 }
            )
            try probe.send(.leftMouseDown, x: x, y: y)
            let pressed = try probe.sample(at: columns, y: sampleY)
            try probe.cancelPress(y: y)
            try probe.hover(false, x: x, y: y)
            try probe.waitForIdle(idle, at: columns, y: sampleY)
            return columns.indices.map { idle[$0] - pressed[$0] }
        }

        let disclosure = try pressContrast(x: 65, y: 20)[0]
        try #require(disclosure > 0.1)
        let details = try pressContrast(x: portX - 36, y: 50)
        for contrast in details { #expect(abs(contrast - disclosure) < 0.01) }
        let port = try pressContrast(x: portX, y: 50)
        #expect(port[0] == 0 && port[2] == 0)
        #expect(abs(port[1] - disclosure) < 0.01)
    }

    @Test(arguments: [CGFloat(300), 450, 768, 1440])
    func serviceLabelsAndGapsShareOneRowTarget(width: CGFloat) throws {
        let model = TerminalSidebarModel()
        let row = WorkspaceServiceRow(
            id: .instance(UUID()), project: nil, name: "Sample", state: .stopped, command: nil,
            run: nil, target: nil, source: nil, processes: [], started: nil, reason: nil
        )
        let host = NSHostingView(rootView: WorkspaceServiceTableRow(
            model: model, row: row, width: width, protected: false, selected: false
        ).frame(width: width))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }

        for column in [2, 15, 60, width / 2, width - 135, width - 85, width - 45] {
            model.servicePage.selected = nil
            try probe.send(.leftMouseDown, x: column)
            #expect(model.servicePage.selected == nil)
            try probe.send(.leftMouseUp, x: column)
            #expect(model.servicePage.selected == row.id, "Missed column \(column)")
        }
    }
}
