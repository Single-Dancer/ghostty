import AppKit
import Testing
@testable import Ghostty

struct WorkspaceSessionSearchTests {
    private let shell = WorkspaceSessionSearch.Entry(
        id: UUID(), title: "本地服务", location: .init(tab: 1, split: nil),
        directory: "/Users/dev/工程 资料/Server"
    )
    private let search = WorkspaceSessionSearch.Entry(
        id: UUID(), title: "搜索优化", location: .init(tab: 2, split: 1),
        project: "demo", group: "文章搜索", directory: "/repo/demo/apps/site", tool: .codex
    )
    private let review = WorkspaceSessionSearch.Entry(
        id: UUID(), title: "代码审查", location: .init(tab: 2, split: 2),
        project: "demo", group: "文章搜索", directory: "/repo/demo/apps/site", tool: .claude
    )

    @Test func filtersByAllWordsAcrossFieldsWithoutReadingTerminalContents() {
        var picker = WorkspaceSessionSearch(entries: [shell, search, review], current: search.id)
        picker.filter("  DEMO 文章\t审查\nSITE ")
        #expect(picker.matches.map(\.id) == [review.id])
        picker.filter("claude code")
        #expect(picker.selectedID == review.id)
        picker.filter("资料/ser SHELL")
        #expect(picker.selectedID == shell.id)
        picker.filter("文章 本地")
        #expect(picker.matches.isEmpty)
        #expect(picker.selectedID == nil)
        picker.move(.down)
        #expect(picker.selectedID == nil)
    }

    @Test func filteringRevealsTheSelectionEvenWhenItsIDIsUnchanged() {
        let entries = (1...11).map { tab in
            WorkspaceSessionSearch.Entry(
                id: UUID(), title: tab == 11 ? "demo 后台任务" : "终端 \(tab)",
                location: .init(tab: tab, split: nil), project: "demo"
            )
        }
        let current = entries[10].id
        var picker = WorkspaceSessionSearch(entries: entries, current: current)
        let initial = picker.scrollTarget
        picker.filter("dem")
        let reordered = picker.scrollTarget
        #expect(picker.matches.first?.id == current)
        #expect(reordered?.id == current)
        #expect(reordered != initial)
        picker.filter("demo")
        let refined = picker.scrollTarget
        #expect(refined?.id == current)
        #expect(refined != reordered)
        picker.filter("")
        #expect(picker.matches.last?.id == current)
        #expect(picker.scrollTarget == initial)
    }

    @Test func changingLanguageRefiltersUntitledSessionsWithoutLosingTheSelection() {
        let untitled = WorkspaceSessionSearch.Entry(id: UUID(), title: "", location: .init(tab: 1, split: nil))
        let named = WorkspaceSessionSearch.Entry(id: UUID(), title: "终端日志", location: .init(tab: 2, split: nil))
        var picker = WorkspaceSessionSearch(entries: [untitled, named], current: untitled.id)
        picker.refreshLanguage(terminalTitle: "终端")
        picker.filter("终端")
        #expect(picker.matches.map(\.id) == [untitled.id, named.id])
        picker.move(.down)
        picker.refreshLanguage(terminalTitle: "Terminal")
        #expect(picker.matches.map(\.id) == [named.id])
        #expect(picker.selectedID == named.id)
        picker.refreshLanguage(terminalTitle: "终端")
        #expect(picker.matches.map(\.id) == [untitled.id, named.id])
        #expect(picker.selectedID == named.id)

        picker.filter("Terminal")
        #expect(picker.matches.isEmpty)
        picker.refreshLanguage(terminalTitle: "Terminal")
        #expect(picker.matches.map(\.id) == [untitled.id])
        #expect(picker.selectedID == nil)
        picker.move(.down)
        #expect(picker.selectedID == untitled.id)
        picker.refreshLanguage(terminalTitle: "終端機")
        #expect(picker.matches.isEmpty)
        #expect(picker.selectedID == nil)
    }

    @Test func changingLanguagePreservesAnUnfilteredManualSelection() {
        var picker = WorkspaceSessionSearch(entries: [shell, search, review], current: search.id)
        picker.move(.down)
        picker.refreshLanguage(terminalTitle: "終端機")
        #expect(picker.selectedID == review.id)
    }

