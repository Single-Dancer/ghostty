import AppKit
import Combine
import GhosttyKit
import Testing
@testable import Ghostty

struct WorkspaceOverviewTests {
    @Test func modifierReleasesFollowTheirOriginalPressAcrossSheetBoundaries() {
        var keys = WorkspaceOverview.Modifiers()
        let shift = GHOSTTY_MODS_SHIFT.rawValue
        let control = GHOSTTY_MODS_CTRL.rawValue
        let forwarded = [
            keys.forwardedFlags(shift, code: 0x38, modifier: shift, pressed: true, inOverview: false),
            keys.forwardedFlags(shift | control, code: 0x3B, modifier: control, pressed: true, inOverview: true),
            keys.forwardedFlags(control, code: 0x38, modifier: shift, pressed: false, inOverview: true),
            keys.forwardedFlags(0, code: 0x3B, modifier: control, pressed: false, inOverview: false),
            keys.forwardedFlags(shift, code: 0x38, modifier: shift, pressed: true, inOverview: true),
            keys.forwardedFlags(0, code: 0x38, modifier: shift, pressed: false, inOverview: true),
        ]
        #expect(forwarded == [shift, nil, 0, nil, nil, nil])
    }

    @Test func hiddenSessionNumbersSurviveExitsAndNewArrivals() {
        let ids = (0..<5).map { _ in UUID() }
        let numbers = WorkspaceOverview.Numbers()
        #expect(ids.map { numbers.number(for: $0) } == [1, 2, 3, 4, 5])
        #expect(ids.dropFirst().map { numbers.number(for: $0) } == [2, 3, 4, 5])
        #expect(numbers.number(for: UUID()) == 6)
    }

    @Test func defaultLayoutIsChosenOncePerPresentation() {
        let openedWithFive = WorkspaceOverview.Layout(sessionCount: 5)
        #expect(!openedWithFive.usesGrid(preference: "", width: 900))
        let reopenedWithFour = WorkspaceOverview.Layout(sessionCount: 4)
        #expect(reopenedWithFour.usesGrid(preference: "", width: 900))
        #expect(!reopenedWithFour.usesGrid(preference: "list", width: 900))
        #expect(openedWithFive.usesGrid(preference: "grid", width: 900))
        #expect(!openedWithFive.usesGrid(preference: "grid", width: 719))
    }

