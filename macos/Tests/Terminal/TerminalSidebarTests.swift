import AppKit
import SwiftUI
import Testing
@testable import Ghostty

struct TerminalSidebarTests {
    @Test func directoryShowsOnlyTheLastComponent() {
        #expect(TerminalSidebarTab.directoryName(nil) == nil)
        #expect(TerminalSidebarTab.directoryName("") == nil)
        #expect(TerminalSidebarTab.directoryName("/") == "/")
        #expect(TerminalSidebarTab.directoryName("/Users/test/目录 有空格/") == "目录 有空格")
    }

    @Test func cpuUsesBusyTimeBetweenSamples() {
        typealias Ticks = TerminalResources.Ticks
        let start = Ticks(user: 100, system: 20, idle: 1000, nice: 2)
        let end = Ticks(user: 110, system: 27, idle: 1080, nice: 5)
        #expect(end.usage(since: start) == 20)
        #expect(start.usage(since: start) == nil)
    }

    @Test func cpuHandlesCounterWrap() {
        let start = TerminalResources.Ticks(user: .max - 1, system: 5, idle: 8, nice: 0)
        let end = TerminalResources.Ticks(user: 1, system: 5, idle: 9, nice: 0)
        #expect(end.usage(since: start) == 75)
    }

    @Test func compactReadingsDistinguishZeroFromMissingData() {
        #expect(TerminalResources.capacity(nil) == "—")
        #expect(TerminalResources.capacity(0) == "0G")
        #expect(TerminalResources.capacity(13 << 30) == "13G")
        #expect(TerminalResources.capacity(2 << 40) == "2.0T")
    }

    @MainActor
    @Test(arguments: [(14, 36), (128, 615)])
    func fullCPUReadingFitsInSidebar(memoryGiB: UInt64, diskGiB: UInt64) {
        let readings = SidebarResourceBar.readings(cpu: 100, memory: memoryGiB << 30, disk: diskGiB << 30)
        let host = NSHostingView(rootView: readings)
        #expect(host.intrinsicContentSize.width <= TerminalSidebarModel.minimumContentWidth)
    }

    @MainActor
    @Test func visibilityBeforeAttachingToWindow() {
        let first = TerminalSidebarModel()
        let second = TerminalSidebarModel()
        #expect(first.layoutWidth == 172)
        first.setVisible(false)
        #expect(first.layoutWidth == 0)
        #expect(second.isVisible)
    }

