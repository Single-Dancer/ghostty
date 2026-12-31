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
        let window = show(host)
        defer { window.close() }
        let size = host.intrinsicContentSize

        func click(_ x: CGFloat, _ y: CGFloat, expecting expected: [String]) throws {
            actions.removeAll()
            try send(.leftMouseDown, in: host, x: x, y: y)
            #expect(actions.isEmpty)
            #expect(host.intrinsicContentSize == size)
            try send(.leftMouseUp, in: host, x: x, y: y)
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
        let window = show(host)
        defer { window.close() }
        for column in [CGFloat(1), 19, 24] {
            resets = 0
            try send(.leftMouseDown, in: host, x: column, y: 14)
            try send(.leftMouseUp, in: host, x: column, y: 14)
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
        let window = show(host)
        defer { window.close() }
        let size = host.intrinsicContentSize
        let stride = TerminalDisplayOptions.buttonSize.width + TerminalDisplayOptions.buttonSpacing
        // Sample inside each button but outside its glyph. Dimming only the
        // symbol leaves the rest of the hit area indistinguishable.
        let columns = [CGFloat(4), stride + 4]
        let idle = try sample(host, at: columns)
        for index in columns.indices {
            let column = CGFloat(index) * stride + 3
            let movement = try mouseEvent(.mouseMoved, in: host, x: column)
            // Drive the hosting view's tracking area without moving the user's pointer.
            host.mouseEntered(with: movement)
            host.mouseMoved(with: movement)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
            let hover = try sample(host, at: columns)
            #expect(host.intrinsicContentSize == size)
            try send(.leftMouseDown, in: host, x: column)
            let pressed = try sample(host, at: columns)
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
            try send(.leftMouseDragged, in: host, x: size.width + 50)
            try send(.leftMouseUp, in: host, x: size.width + 50)
            host.mouseExited(with: movement)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            #expect(try sample(host, at: columns) == idle)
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
        let size = search.bounds.size
        #expect(size == CGSize(width: 34, height: 25))

        // Check the strip between the glass edge and the magnifier, including the old inset stroke.
        func shading() throws -> [CGFloat] {
            let bitmap = try snapshot(search, in: search.bounds)
            let scale = CGFloat(bitmap.pixelsWide) / size.width
            return try (1...7).map { column in
                let color = try #require(bitmap.colorAt(x: Int(CGFloat(column) * scale), y: bitmap.pixelsHigh / 2))
                return color.alphaComponent * (1 - color.redComponent)
            }
        }

        let idle = try shading()
        let movement = try mouseEvent(.mouseMoved, in: search, x: size.width / 2)
        search.mouseEntered(with: movement)
        search.mouseMoved(with: movement)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        let hover = try shading()
        #expect(hover[0] > idle[0])
        search.mouseExited(with: movement)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))

        for column in [1, size.width / 2, size.width - 1] {
            try send(.leftMouseDown, in: search, x: column)
            let pressed = try shading()
            #expect(pressed[0] > hover[0], "Missed search at x=\(column)")
            #expect(pressed.allSatisfy { abs($0 - pressed[0]) < 0.01 })
            #expect(search.bounds.size == size)
            try send(.leftMouseDragged, in: search, x: 95)
            try send(.leftMouseUp, in: search, x: 95)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            #expect(try shading() == idle)
        }
    }

    @Test(.enabled(if: TerminalInterfaceTheme.supportsLiquidGlass))
    func glassSegmentsIncludeTheirMarginsButNotTheDivider() throws {
        var hits: [Int] = []
        let host = NSHostingView(rootView: HStack(spacing: 0) {
            Button { hits.append(0) } label: { Image(systemName: "rectangle.split.2x1").frame(width: 30, height: 25) }
            Divider().frame(height: 14)
            Button { hits.append(1) } label: { Image(systemName: "plus").frame(width: 30, height: 25) }
        }
        .terminalToolbarControl(glass: true, horizontalInset: 2)
        .background(Color.white))
        let window = show(host)
        defer { window.close() }
        let width = host.bounds.width
        let columns: [CGFloat] = [1, 33, width - 33, width - 1]
        let idle = try sample(host, at: columns)
        for column in columns + [width / 2] {
            hits.removeAll()
            let target: [Int] = column == width / 2 ? [] : [column < width / 2 ? 0 : 1]
            try send(.leftMouseDown, in: host, x: column)
            let pressed = try sample(host, at: columns)
            for index in columns.indices {
                #expect((idle[index] - pressed[index] > 0.1) == target.contains(index / 2))
            }
            try send(.leftMouseUp, in: host, x: column)
            #expect(hits == target, "Unexpected segment at x=\(column)")
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        }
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
            .frame(height: 400)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let window = show(host)
        defer { window.close() }

        // Keep the same hosting view alive while crossing the glass breakpoint in both directions.
        let widths: [CGFloat] = model.usesGlass ? [172, 199, 200, 199, 236] : [172, 236]
        let rows: [CGFloat] = model.usesGlass ? [20, 88, 337, 376] : [20, 91, 350, 382]
        for width in widths {
            model.resize(to: width)
            window.setContentSize(CGSize(width: model.contentWidth, height: 400))
            host.layoutSubtreeIfNeeded()
            try #require(host.bounds.width == model.contentWidth)
            let inset: CGFloat = theme == .liquidGlass && width >= 200 ? 14 : 7
            try checkWorkspaceRows(in: host, rows: rows, inset: inset)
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
            .frame(height: 400)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let window = show(host)
        defer { window.close() }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        for width in [CGFloat(199), 200, 199] {
            model.resize(to: width)
            window.setContentSize(CGSize(width: width, height: 400))
            host.layoutSubtreeIfNeeded()
            try #require(host.bounds.width == width)
            // The return row precedes the Agent shortcut below the 6 pt top inset.
            try checkWorkspaceRows(in: host, rows: [22, 61], inset: width == 200 ? 14 : 7)
            #expect(model.previousSession === surface)
            #expect(!model.showsAgentOverview)
        }
    }

    private func checkWorkspaceRows(in host: NSView, rows: [CGFloat], inset: CGFloat) throws {
        // AppKit updates tracking areas on the next pass after a window resize.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let end = host.bounds.width - inset
        // Include a point beyond the one-point press inset on each side.
        let columns = [inset - 0.5, inset + 0.5, inset + 3, end - 3, end - 0.5, end + 0.5]
        for row in rows {
            let idle = try sample(host, at: columns, y: row)
            let movement = try mouseEvent(.mouseMoved, in: host, x: 65, y: row)
            host.mouseEntered(with: movement)
            host.mouseMoved(with: movement)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))
            let hover = try sample(host, at: columns, y: row)
            let changed = columns.indices.map { abs(idle[$0] - hover[$0]) > 0.04 }
            #expect(changed == [false, true, true, true, true, false], "Hover at y=\(row), width=\(host.bounds.width)")
            host.mouseExited(with: movement)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            // Fail before mouse-up if a regression would open a picker or a panel.
            for column in [inset - 0.5, end + 0.5] {
                try send(.leftMouseDown, in: host, x: column, y: row)
                let pressed = try sample(host, at: columns, y: row)
                try #require(pressed == idle, "Unexpected press at (\(column), \(row))")
                try send(.leftMouseUp, in: host, x: column, y: row)
            }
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
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: model, catalog: catalog)
            .interfaceLanguage()
            .frame(width: 236, height: 400)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let window = show(host)
        defer { window.close() }

        // Probe blank pixels inside the chevron, title and add regions.
        let columns: [CGFloat] = [14, 125, 210]
        let idle = try sample(host, at: columns, y: 85)
        let add = CGPoint(x: 217, y: 91)
        let addRegion = CGRect(origin: add, size: .zero).insetBy(dx: -16, dy: -16)
        let idleAdd = try snapshot(host, in: addRegion)
        for column in [CGFloat(17), 80, add.x] {
            try send(.leftMouseDown, in: host, x: column, y: add.y)
            let pressed = try sample(host, at: columns, y: 85)
            let adding = column == add.x
            for index in columns.indices {
                let highlighted = idle[index] - pressed[index] > 0.1
                #expect(highlighted == (!adding || index == 2))
            }
            if adding {
                // Reduce Motion removes the press inset. Compare the actual
                // pixel extents so either appearance must still be square.
                let pressedAdd = try snapshot(host, in: addRegion)
                let highlight = try changedBounds(from: idleAdd, to: pressedAdd)
                #expect(!highlight.isNull)
                #expect(highlight.width == highlight.height)
            }
            try send(.leftMouseDragged, in: host, x: 280, y: add.y)
            try send(.leftMouseUp, in: host, x: 280, y: add.y)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            #expect(try sample(host, at: columns, y: 85) == idle)
        }
        #expect(model.newSessionRequest == nil)
        #expect(catalog.projects.first?.isCollapsed == false)
        try checkProjectMenu(in: host, center: CGPoint(x: add.x - 26, y: add.y))
        #expect(model.toolRequest == nil)
        #expect(model.newSessionRequest == nil)
        try send(.leftMouseDown, in: host, x: add.x, y: add.y)
        try send(.leftMouseUp, in: host, x: add.x, y: add.y)
        #expect(model.newSessionRequest?.project.id == project.id)
    }

    private func checkProjectMenu(in host: NSView, center: CGPoint) throws {
        let region = CGRect(origin: center, size: .zero).insetBy(dx: -16, dy: -16)
        let idle = try snapshot(host, in: region)
        var tracking: Result<NSBitmapImageRep, Error>?
        let capture: @MainActor () -> Void = {
            tracking = Result { try snapshot(host, in: region) }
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
                        capture()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer { notifications.removeObserver(observer) }
        // Inside the square's corner, outside the native symbol's bounds.
        try send(.leftMouseDown, in: host, x: center.x + 10, y: center.y - 10)
        // SwiftUI can defer presenting the menu until the next event loop turn.
        let deadline = Date(timeIntervalSinceNow: 1)
        while tracking == nil && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        try send(.leftMouseUp, in: host, x: center.x + 10, y: center.y - 10)
        let pressed = try #require(tracking).get()
        let highlight = try changedBounds(from: idle, to: pressed)
        #expect(!highlight.isNull)
        #expect(highlight.width == highlight.height)
    }

    @Test func selectedTabStillRespondsWithoutMovingItsEdge() throws {
        let model = TerminalSidebarModel()
        model.current.title = "Build"
        model.showWindowTabs()
        let host = NSHostingView(rootView: TerminalSidebarView(model: model)
            .frame(width: model.layoutWidth, height: 200)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let window = show(host)
        defer { window.close() }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.22))
        let centerY = TerminalSidebarModel.inset + 8 + 24
        let edge = TerminalSidebarModel.inset + 8
        let columns = [edge - 2, edge + 100]
        let idle = try sample(host, at: columns, y: centerY)
        try send(.leftMouseDown, in: host, x: edge + 1, y: centerY)
        let pressed = try sample(host, at: columns, y: centerY)
        #expect(pressed[0] == idle[0])
        #expect(abs(pressed[1] - idle[1]) > 0.08)
        try send(.leftMouseUp, in: host, x: edge + 1, y: centerY)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        #expect(try sample(host, at: columns, y: centerY) == idle)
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
        let window = show(host)
        defer { window.close() }

        for column in [2, 15, 60, width / 2, width - 135, width - 85, width - 45] {
            model.servicePage.selected = nil
            try send(.leftMouseDown, in: host, x: column)
            #expect(model.servicePage.selected == nil)
            try send(.leftMouseUp, in: host, x: column)
            #expect(model.servicePage.selected == row.id, "Missed column \(column)")
        }
    }

    private func show<Content>(_ host: NSHostingView<Content>) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -3000, y: -3000), size: host.intrinsicContentSize),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func send(_ type: NSEvent.EventType, in host: NSView, x: CGFloat, y: CGFloat? = nil) throws {
        let event = try mouseEvent(type, in: host, x: x, y: y)
        host.window?.sendEvent(event)
    }

    private func mouseEvent(_ type: NSEvent.EventType, in host: NSView, x: CGFloat, y: CGFloat? = nil) throws -> NSEvent {
        let window = try #require(host.window)
        let point = host.convert(CGPoint(x: x, y: y ?? host.bounds.midY), to: nil)
        return try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
    }

    private func snapshot(_ host: NSView, in rect: CGRect) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: rect))
        host.cacheDisplay(in: rect, to: bitmap)
        return bitmap
    }

    private func changedBounds(from idle: NSBitmapImageRep, to pressed: NSBitmapImageRep) throws -> CGRect {
        try #require(idle.pixelsWide == pressed.pixelsWide && idle.pixelsHigh == pressed.pixelsHigh)
        var bounds = CGRect.null
        for y in 0..<idle.pixelsHigh {
            for x in 0..<idle.pixelsWide {
                let before = try #require(idle.colorAt(x: x, y: y))
                let after = try #require(pressed.colorAt(x: x, y: y))
                guard abs(before.redComponent - after.redComponent) > 0.1 else { continue }
                bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return bounds
    }

    private func sample(_ host: NSView, at columns: [CGFloat], y: CGFloat? = nil) throws -> [CGFloat] {
        let bitmap = try snapshot(host, in: host.bounds)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        return try columns.map { column in
            let color = try #require(bitmap.colorAt(x: Int(column * scale), y: Int((y ?? host.bounds.midY) * scale)))
            return color.redComponent
        }
    }
}