    @Test func losingTheSelectedSessionToTranslationRequiresAnExplicitChoice() {
        let untitled = WorkspaceSessionSearch.Entry(id: UUID(), title: "", location: .init(tab: 1, split: nil))
        let first = WorkspaceSessionSearch.Entry(id: UUID(), title: "终端日志", location: .init(tab: 2, split: nil))
        let last = WorkspaceSessionSearch.Entry(id: UUID(), title: "终端设置", location: .init(tab: 3, split: nil))
        var picker = WorkspaceSessionSearch(entries: [untitled, first, last], current: untitled.id)
        picker.refreshLanguage(terminalTitle: "终端")
        picker.filter("终端")
        #expect(picker.selectedID == untitled.id)
        picker.refreshLanguage(terminalTitle: "Terminal")
        #expect(picker.matches.map(\.id) == [first.id, last.id])
        #expect(picker.selectedID == nil)
        #expect(picker.scrollTarget == nil)
        picker.refreshLanguage(terminalTitle: "終端機")
        #expect(picker.selectedID == nil)
        var backwards = picker
        picker.move(.down)
        #expect(picker.selectedID == first.id)
        backwards.move(.up)
        #expect(backwards.selectedID == last.id)
    }

    @Test func preservesIdentityForDuplicateNamesAndWrapsWithinResults() {
        let other = WorkspaceSessionSearch.Entry(
            id: UUID(), title: review.title, location: .init(tab: 3, split: nil), project: "另一项目"
        )
        var picker = WorkspaceSessionSearch(entries: [shell, search, review, other], current: search.id)
        #expect(picker.selectedID == search.id)
        picker.filter("审查")
        #expect(picker.selectedID == review.id)
        picker.move(.up)
        #expect(picker.selectedID == other.id)
        picker.move(.down)
        #expect(picker.selectedID == review.id)
        picker.filter("另一项目")
        #expect(picker.selectedID == other.id)
        picker.filter("  ")
        #expect(picker.matches.map(\.id) == [shell.id, search.id, review.id, other.id])
        #expect(picker.selectedID == search.id)
    }

    @Test func nameMatchesPrecedeGroupMatchesAndTiesKeepTheirOrder() {
        var picker = WorkspaceSessionSearch(entries: [review, search], current: nil)
        picker.filter("搜索")
        #expect(picker.matches.map(\.id) == [search.id, review.id])
        picker.filter("demo")
        #expect(picker.matches.map(\.id) == [review.id, search.id])
    }