    @MainActor
    @Test func newWorkspaceTabWaitsForSelectionBeforeBuildingItsList() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        sidebar.attach(
            to: window, config: Ghostty.Config(config: nil), themeStore: TerminalThemeStore(defaults: defaults),
            defaults: defaults, joiningTabGroup: true
        )
        #expect(sidebar.isPresented)
        #expect(sidebar.tabs.isEmpty)
        // AppKit can leave the new window on its own if tabbing fails.
        sidebar.refresh()
        #expect(sidebar.tabs.count == 1)
        #expect(sidebar.tabs.first === sidebar.current)
    }

    @MainActor
    @Test func sidebarEdgeResizesAndDoubleClickRestoresTheDefault() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sidebar = TerminalSidebarModel()
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let store = TerminalThemeStore(defaults: defaults)
        sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
        let terminal = NSView()
        window.contentView = NSHostingView(rootView: HStack(spacing: 0) {
            TerminalSidebarView(model: sidebar)
            NativePane(view: terminal)
        })
        // AppKit ignores mouse events until the window is ordered on screen.
        window.orderBack(nil)
        func send(_ type: NSEvent.EventType, x: CGFloat, clicks: Int = 1) throws {
            window.contentView?.layoutSubtreeIfNeeded()
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: 200), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: clicks, pressure: 1
            ))
            window.sendEvent(event)
        }

        try send(.leftMouseDown, x: 170)
        try send(.leftMouseDragged, x: 210)
        #expect(sidebar.layoutWidth == 212)
        try send(.leftMouseDragged, x: 242)
        try send(.leftMouseUp, x: 242)
        #expect(sidebar.layoutWidth == 244)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.contentView?.hitTest(NSPoint(x: 245, y: 200)) === terminal)
        try send(.leftMouseDown, x: 244, clicks: 2)
        try send(.leftMouseUp, x: 244, clicks: 2)
        #expect(sidebar.layoutWidth == 172)
    }

    @MainActor
    @Test func wideningClassicSidebarKeepsProjectHeadingVisible() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = TerminalSidebarModel()
        model.setMode(.workspace)
        let catalog = WorkspaceCatalog(defaults: defaults)
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: model, catalog: catalog)
            .environment(\.locale, InterfaceLanguage.simplifiedChinese.locale)
            .environment(\.sidebarRowSize, .medium)
            .frame(height: 400)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }

        // The Chinese heading fits beside all five buttons on both sides of 200 pt.
        for width in [CGFloat(199), 200, 224, 200, 199] {
            model.resize(to: width + 2 * TerminalSidebarModel.inset)
            try probe.resize(to: model.contentWidth)
            #expect(host.bounds.width == width)
            // ViewThatFits can leave a hidden heading in the accessibility tree.
            // Check the rendered glyphs in the area left of the first button.
            let heading = try probe.snapshot(in: CGRect(x: 14, y: 10, width: 16, height: 16))
            let hasText = (0..<heading.pixelsHigh).contains { y in
                (0..<heading.pixelsWide).contains { x in
                    (heading.colorAt(x: x, y: y)?.redComponent ?? 1) < 0.8
                }
            }
            #expect(hasText, "Content width \(width)")
        }
    }

    @MainActor
    @Test(arguments: [false, true])
    func emptyServiceGroupLeavesNoSidebarGap(previouslyExpanded: Bool) {
        let project = WorkspaceProject(id: UUID(), directory: FileManager.default.temporaryDirectory, name: "Empty")
        let model = TerminalSidebarModel()
        if previouslyExpanded { model.servicePage.expanded.insert(project.id) }

        // A zero-height placeholder would still add spacing before the next row.
        let host = NSHostingView(rootView: VStack(spacing: 2) {
            WorkspaceServiceSidebar(model: model, project: project, page: model.servicePage)
            Color.clear.frame(height: 24)
        })
        #expect(host.intrinsicContentSize.height == 24)
    }

    @available(macOS 14.4, *)
    @MainActor
    @Test func emptyProjectOffersAddServiceInProjectToolsOnly() {
        let directory = FileManager.default.temporaryDirectory
        let project = WorkspaceProject(id: UUID(), directory: directory, name: "Empty")
        let model = TerminalSidebarModel()
        func offersAddService(tree: WorkspaceWorktree?) -> Bool {
            let tools = WorkspaceToolMenu(model: model, project: project, tree: tree)
            let menu = NSHostingMenu(rootView: tools.interfaceLanguage())
            menu.update()
            return menu.item(withTitle: localized("Add Service…")) != nil
        }

        #expect(offersAddService(tree: nil))
        #expect(!offersAddService(tree: WorkspaceWorktree(directory: directory, gitDirectory: directory)))
    }

    @MainActor
    @Test(arguments: [false, true])
    func consecutiveDisclosureClicksBeforeRedrawCancelEachOther(taskGroup: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let groupID = try catalog.saveGroup(in: project.id, name: "Build")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 236, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: TerminalSidebarModel(), catalog: catalog))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()

        // Two queued clicks can reach the same rendered chevron in one main-loop turn.
        // This project has no services, so its first task group follows the header directly.
        let chevron = taskGroup ? NSPoint(x: 36, y: 80) : NSPoint(x: 17, y: 51)
        for count in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: host.convert(chevron, to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: count, clickCount: count, pressure: 1
                ))
                window.sendEvent(event)
            }
            let current = try #require(catalog.projects.first)
            #expect(current.isCollapsed == (!taskGroup && count == 1))
            #expect(current.group(groupID)?.isCollapsed == (taskGroup && count == 1))
        }
        #expect(WorkspaceCatalog(defaults: defaults).projects == catalog.projects)
    }

    @MainActor
    @Test(arguments: [false, true])
    func sidebarEntranceKeepsProjectDisclosureTargetFixed(holdUntilSettled: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        _ = try catalog.add(FileManager.default.temporaryDirectory)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 236, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer { window.close() }
        let workspace = TerminalWorkspaceView(model: TerminalSidebarModel(), catalog: catalog)
            .modifier(TerminalEntrance.sidebar)
            .padding(TerminalSidebarModel.inset)
        let host = NSHostingView(rootView: workspace)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()

        // The chevron's trailing edge overlaps the moving project title on
        // the first frame. A quick click and a held click must both toggle it.
        let target = host.convert(NSPoint(x: 31, y: 57), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if holdUntilSettled && type == .leftMouseUp {
                // Advance the animation without yielding the main actor to
                // another test that can send a competing mouse down.
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
            }
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: target, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
        }
        #expect(catalog.projects.first?.isCollapsed == true)
    }

    // A SwiftUI color doesn't compete for AppKit mouse events like the terminal does.
    private struct NativePane: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    @MainActor
    @Test(arguments: TerminalSidebarMode.allCases)
    func interruptingSidebarEntranceKeepsTerminalGeometryAndHitTestingInSync(mode: TerminalSidebarMode) async {
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(mode)
        let terminal = NSView()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: HStack(spacing: 0) {
            TerminalSidebarView(model: sidebar)
            NativePane(view: terminal)
        })
        window.contentView = host
        window.orderBack(nil)

        // Make the next change before the previous entrance can finish. A
        // single intermediate width would resize the PTY and rewrap its text.
        for visible in [false, true, false, true] {
            sidebar.setVisible(visible)
            // NSHostingView coalesces ObservableObject updates in one run loop turn.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            let edge = sidebar.layoutWidth
            #expect(terminal.convert(terminal.bounds, to: host).minX == edge)
            #expect(terminal.bounds.width == host.bounds.width - edge)
            #expect(host.hitTest(NSPoint(x: edge + 1, y: 200)) === terminal)
        }
    }

    @MainActor
    @Test(arguments: [false, true])
    func accessibilityAtWidthLimitPreservesAnotherWindowsPreference(atMaximum: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        func makeWindow(for sidebar: TerminalSidebarModel) -> TerminalWindow {
            let window = TerminalWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            sidebar.attach(to: window, config: Ghostty.Config(config: nil), themeStore: store, defaults: defaults)
            return window
        }
        let first = TerminalSidebarModel()
        let second = TerminalSidebarModel()
        let firstWindow = makeWindow(for: first)
        let secondWindow = makeWindow(for: second)
        defer {
            firstWindow.close()
            secondWindow.close()
        }
        if atMaximum { first.resize(to: 320) }
        second.resize(to: 300)
        second.saveWidth()
        let divider = TerminalSidebarDivider(model: first)
        divider.adjustWidth(atMaximum ? .increment : .decrement)
        #expect(first.layoutWidth == (atMaximum ? 320 : 172))
        #expect(defaults.double(forKey: "TerminalSidebarWidth.light") == 300)

        divider.adjustWidth(atMaximum ? .decrement : .increment)
        #expect(first.layoutWidth == (atMaximum ? 310 : 182))
        #expect(defaults.double(forKey: "TerminalSidebarWidth.light") == Double(first.layoutWidth))
    }

    @MainActor
    @Test func narrowClassicWindowTemporarilyLimitsWorkspaceWidth() {
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        #expect(sidebar.layoutWidth == 236)
        sidebar.updateWindowWidth(490)
        #expect(sidebar.layoutWidth == 210)
        sidebar.updateWindowWidth(390)
        #expect(sidebar.layoutWidth == 172)
        sidebar.updateWindowWidth(800)
        #expect(sidebar.layoutWidth == 236)
        sidebar.resize(to: 0)
        #expect(sidebar.layoutWidth == 172)
    }

    @MainActor
    @Test func canvasReclaimsSidebarSpaceWhenCrossingMinimumWidth() throws {
        let sidebar = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        let threshold = sidebar.layoutWidth + 310
        sidebar.updateWindowWidth(threshold)
        let canvas = WorkspaceCanvas(sidebar)
        sidebar.canvas = canvas
        let host = NSHostingView(rootView: WorkspaceServicesPresenter(model: sidebar, terminal: Color.clear)
            .frame(height: 480))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        try probe.resize(to: threshold)
        try probe.wait("Canvas should share the window with the sidebar at 310 points") { canvas.size.width == 310 }
        sidebar.updateWindowWidth(threshold - 1)
        try probe.resize(to: threshold - 1)
        try probe.wait("A narrower canvas should cover the sidebar") { canvas.size.width == threshold - 1 }
        sidebar.updateWindowWidth(threshold)
        try probe.resize(to: threshold)
        try probe.wait("Widening should restore the sidebar") { canvas.size.width == 310 }
    }

    @MainActor
    @Test func defaultSizeTracksSidebarVisibilityWithoutChangingTerminalColumns() {
        let sidebar = TerminalSidebarModel()
        let container = TerminalViewContainer { Color.clear.frame(width: 1, height: 1) }
        let terminal = NSSize(width: 800, height: 480)
        container.initialContentSize = terminal
        #expect(container.intrinsicContentSize == terminal)
        container.sidebar = sidebar
        #expect(container.intrinsicContentSize == NSSize(width: 972, height: 480))
        sidebar.setVisible(false)
        #expect(container.intrinsicContentSize == terminal)
        sidebar.setVisible(true)
        #expect(container.intrinsicContentSize == NSSize(width: 972, height: 480))
        sidebar.resize(to: 320)
        sidebar.updateWindowWidth(490)
        #expect(container.intrinsicContentSize == NSSize(width: 1120, height: 480))
    }

    @MainActor
    @Test func hiddenSidebarSurvivesWindowRestorationWithSplits() throws {
        typealias State = TerminalRestorableState.InternalState<MockView>
        let (tree, left, right) = try SplitTreeTests.makeHorizontalSplit()
        let original = State(
            focusedSurface: right.id.uuidString,
            surfaceTree: tree,
            effectiveFullscreenMode: nil,
            tabColor: nil,
            titleOverride: "代码审查",
            sidebarVisible: false
        )
        let data = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(State.self, from: data)
        #expect(restored.sidebarVisible == false)
        #expect(restored.titleOverride == "代码审查")
        #expect(restored.focusedSurface == right.id.uuidString)
        #expect(restored.surfaceTree.map(\.id) == [left.id, right.id])
    }
}
