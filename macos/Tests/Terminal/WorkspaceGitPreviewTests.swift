import AppKit
import CoreServices
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceGitPreviewTests {
    private typealias Repository = WorkspaceGitChangesTests.Repository

    private func changedPreview(in repo: Repository) throws -> WorkspaceGitPreview {
        try repo.write("base\n", "sample.txt")
        try repo.git("add", "sample.txt")
        try repo.git("commit", "-m", "base")
        try repo.write("changed\n", "sample.txt")
        let review = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        review.refresh()
        return review
    }

    @Test(arguments: [CGFloat(320), 390, 679, 680, 768, 1440])
    func sectionPickerStaysInPlaceWhenSwitchingHistory(width: CGFloat) async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let review = try changedPreview(in: repo)
        defer { review.stop() }
        try await wait { review.canFind }

        let host = NSHostingView(rootView: WorkspaceGitPreviewView(review: review, sidebar: TerminalSidebarModel())
            .frame(width: width, height: 480))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        func sectionPicker(in view: NSView) -> NSSegmentedControl? {
            // Wide diffs have a second segmented control for unified/split mode.
            if let control = view as? NSSegmentedControl,
               (0..<44).contains(control.convert(control.bounds, to: host).midY) { return control }
            return view.subviews.lazy.compactMap { sectionPicker(in: $0) }.first
        }
        let control = try #require(sectionPicker(in: host))
        let frame = control.convert(control.bounds, to: host)
        #expect(abs(frame.midX - host.bounds.midX) <= 1)
        #expect(frame.maxX <= width - 68)
        review.showDetail = true
        review.hideFiles = true
        host.layoutSubtreeIfNeeded()
        try #require(sectionPicker(in: host) === control)
        #expect(control.convert(control.bounds, to: host) == frame)
        for segment in [1, 0] {
            control.selectedSegment = segment
            try #require(control.sendAction(control.action, to: control.target))
            if segment == 1 {
                try await wait { review.showingHistory && !review.history.loading && !review.history.graph.rows.isEmpty }
            } else {
                try await wait { review.canFind }
            }
            host.layoutSubtreeIfNeeded()
            let current = try #require(sectionPicker(in: host))
            #expect(current.convert(current.bounds, to: host) == frame)
            #expect(current === control)
        }
    }

    @Test(arguments: [false, true])
    func compactDetailBackReturnsToFilesAndKeepsDraft(comparing: Bool) async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let review = try changedPreview(in: repo)
        defer { review.stop() }
        try await wait { review.canFind }
        review.commitMessage = "draft"
        if comparing {
            review.selectSection(.history)
            try await wait { !review.history.loading }
            let commit = try #require(review.history.graph.rows.first?.id)
            review.showComparison(.commit(commit))
            try await wait { review.canFind }
        }
        let comparison = review.comparison
        let host = NSHostingView(rootView: WorkspaceGitPreviewView(review: review, sidebar: TerminalSidebarModel())
            .environment(\.accessibilityEnabled, true).frame(width: 390, height: 480))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }

        // Locate the lazy file row by path, independent of the draft or commit summary height.
        func fileRow() -> AnyObject? {
            host.layoutSubtreeIfNeeded()
            let bounds = host.accessibilityFrame()
            for rowY in stride(from: bounds.maxY, to: bounds.minY, by: -12) {
                let point = NSPoint(x: bounds.midX, y: rowY)
                if let button = host.accessibilityHitTest(point) as AnyObject?,
                   button.accessibilityHelp?() == "sample.txt" { return button }
            }
            return nil
        }
        try await wait { fileRow() != nil }
        let row = try #require(fileRow())
        try #require(row.accessibilityPerformPress?() == true)
        try await wait { review.showDetail }
        host.layoutSubtreeIfNeeded()
        try probe.send(.leftMouseDown, x: 22, y: 22)
        try probe.send(.leftMouseUp, x: 22, y: 22)
        try await wait { !review.showDetail && fileRow() != nil }
        #expect(review.comparison == comparison)
        #expect(review.commitMessage == "draft")
    }

    @Test func narrowWindowsNavigateWithoutShrinkingTheFileListOrEditor() {
        for width: CGFloat in [320, 390, 679] {
            let files = WorkspaceGitPreviewLayout(width: width, detail: false, hideFiles: false)
            #expect(files.filesWidth == width && files.contentWidth == 0)
            let detail = WorkspaceGitPreviewLayout(width: width, detail: true, hideFiles: false)
            #expect(detail.contentWidth == width && detail.filesWidth == 0)
        }
        for width: CGFloat in [680, 768, 1440] {
            let layout = WorkspaceGitPreviewLayout(width: width, detail: true, hideFiles: false)
            #expect(layout.filesWidth >= 220 && layout.contentWidth >= 420)
            #expect(layout.filesWidth + layout.contentWidth == width)
            let full = WorkspaceGitPreviewLayout(width: width, detail: true, hideFiles: true)
            #expect(full.filesWidth == 0 && full.contentWidth == width)
        }
    }

    @Test func closingSearchDiscardsFinalFieldWrite() {
        let review = WorkspaceGitPreview(source: UUID(), directory: FileManager.default.temporaryDirectory)
        review.search = "pending"
        review.search = nil
        review.searchText = ""
        #expect(review.search == nil)
    }

    @Test func watchReplaysSavesDuringScanAndIgnoresHistoryCompletion() async throws {
        let fixture = try Repository()
        defer { fixture.cleanUp() }
        let checkout = try WorkspaceCheckoutIdentity(fixture.root)
        let since = FSEventsGetCurrentEventId()
        let snapshot = try await WorkspaceGitChanges.snapshot(in: fixture.root)
        try #require(snapshot.files.isEmpty)
        try fixture.write("new\n", "during-scan")
        // Allow the save to enter event history before the stream exists.
        try await Task.sleep(for: .milliseconds(900))
        var changed = false
        let watch = try #require(WorkspaceGitPreviewWatch(root: fixture.root, checkout: checkout, since: since) {
            changed = true
        })
        defer { withExtendedLifetime(watch) {} }
        try await wait { changed }

        let review = WorkspaceGitPreview(source: UUID(), directory: fixture.root)
        defer { review.stop() }
        review.refresh()
        try await wait { !review.loading }
        try #require(!review.watchFailed && review.snapshot?.files.count == 1)
        try await Task.sleep(for: .milliseconds(650))
        #expect(!review.stale)
        try fixture.write("next\n", "after-scan")
        try await wait { review.stale }
    }

    @Test func filteredFileKeepsPreviewWithoutOfferingHunkStaging() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("a filter=canonical\n", ".gitattributes")
        for path in ["a", "b"] { try repo.write("old\n", path) }
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        for path in ["a", "b"] { try repo.write("new\n", path) }
        let review = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        defer { review.stop() }
        review.refresh()
        try await wait { review.canFind }
        #expect(review.selected?.path == "a")
        #expect(review.hunkAction == nil)
        review.move(1)
        try await wait { review.canFind }
        #expect(review.selected?.path == "b")
        #expect(review.hunkAction != nil)
    }

    @Test func openingAnotherFileNeverCombinesAnOldIndexWithNewWork() async throws {
        let fixture = try Repository()
        defer { fixture.cleanUp() }
        for path in ["a", "b"] { try fixture.write("base\n", path) }
        try fixture.git("add", ".")
        try fixture.git("commit", "-m", "base")
        for path in ["a", "b"] { try fixture.write("working\n", path) }
        let review = WorkspaceGitPreview(source: UUID(), directory: fixture.root)
        defer { review.stop() }
        review.refresh()
        try await wait { review.canFind }
        let second = try #require(review.groups[.unstaged]?.first { $0.path == "b" })
        let revision = review.revision
        try fixture.write("staged\n", "b")
        try fixture.git("add", "b")
        try fixture.write("edited again\n", "b")
        // Selection can race the first filesystem notification.
        review.select(second)
        try await wait {
            if case .loading = review.detail { return false }
            return true
        }
        #expect(review.revision == revision)
        #expect(review.stale)
        guard case .indexChanged = review.detail else {
            Issue.record("Expected a refresh action instead of a mixed comparison")
            return
        }
        review.refresh()
        try await wait { review.revision > revision }
        #expect(review.selected?.id == second.id)
        guard case .diff(let diff) = review.detail else {
            Issue.record("Expected the refreshed worktree comparison")
            return
        }
        #expect(diff.rows.compactMap { $0.old?.text } == ["staged"])
        #expect(diff.rows.compactMap { $0.new?.text } == ["edited again"])
    }

    @Test(arguments: [true, false])
    func byteOrderMarkOnlyEditsHaveAVisibleExplanation(adding: Bool) async throws {
        let fixture = try Repository()
        defer { fixture.cleanUp() }
        let plain = "abc\n"
        let marked = "\u{feff}" + plain
        try fixture.write(adding ? plain : marked, "notes")
        try fixture.git("add", "notes")
        try fixture.write(adding ? marked : plain, "notes")
        let review = WorkspaceGitPreview(source: UUID(), directory: fixture.root)
        defer { review.stop() }
        review.refresh()
        try await wait { review.revision > 0 }
        #expect(review.canFind)
        #expect(review.byteOrderMarkChange == (adding ? localized("Added UTF-8 BOM") : localized("Removed UTF-8 BOM")))
        review.move(1)
        #expect(review.byteOrderMarkChange == nil)
    }

    @Test func onlyChangedModesHavePermissionLabels() {
        var file = GitChangeFile(group: .unstaged, path: "run.sh", oldPath: nil, status: "M")
        file.newMode = "100755"
        #expect(file.modeChange == nil)
        file.oldMode = "100755"
        #expect(file.modeChange == nil)
        file.oldMode = "100644"
        #expect(file.modeChange?.title == localized("Added execute permission"))
        #expect(file.modeChange?.detail == "100644 → 100755")
        file.oldMode = "100755"
        file.newMode = "100644"
        #expect(file.modeChange?.title == localized("Removed execute permission"))
    }

    @Test func hidingAllChangesClosesTheSearchAndReleasesKeyboardFocus() async throws {
        let fixture = try Repository()
        defer { fixture.cleanUp() }
        try fixture.write("hello world\n", "a")
        try fixture.git("add", ".")
        try fixture.write("hello  world\n", "a")
        let review = WorkspaceGitPreview(source: UUID(), directory: fixture.root)
        defer { review.stop() }
        review.refresh()
        try await wait { review.canFind }
        let revision = review.revision
        review.search = "hello"
        review.focus = .search
        review.ignoringWhitespace = true
        try await wait { review.revision > revision }
        #expect(!review.canFind && review.canCompare)
        #expect(review.search == nil && review.focus != .search)
    }

    @Test func switchingFilesAndFiltersKeepsOnlyCurrentSelection() async throws {
        let fixture = try Repository()
        defer { fixture.cleanUp() }
        try fixture.write("before\n", "one")
        try fixture.git("add", ".")
        try fixture.write("after\n", "one")
        try fixture.write("private\n", "other")
        let review = WorkspaceGitPreview(source: UUID(), directory: fixture.root)
        defer { review.stop() }
        review.refresh()
        try await wait { !review.loading }
        #expect(review.failure == nil)
        #expect(review.selected?.group == .unstaged)
        review.move(1)
        #expect(review.selected?.group == .staged)
        review.filter = "other"
        #expect(review.selected == nil)
        review.move(1)
        #expect(review.selected?.group == .untracked)
        review.filter = "one"
        try await wait { review.revision > 0 }
        #expect(review.selected?.group == .unstaged)
        guard case .diff(let diff) = review.detail else {
            Issue.record("Expected selected file diff")
            return
        }
        #expect(diff.rows.compactMap { $0.old?.text } == ["before"])
        #expect(diff.rows.compactMap { $0.new?.text } == ["after"])
        review.collapsed.insert(.unstaged)
        review.move(1)
        #expect(review.selected?.group == .staged)
        review.refresh()
        try await wait { !review.loading }
        #expect(review.selected?.group == .staged)
    }

    @Test func refreshCannotFollowAReplacedWorktreeOrAncestor() async throws {
        let fixture = try Repository()
        defer { fixture.cleanUp() }
        let review = WorkspaceGitPreview(source: UUID(), directory: fixture.root)
        defer { review.stop() }
        review.refresh()
        try await wait { !review.loading }
        try #require(review.failure == nil)
        try FileManager.default.moveItem(at: fixture.root, to: fixture.folder.appendingPathComponent("previous"))
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: false)
        try fixture.git("init", "-b", "another")
        review.refresh()
        try await wait { !review.loading }
        #expect(review.failure != nil)
        #expect(review.snapshot?.branch != "another")
    }

    @Test func openingABranchRechecksTheActiveDirectory() async throws {
        let fixture = try Repository()
        defer { fixture.cleanUp() }
        let nested = fixture.root.appendingPathComponent("nested")
        try fixture.git("init", "-b", "inner", "nested")
        let review = WorkspaceGitPreview(source: UUID(), directory: nested, root: fixture.root)
        defer { review.stop() }
        review.refresh()
        try await wait { !review.loading }
        #expect(review.failure != nil)
        #expect(review.snapshot == nil)
    }

    @Test func openingAnUntrackedOnlyRepositoryRequiresExplicitFileSelection() async throws {
        let fixture = try Repository()
        defer { fixture.cleanUp() }
        try fixture.write("one\n", "notes")
        let review = WorkspaceGitPreview(source: UUID(), directory: fixture.root)
        defer { review.stop() }
        review.refresh()
        try await wait { !review.loading }
        #expect(review.groups[.untracked]?.count == 1)
        #expect(review.selected == nil)
        #expect(!review.canFind)
        review.move(1)
        try await wait { review.canFind }
        review.search = "one"
        review.focus = .search
        review.refresh()
        try await wait { !review.loading && review.revision == 2 }
        #expect(review.selected?.path == "notes")
        #expect(review.search == nil)
        #expect(review.focus == .code)
    }

    @Test func aFailedFilePreviewRetainsTheDiagnosticForAnotherLanguage() async throws {
        let fixture = try Repository()
        defer { fixture.cleanUp() }
        try fixture.write("one\n", "notes")
        let review = WorkspaceGitPreview(source: UUID(), directory: fixture.root)
        defer { review.stop() }
        review.refresh()
        try await wait { !review.loading }
        let file = try #require(review.snapshot?.files.first)
        try FileManager.default.moveItem(
            at: fixture.root.appendingPathComponent("notes"),
            to: fixture.root.appendingPathComponent("moved")
        )
        review.select(file)
        try await wait {
            if case .loading = review.detail { return false }
            return true
        }
        guard case .failed(let error) = review.detail, case WorkspaceGitError.gitMessage(let message) = error else {
            Issue.record("Expected a localizable file read failure")
            return
        }
        let english = String(localized: message, bundle: InterfaceLanguage.english.bundle)
        let chinese = String(localized: message, bundle: InterfaceLanguage.simplifiedChinese.bundle)
        #expect(english.hasPrefix("Only regular files"))
        #expect(chinese != english)
        #expect(review.selected?.id == file.id)
    }

    @Test func hunkControlsOnlyApplyToTheDisplayedRevision() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("a\nb\nc\n", "file")
        try repo.git("add", ".")
        try repo.write("A\nb\nC\n", "file")
        let review = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        defer { review.stop() }
        review.refresh()
        try await wait { review.canFind }
        let original = try #require(review.hunkAction)
        let revision = review.revision
        review.ignoringWhitespace = true
        try await wait { review.canFind }
        #expect(review.hunkAction == nil)
        review.ignoringWhitespace = false
        try await wait { review.canFind && review.revision > revision }
        original.perform(0)
        #expect(!review.busy)

        let current = try #require(review.hunkAction)
        current.perform(1)
        #expect(review.busy && review.hunkAction == nil)
        try await wait { !review.busy && review.canFind }
        #expect(review.operationError == nil)
        try await WorkspaceGitChangesTests().check(try #require(review.snapshot), .unstaged, "file", "a\nb\nC\n", "A\nb\nC\n")
    }

    @Test func staleWorkingEditsAndFailedCommitsKeepTheDraft() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("staged", "file")
        try repo.git("add", ".")
        try repo.write("first", "file")
        let review = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        defer { review.stop() }
        review.refresh()
        try await wait { review.canFind }
        review.commitMessage = "draft"
        let selected = try #require(review.selected)
        try repo.write("second", "file")
        review.perform(.index([selected]))
        #expect(review.busy && !review.canCommit)
        try await wait { !review.busy && review.canFind }
        #expect(review.operationError is GitChangeReadError)
        #expect(review.commitMessage == "draft")
        try await WorkspaceGitChangesTests().check(try #require(review.snapshot), .unstaged, "file", "staged", "second")
        try repo.git("add", ".")
        review.commit()
        try await wait { !review.busy && !review.loading }
        #expect(review.operationError is GitChangeReadError)
        #expect(review.commitMessage == "draft")
        #expect(review.snapshot?.head == "(initial)")
    }

    private func wait(until ready: () -> Bool) async throws {
        for _ in 0..<200 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(ready())
    }
}