    @Test func tabAliasesDistinguishMatchingSessionsAndRankAsNames() {
        let production = WorkspaceSessionSearch.Entry(
            id: UUID(), title: "zsh", location: .init(tab: 2, split: nil),
            directory: "/repo/服务", tabTitle: "服务·生产"
        )
        let staging = WorkspaceSessionSearch.Entry(
            id: UUID(), title: "zsh", location: .init(tab: 3, split: nil),
            directory: "/repo/服务", tabTitle: "服务·测试"
        )
        var related = search
        related.group = "服务"
        var picker = WorkspaceSessionSearch(entries: [related, production, staging], current: nil)
        picker.filter("服务")
        #expect(picker.matches.map(\.displayTitle) == ["服务·生产 · zsh", "服务·测试 · zsh", "搜索优化"])

        var split = review
        split.tabTitle = "生产检查"
        #expect(split.displayTitle == "代码审查 · 生产检查")
        split.tabTitle = split.title
        #expect(split.displayTitle == split.title)
        split.tabTitle = ""
        #expect(split.displayTitle == split.title)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func pendingLaunchKeepsAgentIdentityAndDoesNotMatchShell() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        func pending(_ tool: WorkspaceAgent?, title: String? = nil) throws -> Ghostty.SurfaceView {
            var config = Ghostty.SurfaceConfiguration()
            config.workspaceSession.projectID = UUID()
            config.workingDirectory = "/dev/null" // Force directory recovery without starting a process.
            config.workspaceAgent = tool
            config.workspaceTitle = title
            let view = Ghostty.SurfaceView(handle, baseConfig: config)
            try #require(view.pendingWorkspaceLaunch != nil && view.workspaceAgent == nil)
            return view
        }
        let codex = try pending(.codex, title: "待恢复")
        let claude = try pending(.claude)
        let terminal = try pending(nil)
        let tree = try SplitTree(view: codex)
            .inserting(view: claude, at: codex, direction: .right)
            .inserting(view: terminal, at: claude, direction: .right)
        let controller = TerminalController(app, withSurfaceTree: tree)
        let window = try #require(controller.window)
        defer { window.close() }
        var picker = controller.sidebar.sessionSearch(in: .shared)
        picker.filter("Codex")
        #expect(picker.matches.map(\.id) == [codex.id])
        #expect(picker.matches.first?.title == "待恢复")
        picker.filter("Claude")
        #expect(picker.matches.map(\.id) == [claude.id])
        #expect(picker.matches.first?.title == WorkspaceAgent.claude.rawValue)
        picker.filter("Shell")
        #expect(picker.matches.map(\.id) == [terminal.id])
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func worktreeRemainsSearchableWhenCurrentDirectoryChangesOrClears() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        for tool in [WorkspaceAgent.codex, nil] {
            var config = Ghostty.SurfaceConfiguration()
            config.workspaceAgent = tool
            config.workspaceSession.projectID = UUID()
            config.workspaceProjectDirectory = URL(fileURLWithPath: "/repo/demo")
            config.workspaceWorktree = WorkspaceWorktree(
                directory: URL(fileURLWithPath: "/repo/checkout-feature"),
                gitDirectory: URL(fileURLWithPath: "/repo/demo/.git/worktrees/checkout-feature")
            )
            config.workingDirectory = "/dev/null" // Keep the checkout metadata without starting a process.
            let surface = Ghostty.SurfaceView(handle, baseConfig: config)
            let controller = TerminalController(app, withSurfaceTree: .init(view: surface))
            let window = try #require(controller.window)
            defer { window.close() }
            for path in [nil, "", "/tmp/other-project"] {
                surface.pwd = path
                var picker = controller.sidebar.sessionSearch(in: .shared)
                picker.filter("checkout-feature")
                let entry = try #require(picker.matches.first { $0.id == surface.id })
                #expect(entry.directory == (path == "" ? nil : path))
                picker.filter("checkout-feature other-project")
                #expect(picker.matches.isEmpty == (path != "/tmp/other-project"))
            }
        }
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func hiddenSidebarUsesNativeTabOrderAndOnlyIndexesTheCurrentWindowGroup() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null" // Placeholder views start no child processes.
        let home = TerminalController(app, withBaseConfig: config)
        let parent = try #require(home.window)
        defer { parent.close() }
        let projectless = try #require(home.surfaceTree.first)
        let first = Ghostty.SurfaceView(handle, baseConfig: config)
        let second = Ghostty.SurfaceView(handle, baseConfig: config)
        let split = try SplitTree(view: first).inserting(view: second, at: first, direction: .right)
        let sibling = TerminalController(app, withSurfaceTree: split)
        let child = try #require(sibling.window)
        defer { child.close() }
        sibling.titleOverride = "审查进度"
        parent.tabbingIdentifier = UUID().uuidString
        child.tabbingIdentifier = parent.tabbingIdentifier
        home.sidebar.setVisible(false)
        let separate = home.sidebar.sessionSearch(in: .shared)
        #expect(separate.entries.map(\.id) == [projectless.id])
        try #require(parent.addTabbedWindowSafely(child, ordered: .above))
        parent.tabGroup?.selectedWindow = parent
        var picker = home.sidebar.sessionSearch(in: .shared)
        #expect(picker.entries.map(\.id) == [projectless.id, first.id, second.id])
        #expect(picker.entries.map(\.location.tab) == [1, 2, 2])
        #expect(picker.entries.map(\.location.split) == [nil, 1, 2])
        picker.filter("审查进度")
        #expect(picker.matches.map(\.id) == [first.id, second.id])
        #expect(!home.sidebar.isVisible && home.sidebar.tabs.isEmpty)
    }
}
