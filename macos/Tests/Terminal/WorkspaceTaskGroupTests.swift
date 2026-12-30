import AppKit
import Combine
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceTaskGroupTests {
    enum Navigation: CaseIterable {
        case session, tabs, project, group
    }

    @Test(arguments: Navigation.allCases)
    func navigationDuringDisclosureRevealsTheLastRowWithoutAnimatingOtherWindows(change: Navigation) async throws {
        let state = DisclosureState()
        let last = state.rows[15]
        let projectID = change == .group ? UUID() : nil
        if change != .session {
            state.target = WorkspaceScrollTarget(id: last, tabs: [], projectID: projectID)
        }
        let windows = [16, 21].map { count in
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 236, height: 250),
                styleMask: .borderless, backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: DisclosureList(state: state, count: count))
            return window
        }
        defer {
            state.click = nil
            windows.forEach { $0.close() }
        }
        await layout(windows)
        let source = try #require(windows[0].contentView.flatMap(scrollView(in:)))
        let other = try #require(windows[1].contentView.flatMap(scrollView(in:)))
        let click = try #require(state.click)
        click()
        await layout(windows)
        let otherDocument = try #require(other.documentView)
        #expect(otherDocument.bounds.height == DisclosureList.height(for: 21))

        state.target = WorkspaceScrollTarget(
            id: last,
            tabs: change == .tabs ? [ObjectIdentifier(windows[0])] : [],
            projectID: change == .project ? UUID() : projectID,
            groupID: change == .group ? UUID() : nil
        )
        await layout(windows)
        await layout(windows)
        #expect(source.documentVisibleRect.maxY == DisclosureList.height(for: 16))
    }

    private func layout(_ windows: [NSWindow]) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        for window in windows {
            window.contentView?.needsLayout = true
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap(scrollView(in:)).first
    }

    private func scrollableCatalog(defaults: UserDefaults) throws -> (WorkspaceCatalog, UUID) {
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        for index in 0..<12 { _ = try catalog.saveGroup(in: project.id, name: "Group \(index)") }
        return (catalog, project.id)
    }

    private func workspaceWindow(model: TerminalSidebarModel, catalog: WorkspaceCatalog) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 236, height: 320),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TerminalWorkspaceView(model: model, catalog: catalog))
        return window
    }

    @Test func collapsingProjectRefreshesOnlyTheProjectList() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (catalog, projectID) = try scrollableCatalog(defaults: defaults)
        let model = TerminalSidebarModel()
        let window = workspaceWindow(model: model, catalog: catalog)
        defer { window.close() }
        await layout([window])
        let scroll = try #require(window.contentView.flatMap(scrollView(in:)))
        let document = try #require(scroll.documentView)
        let expanded = document.bounds.height
        try #require(expanded > scroll.documentVisibleRect.height)
        var updates = 0
        let observation = model.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }

        catalog.toggleCollapsed(for: projectID)
        await layout([window])
        await layout([window])
        #expect(document.bounds.height < expanded)
        #expect(updates == 0)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func reactivatingCachedWorkspaceRevealsTheSameFocusedSession() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("workspace", forKey: "TerminalSidebarMode")
        let (catalog, projectID) = try scrollableCatalog(defaults: defaults)

        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        config.workspaceSession.projectID = projectID
        let surface = Ghostty.SurfaceView(handle, baseConfig: config)
        let first = TerminalController(app, withSurfaceTree: .init(view: surface))
        let second = TerminalController(app, withSurfaceTree: .init())
        defer {
            first.window?.close()
            second.window?.close()
        }
        for controller in [first, second] {
            let window = TerminalWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 320),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.tabbingIdentifier = suite
            controller.window = window
            controller.sidebar.attach(to: window, config: Ghostty.Config(config: nil), defaults: defaults)
        }
        first.focusedSurface = surface
        let parent = try #require(first.window)
        let child = try #require(second.window)
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        let group = try #require(parent.tabGroup)
        group.selectedWindow = parent
        first.sidebar.refresh()
        // Keep the real list mounted throughout so onAppear cannot mask a missed navigation.
        let host = workspaceWindow(model: first.sidebar, catalog: catalog)
        defer { host.close() }
        await layout([host])
        await layout([host])
        let scroll = try #require(host.contentView.flatMap(scrollView(in:)))
        let document = try #require(scroll.documentView)
        // The session is the last row, followed only by the 6 pt bottom padding.
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        first.sidebar.refresh()
        await layout([host])
        try #require(scroll.documentVisibleRect.maxY < document.bounds.height - 100)

        group.selectedWindow = child
        first.sidebar.refresh()
        try #require(first.sidebar.tabs.isEmpty)
        group.selectedWindow = parent
        first.sidebar.refresh()
        await layout([host])
        await layout([host])
        #expect(scroll.documentVisibleRect.maxY >= document.bounds.height - 6)
    }

    private final class DisclosureState: ObservableObject {
        @Published var collapsed = true
        @Published var target: WorkspaceScrollTarget?
        let rows = (0..<21).map { _ in UUID() }
        var click: (() -> Void)?
    }

    private struct DisclosureList: View {
        @ObservedObject var state: DisclosureState
        let count: Int
        private static let headerHeight: CGFloat = 28
        private static let rowHeight: CGFloat = 40

        static func height(for count: Int) -> CGFloat {
            headerHeight + rowHeight * CGFloat(count)
        }

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        WorkspaceDisclosure(target: state.target, collapsed: state.collapsed, spacing: 0, hasRows: true) {
                            count
                        } toggle: {
                            state.collapsed.toggle()
                        } header: { click in
                            Text("Project").frame(height: Self.headerHeight)
                                .onAppear { if count == 16 { state.click = click } }
                        } rows: {
                            ForEach(state.rows.prefix(count), id: \.self) { _ in
                                Text("Session").frame(height: Self.rowHeight)
                            }
                        }
                    }
                }
                .onChange(of: state.target) { _, target in
                    if let target { proxy.scrollTo(target.id) }
                }
            }
        }
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func restoredSplitRemainsVisibleAfterItsGroupWasDissolved() throws {
        let app = try #require((NSApp?.delegate as? AppDelegate)?.ghostty.app)
        let group = WorkspaceTaskGroup(id: UUID(), name: "任务")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var project = WorkspaceProject(id: UUID(), directory: directory, name: "Project", groups: [group])
        let entries = [group.id, nil, UUID()].enumerated().map { index, id in
            var config = Ghostty.SurfaceConfiguration()
            config.workspaceSession = WorkspaceSession(projectID: project.id, groupID: id)
            config.workingDirectory = directory.path
            let surface = Ghostty.SurfaceView(app, baseConfig: config)
            return WorkspaceSection.Entry(surface: surface, location: WorkspaceLocation(tab: 1, split: index + 1))
        }
        let grouped = WorkspaceSection(project: project, entries: entries).groupedEntries()
        #expect(grouped[group.id]?.map(\.id) == [entries[0].id])
        #expect(grouped[nil]?.map(\.id) == [entries[1].id, entries[2].id])
        project.groups = []
        let dissolved = WorkspaceSection(project: project, entries: entries).groupedEntries()
        #expect(dissolved[nil]?.map(\.id) == entries.map(\.id))
    }

    @Test func restoredSurfacePreservesGroupAndAcceptsLegacySession() throws {
        let project = UUID()
        let group = UUID()
        let legacy = Data(#"{"projectID":"\#(project)"}"#.utf8)
        let session = try JSONDecoder().decode(WorkspaceSession.self, from: legacy)
        #expect(session.projectID == project)

        let data = Data(#"{"projectID":"\#(project)","groupID":"\#(group)"}"#.utf8)
        let restored = try JSONDecoder().decode(WorkspaceSession.self, from: data)
        let saved = try JSONEncoder().encode(restored)
        let fields = try #require(JSONSerialization.jsonObject(with: saved) as? [String: String])
        #expect(fields["groupID"] == group.uuidString)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func groupingAndDissolvingPreserveManualOrderWithoutMovingNativeSplits() throws {
        let first = WorkspaceTaskGroup(id: UUID(), name: "第一组")
        let second = WorkspaceTaskGroup(id: UUID(), name: "第二组")
        let project = WorkspaceProject(
            id: UUID(), directory: URL(fileURLWithPath: "/dev/null"), name: "Project", groups: [first, second]
        )
        let entries = try makeEntries(project)
        let native = entries.map(\.id)
        let all = Set(native)
        func section() -> WorkspaceSection {
            WorkspaceSection(project: project, entries: entries.sorted {
                ($0.surface.workspaceSession.order ?? .max) < ($1.surface.workspaceSession.order ?? .max)
            })
        }
        func members(_ id: UUID?) -> [UUID] { section().groupedEntries()[id]?.map(\.id) ?? [] }
        let model = TerminalSidebarModel()
        model.moveSession(entries[1].surface, in: section(), by: -1)
        section().moveMembers([native[0], native[1]], to: first.id)
        #expect(members(first.id) == [native[1], native[0]])
        section().moveMembers([native[2]], to: second.id)
        section().moveMembers(all, to: second.id)
        #expect(members(second.id) == [native[2], native[1], native[0]])
        model.moveSession(entries[0].surface, in: section(), by: -1)
        section().moveMembers(all, to: nil)
        #expect(members(nil) == [native[2], native[0], native[1]])
        #expect(entries.map(\.id) == native)
        #expect(entries.map(\.location.tab) == [1, 1, 2])
        #expect(entries.map(\.location.split) == [1, 2, nil])
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func editorIdentifiesOnlyAmbiguousRowsByTabAndSplit() throws {
        let project = WorkspaceProject(id: UUID(), directory: URL(fileURLWithPath: "/dev/null"), name: "Project")
        let entries = try makeEntries(project)
        let section = WorkspaceSection(project: project, entries: entries)
        let rows = WorkspaceGroupEditor.rows(in: section, editing: nil)
        let positions = [
            localized("Tab \(1) · Split \(1)"),
            localized("Tab \(1) · Split \(2)"),
            localized("Tab \(2)"),
        ]
        #expect(rows.map(\.position) == positions)
        let labels = positions.map { ["任务", $0, "Shell"].joined(separator: localized(", ")) }
        #expect(rows.map(\.accessibilityLabel) == labels)
        entries[2].surface.titleOverride = "另一任务"
        let unique = try #require(WorkspaceGroupEditor.rows(in: section, editing: nil).last)
        #expect(unique.position == nil)
        #expect(unique.accessibilityLabel == ["另一任务", "Shell"].joined(separator: localized(", ")))
    }

    private func makeEntries(_ project: WorkspaceProject) throws -> [WorkspaceSection.Entry] {
        let app = try #require((NSApp?.delegate as? AppDelegate)?.ghostty.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = project.id
        config.workingDirectory = project.directory.path
        config.workspaceTitle = "任务"
        return [WorkspaceLocation(tab: 1, split: 1), .init(tab: 1, split: 2), .init(tab: 2, split: nil)].map {
            WorkspaceSection.Entry(surface: Ghostty.SurfaceView(app, baseConfig: config), location: $0)
        }
    }

    @Test func onlyAVisibleWorkspaceExpandsAnExistingGroupForNavigation() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let group = try catalog.saveGroup(in: project.id, name: "任务")
        let session = WorkspaceSession(projectID: project.id, groupID: group)
        let workspace = TerminalSidebarModel()
        workspace.setMode(.workspace)
        let light = TerminalSidebarModel()
        catalog.setCollapsed(true, for: project.id)
        catalog.setGroupCollapsed(true, in: project.id, groupID: group)
        light.revealSession(session, in: catalog)
        workspace.setVisible(false)
        workspace.revealSession(session, in: catalog)
        workspace.setVisible(true)
        workspace.revealSession(WorkspaceSession(projectID: project.id, groupID: UUID()), in: catalog)
        #expect(catalog.projects.first?.isCollapsed == true)
        #expect(catalog.projects.first?.group(group)?.isCollapsed == true)
        workspace.revealSession(session, in: catalog)
        #expect(catalog.projects.first?.isCollapsed == false)
        #expect(catalog.projects.first?.group(group)?.isCollapsed == false)
    }

    @Test func catalogPersistsTaskGroupsAndDissolvesWithoutLosingHistory() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let groupID = try catalog.saveGroup(in: project.id, name: "  文章搜索 ")
        #expect(throws: WorkspaceGroupError.duplicate) {
            try catalog.saveGroup(in: project.id, name: "文章搜索")
        }
        #expect(throws: WorkspaceGroupError.empty) {
            try catalog.saveGroup(in: project.id, name: "\n ")
        }
        let conversation = UUID()
        catalog.recordConversation(conversation, tool: .codex, title: nil, projectID: project.id,
                                   directory: project.directory, groupID: groupID)
        catalog.setGroupCollapsed(true, in: project.id, groupID: groupID)
        let restored = WorkspaceCatalog(defaults: defaults)
        let saved = try #require(restored.projects.first)
        #expect(saved.group(groupID)?.isCollapsed == true)
        #expect(saved.group(groupID)?.name == "文章搜索")
        #expect(saved.conversations?.first?.groupID == groupID)
        let renamed = try restored.saveGroup(in: project.id, name: "搜索", editing: saved.group(groupID))
        #expect(renamed == groupID)
        restored.dissolveGroup(in: project.id, groupID: groupID)
        let updated = try #require(WorkspaceCatalog(defaults: defaults).projects.first)
        #expect(updated.group(groupID) == nil)
        #expect(updated.conversations?.first?.sessionID == conversation)
        #expect(updated.conversations?.first?.groupID == nil)
        #expect(throws: WorkspaceGroupError.changed) {
            try restored.saveGroup(in: project.id, name: "失效", editing: saved.group(groupID))
        }
    }
}
