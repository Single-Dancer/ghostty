import AppKit
import GhosttyKit
import Testing
@testable import Ghostty

struct WorkspaceGlobalSearchTests {
    @Test func snippetHandlesHugeSingleLineAndFoldedMatches() async {
        let output = String(repeating: "x", count: 50_000) + "临界 CAFÉ 完成\nsecond"
        let line = await WorkspaceOutputSearch.searchPage(output, matching: "café")
        #expect(line.match?.snippet.contains("CAFÉ") == true)
        #expect(line.match?.needle == "CAFÉ")
        #expect((line.match?.snippet.count ?? 0) <= 164)
        let empty = await WorkspaceOutputSearch.searchPage(output, matching: "")
        #expect(empty.match == nil)
    }

    @Test func matchesAcrossSoftWrapsOnlyAndPreservesExactUnicodeBytes() async {
        let next = await WorkspaceOutputSearch.searchPage("FE\u{301} done\nlast", matching: "café")
        let wrap = await WorkspaceOutputSearch.searchPage("prefix CA", following: next.continuation, matching: "café")
        #expect(wrap.match?.needle.utf8.elementsEqual("CAFE\u{301}".utf8) == true)
        #expect(wrap.match?.snippet == "prefix CAFÉ done")
        let hardBreak = await WorkspaceOutputSearch.searchPage("CA\n", following: next.continuation, matching: "café")
        #expect(hardBreak.match == nil)
        let huge = await WorkspaceOutputSearch.searchPage(String(repeating: "x", count: 50_000), matching: "absent")
        #expect(huge.continuation.count <= 120)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func indexesOnlyWorkspaceWindowsAndProjectsOnDemand() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let windows = (0..<3).map { _ in TerminalController(app, withBaseConfig: config) }
        defer { windows.forEach { $0.window?.close() } }
        for (index, controller) in windows.enumerated() {
            let window = try #require(controller.window)
            window.tabbingIdentifier = UUID().uuidString
            controller.sidebar.setMode(index == 2 ? .light : .workspace)
        }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let first = windows[0].sidebar
        let otherID = try #require(windows[1].surfaceTree.first?.id)
        let lightID = try #require(windows[2].surfaceTree.first?.id)
        let local = first.sessionSearch(in: catalog)
        #expect(!local.entries.contains { $0.id == otherID })
        let global = first.workspaceSearch(in: catalog)
        #expect(global.entries.filter { $0.id == otherID }.count == 1)
        let unsearched = try #require(global.entries.first { $0.id == otherID })
        #expect(WorkspaceSwitchTarget(entry: unsearched, scope: .output, query: "unsent") == nil)
        #expect(!global.entries.contains { $0.id == lightID })
        #expect(global.entries.contains { $0.newProject?.id == project.id })
        #expect(windows[2].sidebar.workspaceSearch(in: catalog).entries.isEmpty)
        #expect(WorkspaceSearchScope.available(hidden: true) == [.window, .all])
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func readsDistinctPagesBeyondTheViewport() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        await prepareFieldEditorDataDetector()
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = FileManager.default.temporaryDirectory.path
        config.command = """
        /bin/sh -c 'echo older CAFÉ; echo newer CAFÉ; for i in $(/usr/bin/seq 1 780); do echo marker-$i-end; done; /bin/sleep 12'
        """
        let controller = TerminalController(app, withBaseConfig: config)
        let window = try #require(controller.window)
        defer { window.close() }
        config.command = "/bin/sleep 12"
        let source = TerminalController(app, withBaseConfig: config)
        let otherWindow = try #require(source.window)
        defer { otherWindow.close() }
        otherWindow.tabbingIdentifier = UUID().uuidString
        source.sidebar.setMode(.workspace)
        controller.sidebar.setMode(.workspace)
        let surface = try #require(controller.surfaceTree.first)
        window.tabbingIdentifier = UUID().uuidString
        window.orderBack(nil)
        for _ in 0..<125 {
            if surface.cachedVisibleContents.get().contains("marker-780-end") { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        try #require(surface.cachedVisibleContents.get().contains("marker-780-end"))
        let middle = try read(surface, rows: 350..<450)
        #expect(middle.contains("marker-405-end"))
        #expect(!middle.contains("marker-102-end"))
        let recent = try read(surface, rows: 700..<760)
        #expect(recent.contains("marker-734-end"))
        #expect(!recent.contains("marker-405-end"))
        // A background split can receive output without a scrollbar action.
        // Its retained history must still be searchable.
        surface.scrollbar = nil
        let entries = source.sidebar.workspaceSearch(in: .shared).entries.filter { $0.id == surface.id }
        try #require(entries.count == 1)
        let matches = try await WorkspaceOutputSearch.find("marker-405-end", in: entries)
        if UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey) {
            #expect(matches.isEmpty)
        } else {
            #expect(matches.first?.snippet == "marker-405-end")
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try await WorkspaceOutputSearch.find("cancelled", in: entries)
            }
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            let missing = try await WorkspaceOutputSearch.find("not-in-any-page", in: entries)
            #expect(missing.isEmpty)
            let accent = try await WorkspaceOutputSearch.find("café", in: entries)
            #expect(accent.first?.snippet == "newer CAFÉ")
            #expect(accent.first?.outputMatch?.needle == "CAFÉ")
            try await checkNavigation(source, surface, try #require(matches.first), try #require(accent.first))
        }
        controller.sidebar.setMode(.light)
        let closed = try await WorkspaceOutputSearch.find("marker-405-end", in: entries)
        #expect(closed.isEmpty)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func ignoresClearedAlternateScreenRows() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = FileManager.default.temporaryDirectory.path
        // ED 22 leaves the cleared rows in the page even without scrollback.
        config.command = #"""
        /bin/sh -c 'printf "\\033[?1049hcleared-marker\\r\\n\\033[22J\\033[Hvisible-marker"; exec /bin/sleep 10'
        """#
        let controller = TerminalController(app, withBaseConfig: config)
        let window = try #require(controller.window)
        defer { window.close() }
        controller.sidebar.setMode(.workspace)
        let surface = try #require(controller.surfaceTree.first)
        for _ in 0..<125 {
            if surface.cachedVisibleContents.get().contains("visible-marker") { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        try #require(surface.cachedVisibleContents.get().contains("visible-marker"))
        let entries = controller.sidebar.workspaceSearch(in: .shared).entries.filter { $0.id == surface.id }
        let visible = try await WorkspaceOutputSearch.find("visible-marker", in: entries)
        #expect(visible.count == (UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey) ? 0 : 1))
        let cleared = try await WorkspaceOutputSearch.find("cleared-marker", in: entries)
        #expect(cleared.isEmpty)
    }

    @MainActor
    private func read(_ view: Ghostty.SurfaceView, rows: Range<UInt32>? = nil) throws -> String {
        let surface = try #require(view.surface)
        // After navigating to a match, the viewport's TOP_LEFT pin can
        // retain the match column. Read the first row from column zero.
        let tag = rows == nil ? GHOSTTY_POINT_VIEWPORT : GHOSTTY_POINT_SCREEN
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: rows?.lowerBound ?? 0),
            bottom_right: ghostty_point_s(
                tag: tag, coord: rows == nil ? GHOSTTY_POINT_COORD_BOTTOM_RIGHT : GHOSTTY_POINT_COORD_EXACT,
                x: .max, y: rows?.last ?? 0
            ),
            rectangle: false
        )
        var text = ghostty_text_s()
        try #require(ghostty_surface_read_text(surface, selection, &text))
        defer { ghostty_surface_free_text(surface, &text) }
        return String(cString: text.text)
    }

    // Repeated navigation makes the search field resign immediately. On macOS 27.3
    // a cold AppKit data detector can block that handoff and stall XCTest while it
    // reports the priority inversion. Remove this once AppKit loads it asynchronously.
    @MainActor
    private func prepareFieldEditorDataDetector() async {
        let checker = NSSpellChecker.shared
        let tag = NSSpellChecker.uniqueSpellDocumentTag()
        defer { checker.closeSpellDocument(withTag: tag) }
        let text = "marker-405-end"
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = checker.requestChecking(
                of: text,
                range: NSRange(text.startIndex..., in: text),
                types: NSTextCheckingResult.CheckingType.link.rawValue,
                options: nil,
                inSpellDocumentWithTag: tag
            ) { _, _, _, _ in done.resume() }
        }
    }

    @MainActor
    private func checkNavigation(
        _ controller: TerminalController,
        _ surface: Ghostty.SurfaceView,
        _ middle: WorkspaceSessionSearch.Entry,
        _ accent: WorkspaceSessionSearch.Entry
    ) async throws {
        let sidebar = controller.sidebar
        let first = try #require(WorkspaceSwitchTarget(entry: middle, scope: .output, query: "marker-405-end"))
        let second = try #require(WorkspaceSwitchTarget(entry: accent, scope: .output, query: "café"))
        #expect(second.query == "CAFÉ")
        func waitForSelection(_ index: UInt, needle: String, visible: String) async throws {
            for _ in 0..<100 {
                if surface.searchState?.needle.text == needle,
                   surface.searchState?.selected == index,
                   try read(surface).contains(visible) { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            let state = surface.searchState
            let viewport = try read(surface)
            Issue.record("""
            Expected \(visible) at selection \(index). Observed selected=\(String(describing: state?.selected)), \
            total=\(String(describing: state?.total)), needleMatches=\(state?.needle.text == needle), \
            visible=\(viewport.contains(visible)), containsNeedle=\(viewport.contains(needle)).
            """)
        }
        #expect(sidebar.switchAcrossWindows(first))
        try await waitForSelection(0, needle: first.query, visible: first.query)
        #expect(sidebar.switchAcrossWindows(first))
        #expect(sidebar.switchAcrossWindows(second))
        try await waitForSelection(0, needle: second.query, visible: "newer CAFÉ")
        #expect(surface.navigateSearchToNext())
        try await waitForSelection(1, needle: second.query, visible: "older CAFÉ")
        #expect(sidebar.switchAcrossWindows(second))
        try await waitForSelection(0, needle: second.query, visible: "newer CAFÉ")

        let owner = try #require(TerminalController.controller(owning: surface) as? TerminalController)
        let window = try #require(owner.window)
        owner.sidebar.openCanvas()
        let canvas = try #require(owner.sidebar.canvas)
        canvas.selection = []
        window.orderOut(nil)
        try #require(sidebar.switchAcrossWindows(first))
        #expect(window.isVisible)
        #expect(owner.sidebar.canvas?.selected === surface)
        #expect(window.firstResponder !== surface)
        #expect(surface.searchState?.needle.text == first.query)
    }
}
