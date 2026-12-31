import AppKit
import GhosttyKit
import Testing
@testable import Ghostty

struct CommandTimelineTests {
    @Test func canonicalMatchesCrossSoftPagesOnly() async throws {
        func page(_ text: String, row: UInt32) -> TimelinePage {
            let cell = TimelineMatch.Cell(ghostty_timeline_cell_s(row: row, x: 2, width: 2))
            return TimelinePage(text: text, cells: Array(repeating: cell, count: text.utf8.count))
        }
        let needle = "错误 café"
        let start = await page("结果 错误 CA", row: 5).search(needle, after: nil)
        let end = page("FE\u{301} 重试", row: 6)
        let hit = await end.search(needle, after: start.carry)
        #expect(hit.match?.start.row == 5)
        #expect(hit.match?.end.row == 6)
        let hard = await page("错误 CA\n", row: 5).search(needle, after: nil)
        let miss = await end.search(needle, after: hard.carry)
        #expect(miss.match == nil)
        let multiline = await page("one\ntwo", row: 7).search("ONE\nTWO", after: nil)
        #expect(multiline.match == nil)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func aNewSplitResponderRevokesActionsBeforeSwiftUIUpdatesFocus() async throws {
        let owner = try await terminal("echo source-ready")
        let window = try #require(owner.window)
        defer { window.close() }
        let original = try #require(owner.surfaceTree.first)
        try await waitFor("source-ready", in: original)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null" // Only the original split needs a shell.
        let other = Ghostty.SurfaceView(try #require(owner.ghostty.app), baseConfig: config)
        owner.surfaceTree = try owner.surfaceTree.inserting(view: other, at: original, direction: .right)
        window.contentView?.addSubview(other)
        owner.focusedSurfaceDidChange(to: original)
        owner.toggleCommandTimeline()
        let panel = try #require(owner.sidebar.timeline)
        let editor = NSTextField(string: "search")
        window.contentView?.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        try #require(panel.source.current)
        try #require(window.makeFirstResponder(other))
        #expect(!panel.source.current)
        panel.close()
        #expect(window.firstResponder === other)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func searchesPastTheCommandPreviewWithoutAllowingInsertion() async throws {
        let owner = try await terminal(#"""
        printf "\033]133;A\007$ \033]133;B\007{\n"
        for i in $(/usr/bin/seq 1 520); do printf "\033]133;P;k=s\007> \033]133;B\007echo line\n"; done
        printf "\033]133;P;k=s\007> \033]133;B\007echo tail-marker; }\n\033]133;C\007"
        printf "\033]133;D;0\007\033]133;A;redraw=0\007ready> \033]133;B\007"
        """#)
        defer { owner.window?.close() }
        let view = try #require(owner.surfaceTree.first)
        try await waitFor("ready>", in: view)
        let source = CommandTimelineSource(view, owner: owner)
        let records = try await source.records(query: "", failedOnly: false)
        let record = try #require(records.first)
        try #require(record.incomplete && !record.hasOutput)
        #expect(!source.fill(record))
        let matches = try await source.records(query: "TAIL-marker", failedOnly: false)
        #expect(matches.map(\.id) == [record.id])
        #expect(matches.first?.match != nil)
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func searchesBeforeTheCopyLimitAndDoesNotReuseAnotherRun() async throws {
        let owner = try await terminal(#"""
        printf "\033]133;A\007$ \033]133;B\007check-api\n\033]133;C\007"
        echo "错误 401 FIRST 401"
        for i in $(/usr/bin/seq 1 3200); do echo "多字节输出多字节输出多字节输出多字节输出多字节输出多字节输出"; done
        printf "END-FAIL\n\033]133;D;1\007\033]133;A\007$ \033]133;B\007check-api\n\033]133;C\007"
        printf "SECOND 401\n\033]133;D;0\007\033]133;A;redraw=0\007$ \033]133;B\007ready-draft"
        """#)
        defer { owner.window?.close() }
        let view = try #require(owner.surfaceTree.first)
        try await waitFor("ready-draft", in: view)
        let source = CommandTimelineSource(view, owner: owner)
        let records = try await source.records(query: "CHECK-api", failedOnly: false)
        try #require(records.map(\.exitCode) == [0, 1])
        #expect(source.status()?.editable == false)
        #expect(!source.fill(records[0]))
        let errors = try await source.records(query: "错误 401 first", failedOnly: true)
        try #require(errors.map(\.id) == [records[1].id])
        #expect(errors.first?.match != nil)
        let both = try await source.records(query: "401", failedOnly: false)
        #expect(both.map(\.id) == records.map(\.id))
        let failed = try await source.output(records[1].id)
        #expect(failed.truncated)
        #expect(failed.text.utf8.count <= 256 * 1024)
        #expect(!failed.text.contains("�"))
        #expect(failed.text.hasSuffix("END-FAIL"))
        let success = try await source.output(records[0].id)
        #expect(success.text == "SECOND 401")
        #expect(!success.truncated)
        owner.sidebar.setMode(.workspace)
        #expect(source.status() == nil)
        #expect(!source.fill(records[0]))
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func clearingFromAPromptInvalidatesVisibleRuns() async throws {
        let owner = try await terminal(#"""
        printf "\033]133;A\007$ \033]133;B\007check\n\033]133;C\007old-output\n\033]133;D;1\007"
        printf "\033]133;A;redraw=0\007$ \033]133;B\007clear-ready"
        """#)
        defer { owner.window?.close() }
        let view = try #require(owner.surfaceTree.first)
        try await waitFor("clear-ready", in: view)
        let source = CommandTimelineSource(view, owner: owner)
        let records = try await source.records(query: "old-output", failedOnly: true)
        let original = try #require(records.first)
        let surface = try #require(view.surface)
        let action = "clear_screen"
        try #require(ghostty_surface_binding_action(surface, action, UInt(action.utf8.count)))
        for _ in 0..<100 where source.status(original.id)?.valid == true {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(source.status(original.id)?.valid == false)
        #expect(!source.reveal(original, cols: ghostty_surface_size(surface).columns))
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func livePasswordModeInvalidatesSelectionWithoutFocusPolling() async throws {
        let files = try WorkspaceFilesFixture()
        defer { files.cleanUp() }
        let owner = try await terminal(#"""
        stty icanon echo
        printf "\033]133;A\007$ \033]133;B\007check\n\033]133;C\007open-log\n\033]133;D;7\007"
        while [ ! -f prompt ]; do sleep 0.05; done
        stty icanon -echo && echo protected-log
        """#, directory: files.root.directory)
        defer { owner.window?.close() }
        let view = try #require(owner.surfaceTree.first)
        try await waitFor("open-log", in: view)
        owner.toggleCommandTimeline()
        let panel = try #require(owner.sidebar.timeline)
        panel.refresh()
        panel.query = "missing"
        panel.query = "open-log"
        for _ in 0..<125 where panel.loading { try await Task.sleep(for: .milliseconds(40)) }
        let record = try #require(panel.rows.first)
        panel.select(record)
        #expect(panel.selected?.exitCode == 7)
        try Data().write(to: files.root.directory.appendingPathComponent("prompt"))
        try await waitFor("protected-log", in: view)
        view.passwordInput = false
        panel.refresh()
        #expect(panel.protected)
        #expect(panel.rows.isEmpty)
        #expect(panel.selection == nil)
        #expect(panel.query.isEmpty)
        #expect(panel.source.status(record.id) == nil)
        #expect(!panel.source.fill(record))
    }

    @MainActor private func terminal(
        _ script: String, directory: URL = FileManager.default.temporaryDirectory
    ) async throws -> TerminalController {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = directory.path
        // The fixture sleeps after its final prompt. Mark those prompts
        // redraw=0 so a late window resize cannot erase the readiness marker.
        config.command = "/bin/sh -c 'echo fixture-ready; read start\n\(script)\nexec /bin/sleep 60'"
        let controller = TerminalController(app, withBaseConfig: config)
        controller.window?.tabbingIdentifier = UUID().uuidString
        controller.sidebar.setMode(.light)
        controller.window?.orderBack(nil)
        do {
            let view = try #require(controller.surfaceTree.first)
            try await waitFor("fixture-ready", in: view)
            let surface = try #require(view.surface)
            try #require(ghostty_surface_binding_action(surface, "text:\\r", 7))
            return controller
        } catch {
            controller.window?.close()
            throw error
        }
    }

    @MainActor private func waitFor(_ text: String, in view: Ghostty.SurfaceView) async throws {
        // A background window can show an earlier viewport while the shell
        // has already printed its completion marker on the active screen.
        for _ in 0..<200 where !view.cachedScreenContents.get().contains(text) {
            try await Task.sleep(for: .milliseconds(40))
        }
        try #require(view.cachedScreenContents.get().contains(text))
    }
}
