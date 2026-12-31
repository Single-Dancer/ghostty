import SwiftUI

extension TerminalSidebarModel {
    // The overview is hosted by the window even when the sidebar has no rows.
    var overviewAgents: [Ghostty.SurfaceView] { windowTabs.flatMap(\.agents) }

    func overviewTabsToCover(hidden: Bool, secure: Bool = false) -> [TerminalSidebarTab] {
        if (showsAgentOverview && hidden) || (coversTerminal && (hidden || secure)) { return windowTabs }
        return coversTerminal ? [current] : []
    }
}

/// A sheet leaves the parent visible around its edges. Cover that viewport
/// as well, so hiding output never exposes the original terminal behind it.
struct WorkspaceOverviewBackdrop: ViewModifier {
    @ObservedObject var model: TerminalSidebarModel
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false
    @State private var coveredTabs: [TerminalSidebarTab] = []
    @State private var secure = WorkspaceServices.shared.protected

    func body(content: Content) -> some View {
        let tabsToCover = model.overviewTabsToCover(hidden: hidden, secure: secure)
        content
            .accessibilityHidden(model.showsAgentOverview)
            .overlay {
                if model.showsAgentOverview {
                    model.background.background(Color.black)
                        .padding(.leading, hidden ? 0 : model.layoutWidth)
                        .ignoresSafeArea()
                }
            }
            .onAppear { updateTitles(tabsToCover) }
            .onReceive(WorkspaceServices.shared.$protected) { secure = $0 }
            .onChange(of: tabsToCover.map(\.id)) { ids in
                // The one-argument onChange closure can still capture the
                // previous view's list. Apply the newly requested IDs.
                updateTitles(model.windowTabs.filter { ids.contains($0.id) })
            }
            .onDisappear { updateTitles([]) }
    }

    // AppKit exposes the native tab group's titles through accessibility,
    // even if the sidebar hides the tab bar and masks the selected window.
    private func updateTitles(_ tabs: [TerminalSidebarTab]) {
        let ids = Set(tabs.map(\.id))
        for tab in coveredTabs where !ids.contains(tab.id) {
            tab.setOverviewTitleCovered(false, by: model.current)
        }
        for tab in tabs {
            tab.setOverviewTitleCovered(true, by: model.current)
        }
        coveredTabs = tabs
    }
}

enum WorkspaceOverview {
    static let hideOutputKey = "WorkspaceOverviewHideOutput"

    @MainActor
    static func containsEvent(from window: NSWindow?) -> Bool {
        if let sidebar = (window?.windowController as? TerminalController)?.sidebar,
           sidebar.gitPreview != nil || sidebar.coversTerminal { return true }
        // Test and merge confirmations can be sheets on top of the overview.
        var parent = window?.sheetParent
        while let sheet = parent {
            if let sidebar = (sheet.windowController as? TerminalController)?.sidebar {
                return sidebar.coversTerminal || sidebar.showsAgentOverview || sidebar.toolRequest != nil || sidebar.isSessionSwitcherActive
            }
            parent = sheet.sheetParent
        }
        return false
    }

    /// A press and release can straddle the sheet. Match them per surface
    /// so Kitty clients neither get stuck keys nor receive sheet-only input.
    struct Modifiers {
        private var presses: [UInt16: UInt32] = [:]

        mutating func forwardedFlags(
            _ flags: UInt32, code: UInt16, modifier: UInt32, pressed: Bool, inOverview: Bool
        ) -> UInt32? {
            if pressed {
                presses[code] = inOverview ? 0 : modifier
                if inOverview { return nil }
            } else {
                let original = presses.removeValue(forKey: code)
                guard original != 0, original != nil || !inOverview else { return nil }
            }
            // Releasing a terminal key inside the sheet must not disclose
            // other modifiers pressed only in the search field.
            guard inOverview || presses.values.contains(0) else { return flags }
            return flags & presses.values.reduce(0, |)
        }
    }

    struct Layout {
        private let defaultGrid: Bool

        init(sessionCount: Int) {
            defaultGrid = sessionCount <= 4
        }

        func usesGrid(preference: String, width: CGFloat) -> Bool {
            width >= 720 && (preference.isEmpty ? defaultGrid : preference == "grid")
        }
    }

    static func title(hidden: Bool, manual: String?, tool: WorkspaceAgent, number: Int, terminal: () -> String) -> String {
        if let manual, !manual.isEmpty { return manual }
        if hidden { return "\(tool.rawValue) \(number)" }
        let title = terminal()
        return title.isEmpty ? tool.rawValue : title
    }

    /// Numbers belong to the sheet, so filtering for a hidden session keeps
    /// pointing to the same terminal after earlier sessions have exited.
    final class Numbers {
        private var assigned = [UUID: Int]()

        func number(for id: UUID) -> Int {
            if let number = assigned[id] { return number }
            let number = assigned.count + 1
            assigned[id] = number
            return number
        }
    }

    struct Session: Identifiable {
        let surface: Ghostty.SurfaceView
        let number: Int
        var id: UUID { surface.id }