    @Test func hiddenNamesNeverReadTerminalTitles() {
        var reads = 0
        func name(hidden: Bool, manual: String? = nil) -> String {
            WorkspaceOverview.title(hidden: hidden, manual: manual, tool: .codex, number: 3) {
                reads += 1
                return "OSC 2 marker"
            }
        }
        #expect(name(hidden: true) == "Codex 3")
        #expect(name(hidden: true, manual: "审查") == "审查")
        #expect(reads == 0)
        #expect(name(hidden: false) == "OSC 2 marker")
        #expect(reads == 1)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func sessionSheetModifiersAreIsolatedAndParentTitleIsRestored() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = TerminalController(app, withSurfaceTree: .init())
        let parent = TerminalWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        controller.window = parent
        defer { controller.window = nil }
        let sheet = Sheet(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        sheet.owner = parent
        #expect(!WorkspaceOverview.containsEvent(from: sheet))
        controller.sidebar.showsAgentOverview = true
        #expect(WorkspaceOverview.containsEvent(from: sheet))
        #expect(!WorkspaceOverview.containsEvent(from: parent))
        #expect(!WorkspaceOverview.containsEvent(from: nil))

        let confirmation = Sheet(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        confirmation.owner = sheet
        let nested = WorkspaceOverview.containsEvent(from: confirmation)
        #expect(nested)
        var keys = WorkspaceOverview.Modifiers()
        let shift = GHOSTTY_MODS_SHIFT.rawValue
        let control = GHOSTTY_MODS_CTRL.rawValue
        let forwarded = [
            keys.forwardedFlags(shift, code: 0x38, modifier: shift, pressed: true, inOverview: false),
            keys.forwardedFlags(shift | control, code: 0x3B, modifier: control, pressed: true, inOverview: nested),
            keys.forwardedFlags(control, code: 0x38, modifier: shift, pressed: false, inOverview: nested),
            keys.forwardedFlags(0, code: 0x3B, modifier: control, pressed: false, inOverview: false),
        ]
        #expect(forwarded == [shift, nil, 0, nil])

        controller.titleOverride = "original"
        controller.hidesOverviewTitle = true
        controller.titleOverride = "updated"
        #expect(parent.title == localized("All Agents"))
        controller.hidesOverviewTitle = false
        #expect(parent.title == "updated")
        controller.sidebar.showsAgentOverview = false
        #expect(!WorkspaceOverview.containsEvent(from: sheet))
        #expect(!WorkspaceOverview.containsEvent(from: confirmation))

        let sidebar = controller.sidebar
        sidebar.current.window = parent
        sidebar.sessionSwitcher = sidebar.sessionSearch(in: .shared)
        #expect(WorkspaceOverview.containsEvent(from: sheet))
        sidebar.sessionSwitcher = nil
        // Queued modifier events can still refer to the sheet after cancellation.
        #expect(WorkspaceOverview.containsEvent(from: sheet))
        #expect(!WorkspaceOverview.containsEvent(from: parent))
        sheet.owner = nil
        #expect(!WorkspaceOverview.containsEvent(from: sheet))
        sidebar.finishSessionSwitch(to: nil)
        sheet.owner = parent
        #expect(!WorkspaceOverview.containsEvent(from: sheet))
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func hiddenSidebarTracksOverviewTabsAndNavigatesAfterDismissal() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null" // Placeholder views start no child processes.
        let source = TerminalController(app, withBaseConfig: config)
        let parent = try #require(source.window)
        defer { parent.close() }
        let original = try #require(source.surfaceTree.first)
        let agent = AgentSurface(try #require(app.app), baseConfig: config)
        config.workingDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        agent.agent = try WorkspaceAgentSession(.codex, surface: agent, config: &config)
        let target = TerminalController(app, withSurfaceTree: .init(view: agent))
        let child = try #require(target.window)
        defer { child.close() }
        parent.tabbingIdentifier = UUID().uuidString
        child.tabbingIdentifier = parent.tabbingIdentifier
        let sidebar = source.sidebar
        sidebar.setMode(.workspace)
        sidebar.setVisible(false)
        target.sidebar.inheritLayout(from: sidebar)
        source.focusedSurface = original
        sidebar.visitAgent(agent)
        #expect(target.sidebar.previousSession == nil)
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        let group = try #require(parent.tabGroup)
        group.selectedWindow = parent
        sidebar.showsAgentOverview = true
        #expect(sidebar.tabs.isEmpty)
        #expect(sidebar.overviewAgents.map(\.id) == [agent.id])
        #expect(sidebar.overviewTabsToCover(hidden: false).isEmpty)
        #expect(sidebar.overviewTabsToCover(hidden: true).map(\.id) == [sidebar.current.id, target.sidebar.current.id])
        var refreshed = false
        let observation = sidebar.objectWillChange.sink { refreshed = true }
        defer { observation.cancel() }
        target.sidebar.workspaceTreeDidChange()
        #expect(refreshed)

        // The sheet is dismissed before its selection is activated.
        sidebar.showsAgentOverview = false
        #expect(sidebar.overviewTabsToCover(hidden: true).isEmpty)
        refreshed = false
        target.sidebar.workspaceTreeDidChange()
        #expect(!refreshed)
        source.focusedSurface = original
        sidebar.visitAgent(agent)
        #expect(group.selectedWindow === child)
        #expect(target.sidebar.returnTarget === original)
        target.sidebar.returnToSession(original)
        #expect(group.selectedWindow === parent)
        #expect(target.sidebar.previousSession == nil)
        #expect(!sidebar.isVisible && !target.sidebar.isVisible)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func unreadCountAndMarkAllFollowTheSameFilteredSessions() throws {
        let app = try #require((NSApp.delegate as? AppDelegate)?.ghostty.app)
        func session(_ number: Int) throws -> WorkspaceOverview.Session {
            var config = Ghostty.SurfaceConfiguration()
            config.workspaceSession.projectID = UUID()
            config.workingDirectory = "/dev/null"
            let surface = AgentSurface(app, baseConfig: config)
            config.workingDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
            let agent = try WorkspaceAgentSession(.codex, surface: surface, config: &config)
            surface.agent = agent
            agent.exit(failed: number == 1)
            return .init(surface: surface, number: number)
        }
        let sessions = try [session(1), session(2)]
        let all = WorkspaceAgentInbox(sessions: sessions, hidden: false, open: { _ in })
        let failed = sessions.filter { $0.surface.workspaceAgent?.status.phase == .failed }
        let filtered = WorkspaceAgentInbox(sessions: failed, hidden: false, open: { _ in })
        #expect(all.unreadCount == 2)
        #expect(filtered.unreadCount == 1)
        filtered.markAllRead()
        #expect(filtered.unreadCount == 0)
        #expect(all.unreadCount == 1)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func focusedSurfaceNeedsVisibleLastRowAndNoSessionSheet() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null" // Placeholder only, no shell or Agent.
        let surface = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        let controller = TerminalController(app, withSurfaceTree: .init(view: surface))
        let window = ReadingWindow(contentRect: surface.frame, styleMask: [], backing: .buffered, defer: true)
        controller.window = window
        defer { controller.window = nil }
        window.contentView = surface
        try #require(window.makeFirstResponder(surface))
        #expect(!surface.workspaceReplyVisible)
        surface.scrollbar = .init(c: .init(total: 100, offset: 79, len: 20))
        #expect(!surface.workspaceReplyVisible)
        surface.scrollbar = .init(c: .init(total: 100, offset: 80, len: 20))
        #expect(surface.workspaceReplyVisible)
        controller.sidebar.showsAgentOverview = true
        #expect(!surface.workspaceReplyVisible)
        controller.sidebar.overviewTarget = surface
        controller.sidebar.showsAgentOverview = false
        #expect(!surface.workspaceReplyVisible)
        controller.sidebar.overviewTarget = nil
        #expect(surface.workspaceReplyVisible)

        let sidebar = controller.sidebar
        sidebar.current.window = window
        sidebar.sessionSwitcher = sidebar.sessionSearch(in: .shared)
        #expect(!surface.workspaceReplyVisible)
        sidebar.sessionSwitcher = nil
        // The source is briefly the key window again before deferred navigation.
        #expect(!surface.workspaceReplyVisible)
        sidebar.finishSessionSwitch(to: nil)
        #expect(surface.workspaceReplyVisible)

        sidebar.sessionSwitcher = sidebar.sessionSearch(in: .shared)
        sidebar.sessionSwitcher = nil
        #expect(!surface.workspaceReplyVisible)
        window.reading = false
        sidebar.finishSessionSwitch(to: UUID())
        #expect(!surface.workspaceReplyVisible)
        window.reading = true
        #expect(surface.workspaceReplyVisible)
    }

    private final class AgentSurface: Ghostty.SurfaceView {
        var agent: WorkspaceAgentSession?
        override var workspaceAgent: WorkspaceAgentSession? { agent }
    }

    private final class Sheet: NSWindow {
        weak var owner: NSWindow?
        override var sheetParent: NSWindow? { owner }
    }

    private final class ReadingWindow: TerminalWindow {
        var reading = true
        override var isKeyWindow: Bool { reading }
    }
}