        @MainActor
        func title(hidden: Bool, liveTitle: String? = nil) -> String {
            guard let agent = surface.workspaceAgent else { return "Agent \(number)" }
            return WorkspaceOverview.title(
                hidden: hidden, manual: surface.titleOverride, tool: agent.tool, number: number
            ) { liveTitle ?? surface.title }
        }
    }

    enum Filter: CaseIterable {
        case all, pending, unread, running, idle, failed, unknown

        var title: String {
            switch self {
            case .all: return localized("All Statuses")
            case .pending: return localized("Pending")
            case .unread: return localized("New Reply")
            case .running: return localized("Running")
            case .idle: return localized("Idle")
            case .failed: return localized("Turn Failed")
            case .unknown: return localized("Unknown")
            }
        }

        func matches(_ status: WorkspaceAgentStatus) -> Bool {
            switch self {
            case .all: return true
            case .pending: return status.phase.needsResponse
            case .unread: return status.unread
            case .running: return status.phase == .running
            case .idle: return status.phase == .idle
            case .failed: return status.phase == .turnFailed || status.phase == .failed
            case .unknown: return status.phase == .unknown
            }
        }
    }

    static func page<Element>(_ index: Int, of items: [Element]) -> [Element] {
        let offset = min(max(0, index), max(0, items.count - 1) / 4) * 4
        return Array(items.dropFirst(offset).prefix(4))
    }

    static func preview(hidden: Bool, read: () -> String) -> String {
        guard !hidden else { return "" }
        let viewport = read().trimmingCharacters(in: .newlines)
        return viewport.suffix(2_048).split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(8).joined(separator: "\n")
    }
}

/// A sheet keeps terminal views attached at their original size and gives
/// keyboard focus to the overview rather than to a background PTY.
struct WorkspaceOverviewView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false
    @AppStorage("WorkspaceOverviewLayout") private var layout = ""
    @State private var initialLayout: WorkspaceOverview.Layout
    @State private var numbers = WorkspaceOverview.Numbers()
    @State private var page = 0
    @State private var section = WorkspaceOverview.Section.sessions
    @State private var reviewTarget: UUID?
    @State private var handoff: WorkspaceHandoff?
    @State private var search = ""
    @State private var projectID: UUID?
    @State private var filter = WorkspaceOverview.Filter.all
    @Environment(\.dismiss) private var dismiss

    init(model: TerminalSidebarModel) {
        self.model = model
        _section = State(initialValue: model.overviewStart)
        // SwiftUI may rebuild the sheet as agents exit. Keep its original
        // default so a live count change doesn't destroy the focused list.
        _initialLayout = State(initialValue: .init(sessionCount: model.overviewAgents.count))
    }

    private var size: CGSize {
        let frame = model.current.window?.contentView?.bounds.size ?? CGSize(width: 900, height: 600)
        return CGSize(width: max(288, min(900, frame.width - 36)), height: max(310, min(540, frame.height - 72)))
    }

    private var sessions: [WorkspaceOverview.Session] {
        model.overviewAgents.map { .init(surface: $0, number: numbers.number(for: $0.id)) }
    }

    private var grid: Bool {
        initialLayout.usesGrid(preference: layout, width: size.width)
    }

    var body: some View {
        let agents = sessions
        let filtered = agents.filter(matches)
        Group {
            if let handoff, !hidden {
                WorkspaceDispatchView(
                    model: model, project: handoff.project, context: handoff.context, initialDraft: handoff.initialDraft
                ) {
                    self.handoff = nil
                }
            } else {
                overview(agents: agents, filtered: filtered)
            }
        }
        .onChange(of: hidden) { _ in
            if !section.available(hidden: hidden) { section = .sessions }
            reviewTarget = nil
            handoff = nil
        }
    }

    private func overview(agents: [WorkspaceOverview.Session], filtered: [WorkspaceOverview.Session]) -> some View {
        let inbox = WorkspaceAgentInbox(sessions: filtered, hidden: hidden, open: open)
        return VStack(spacing: 0) {
            header(count: agents.count, unread: inbox.unreadCount)
            Divider()
            if section == .history && !hidden {
                WorkspaceTaskHistoryView()
            } else {
                filters(agents)
                Divider()
                WorkspaceDependencyView(model: model, projectID: projectID, hidden: hidden)
                liveContent(filtered, empty: agents.isEmpty, inbox: inbox)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(model.background)
        .foregroundStyle(model.foreground)
        .environment(\.colorScheme, NSColor(model.background).isLightColor ? .light : .dark)
        .onChange(of: section) { if $0 != .results { reviewTarget = nil } }
        .onChange(of: search) { _ in page = 0 }
        .onChange(of: projectID) { _ in page = 0 }
        .onChange(of: filter) { _ in page = 0 }
        .onChange(of: filtered.count) { page = min(page, max(0, $0 - 1) / 4) }
    }

    @ViewBuilder private func liveContent(
        _ filtered: [WorkspaceOverview.Session], empty: Bool, inbox: WorkspaceAgentInbox
    ) -> some View {
        if filtered.isEmpty {
            Text(empty ? localized("No agents running in this window") : localized("No matching sessions"))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if section == .board {
            WorkspaceTaskBoard(sessions: filtered, width: size.width, hidden: hidden, open: open) { id in
                reviewTarget = id
                section = .results
            }
        } else if section == .inbox {
            inbox
        } else if section == .usage && !hidden {
            WorkspaceAgentUsageView(sessions: filtered, open: open)
        } else if section == .results && !hidden {
            WorkspaceAgentResultsView(sessions: results(filtered)) { surface, review in
                model.overviewReview = review
                open(surface)
            } handoff: { handoff = $0 }
        } else if grid {
            tiles(filtered)
        } else {
            WorkspaceOverviewList(sessions: filtered, hidden: hidden, open: open)
        }
    }

    private func results(_ sessions: [WorkspaceOverview.Session]) -> [WorkspaceOverview.Session] {
        guard let reviewTarget, let selected = sessions.first(where: { $0.id == reviewTarget }) else { return sessions }
        return [selected] + sessions.filter { $0.id != reviewTarget }
    }

    private func header(count: Int, unread: Int) -> some View {
        HStack(spacing: size.width < 420 ? 5 : 10) {
            if size.width >= 540 {
                Text("All Agents").font(.headline)
                Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                Spacer(minLength: 2)
            }
            WorkspaceOverviewSections(section: $section, hidden: hidden, unread: unread, width: size.width)
            Spacer(minLength: 0)
            if size.width >= 720 {
                Button {
                    layout = grid ? "list" : "grid"
                } label: {
                    let title = grid ? localized("List") : localized("Grid")
                    Label(title, systemImage: grid ? "list.bullet" : "square.grid.2x2")
                        .labelStyle(.iconOnly).frame(width: 26, height: 26).help(title)
                }
                // Keep the section picker and adjacent controls in place on every page.
                .hidden(when: section != .sessions)
            }
            Button { hidden.toggle() } label: {
                Image(systemName: hidden ? "eye.slash" : "eye").frame(width: 28, height: 26)
            }
            .help(hidden ? localized("Show Terminal Output") : localized("Hide Terminal Output"))
            .accessibilityLabel(hidden ? localized("Show Terminal Output") : localized("Hide Terminal Output"))
            Button("Back") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, size.width < 340 ? 8 : 16).frame(height: 50)
    }

    private func filters(_ agents: [WorkspaceOverview.Session]) -> some View {
        let layout = size.width < 420 ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            HStack(spacing: 8) {
                Picker("Projects", selection: $projectID) {
                    Text("All Projects").tag(nil as UUID?)
                    ForEach(catalog.projects.filter { project in
                        agents.contains { $0.surface.workspaceSession.projectID == project.id } || project.id == projectID
                    }) { project in
                        Text(verbatim: project.name).tag(Optional(project.id))
                    }
                }
                .frame(maxWidth: 146)
                Picker("Status", selection: $filter) {
                    ForEach(WorkspaceOverview.Filter.allCases, id: \.self) {
                        Text(verbatim: $0.title).tag($0)
                    }
                }
                .frame(maxWidth: 110)
                Spacer(minLength: 0)
            }
            TextField("Search sessions", text: $search)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 96, maxWidth: 200)
        }
        .labelsHidden().padding(.horizontal, 14).frame(height: size.width < 420 ? 66 : 44)
    }

    private func matches(_ session: WorkspaceOverview.Session) -> Bool {
        guard let agent = session.surface.workspaceAgent,
              projectID == nil || projectID == session.surface.workspaceSession.projectID,
              search.isEmpty || session.title(hidden: hidden).localizedCaseInsensitiveContains(search) ||
                agent.tool.rawValue.localizedCaseInsensitiveContains(search) else { return false }
        return filter.matches(agent.status)
    }

    private func tiles(_ agents: [WorkspaceOverview.Session]) -> some View {
        let items = WorkspaceOverview.page(page, of: agents)
        return VStack(spacing: 1) {
            ForEach(0..<(items.count > 2 ? 2 : 1), id: \.self) { row in
                HStack(spacing: 1) {
                    ForEach(items.dropFirst(row * 2).prefix(2)) { session in
                        Button { open(session.surface) } label: {
                            if let agent = session.surface.workspaceAgent {
                                WorkspaceOverviewTile(session: session, agent: agent, hidden: hidden)
                                    .background(model.background)
                            }
                        }
                        .buttonStyle(FeedbackButtonStyle(showsHover: false))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                    }
                    if items.count == 3 && row == 1 {
                        model.background.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            if agents.count > 4 {
                HStack {
                    Button("Previous Page") { page -= 1 }.disabled(page == 0)
                    Text("\(page + 1) / \((agents.count + 3) / 4)").monospacedDigit()
                    Button("Next Page") { page += 1 }.disabled((page + 1) * 4 >= agents.count)
                }
                .frame(maxWidth: .infinity, minHeight: 42).background(model.background)
            }
        }
        .background(model.foreground.opacity(0.16))
    }

    private func open(_ surface: Ghostty.SurfaceView) {
        model.overviewTarget = surface
        dismiss()
    }
}
