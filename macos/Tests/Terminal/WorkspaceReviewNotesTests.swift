import AppKit
import Testing
@testable import Ghostty

struct WorkspaceReviewSelectionTests {
    private func layout(_ old: String, _ new: String, split: Bool) throws -> WorkspaceDiffLayout {
        let diff = try WorkspaceDiff.make(old: old, new: new, ignoringWhitespace: false, granularity: .word)
        return .init(diff: diff, split: split)
    }

    @Test func unifiedBackwardSelectionKeepsBothSidesAndExcludesTheNextLine() throws {
        let plan = try layout("a\nb\nc\nd\n", "a\nx\ny\nd\n", split: false)
        let selection = WorkspaceDiffSelection(column: .unified, anchor: .init(row: 6, offset: 0),
                                              cursor: .init(row: 2, offset: 0))
        let excerpt = try selection.reviewExcerpt(in: plan)
        #expect(excerpt.location == "−2–3  +2–3")
        #expect(excerpt.lines.map(\.text) == ["b", "c", "x", "y"])
        #expect(!selection.selectedRows.contains(6))
    }

    @Test func gutterAndCaretKeepTheClickedSideIncludingBlankLines() throws {
        let plan = try layout("before\n", "after\n\n", split: true)
        let gutter = WorkspaceDiffSelection(column: .old, anchor: .init(row: 0, offset: 0), cursor: .init(row: 1, offset: 0))
        #expect(try gutter.reviewExcerpt(in: plan).context == "−1  before")
        let point = WorkspaceDiffSelection.Position(row: 1, offset: 0)
        let caret = WorkspaceDiffSelection(column: .new, anchor: point, cursor: point)
        #expect(try caret.reviewExcerpt(in: plan).lines.first?.text == "")
        let gap = WorkspaceDiffSelection(column: .old, anchor: point, cursor: point)
        #expect(throws: WorkspaceGitError.self) { try gap.reviewExcerpt(in: plan) }
    }

    @Test func collapsedContextCannotLeakIntoComments() throws {
        let common = String(repeating: "context\n", count: 50)
        let plan = try layout("before\n" + common + "end\n", "after\n" + common + "last\n", split: true)
        let selection = WorkspaceDiffSelection(column: .new, anchor: .init(row: 0, offset: 0),
                                              cursor: .init(row: plan.rows.count, offset: 0))
        #expect(throws: WorkspaceGitError.self) { try selection.reviewExcerpt(in: plan) }
    }

    @Test func gutterDragIncludesTheLastLineInBothDirections() throws {
        let plan = try layout("a\nb\nc\n", "a\nx\ny\n", split: true)
        for (start, end) in [(1, 2), (2, 1)] {
            let selection = WorkspaceDiffSelection.wholeLines(.new, from: start, to: end)
            #expect(try selection.reviewExcerpt(in: plan).location == "+2–3")
            #expect(selection.text(in: plan) == "x\ny\n")
        }
        let markers = WorkspaceDiffCommentMarkers(old: [2])
        #expect(markers.contains(plan.diff.rows[1], in: .old))
        #expect(!markers.contains(plan.diff.rows[1], in: .new))
    }
}

@MainActor
struct WorkspaceReviewNotesTests {
    private typealias Notes = WorkspaceReviewNotes
    private typealias Repository = WorkspaceGitChangesTests.Repository

    private func version(_ snapshot: GitChangeSnapshot) async throws -> Notes.Version {
        let checkout = try await WorkspaceAcceptanceVersion(snapshot: snapshot, identity: WorkspaceCheckoutIdentity(snapshot.root))
        return Notes.Version(conversation: UUID(), taskID: UUID(), checkout: checkout, revisions: nil)
    }

    private func comment(_ file: GitChangeFile, version: Notes.Version) -> Notes.Comment {
        let excerpt = WorkspaceDiffExcerpt(lines: [.init(old: false, number: 4, text: "a\tb\u{1b}[201~\u{85}")])
        return Notes.Comment(version: version, file: file, excerpt: excerpt, body: "Fix\nthis\r\n\u{2028}\u{202e}✅")
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func statusChangeKeepsDraftWithoutGrantingPastePermission() async throws {
        final class AgentSurface: Ghostty.SurfaceView {
            var agent: WorkspaceAgentSession?
            override var workspaceAgent: WorkspaceAgentSession? { agent }
        }
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("first", "item")
        let app = try #require((NSApp.delegate as? AppDelegate)?.ghostty.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let surface = AgentSurface(app, baseConfig: config)
        config.workingDirectory = repo.root.path
        let agent = try WorkspaceAgentSession(.codex, surface: surface, config: &config)
        surface.agent = agent
        let origin = WorkspaceReviewTarget.Origin(surface: surface, agent: agent, base: nil)
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let identity = try WorkspaceCheckoutIdentity(repo.root)
        let before = try #require(try await WorkspaceReviewTarget.capture(origin, snapshot: snapshot, identity: identity))
        let draft = comment(try #require(snapshot.files.first), version: before.version)
        try before.notes.save(draft)
        let revision = agent.reviewRevision
        agent.exit(failed: false)
        try #require(revision != agent.reviewRevision)
        let after = try #require(try await WorkspaceReviewTarget.capture(origin, snapshot: snapshot, identity: identity))
        #expect(before.current)
        #expect(!agent.canReceiveReviewDraft)
        let pending = after.notes.pending(in: after.version)
        #expect(pending.map(\.id) == [draft.id])
        let proposal = try Notes.Proposal(version: after.version, comments: pending)
        try after.notes.validate(proposal)
    }

    @Test func baselineBudgetCountsEachPastedFileOnceAcrossBatches() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("first", "item")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let current = try await version(snapshot)
        let file = try #require(snapshot.files.first)
        let notes = Notes()
        func send(_ count: Int, bytes: Int, at time: TimeInterval) throws {
            for _ in 0..<count { try notes.save(comment(file, version: current)) }
            let proposal = try Notes.Proposal(version: current, comments: notes.pending(in: current))
            let text = String(repeating: "x", count: bytes)
            let baseline = WorkspaceReviewBaseline(time: Date(timeIntervalSince1970: time), text: text)
            notes.record(proposal, baselines: [Data(file.path.utf8): baseline])
        }
        let half = 8 * 1_024 * 1_024
        try send(2, bytes: half, at: 1)
        let first = try #require(notes.comments.first)
        notes.toggleResolved(first.id)
        try send(1, bytes: half, at: 2)
        #expect(notes.comments.compactMap { $0.baseline?.text }.count == 3)
        try send(1, bytes: 1, at: 3)
        #expect(notes.comments.map { $0.baseline?.text?.utf8.count } == [nil, nil, half, 1])
        let expired = try #require(notes.comments.first?.baseline)
        #expect(expired.expired)
        await #expect(throws: WorkspaceGitError.self) {
            try await expired.compare(file.path, in: repo.root, identity: current.checkout.identity)
        }
        notes.toggleResolved(first.id)
        notes.removeDraft(first.id)
        #expect(notes.comments.count == 4)
        #expect(notes.pending(in: current).isEmpty)
        #expect(throws: GitChangeReadError.self) { try notes.save(first) }
    }

    @Test func previewContainsOnlyCurrentUnresolvedCommentsAndNoTerminalControls() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("first", "a\nb")
        try repo.write("second", "second")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let current = try await version(snapshot)
        let notes = Notes()
        for file in snapshot.files { try notes.save(comment(file, version: current)) }
        let proposal = try Notes.Proposal(version: current, comments: notes.pending(in: current))
        #expect(proposal.comments.count == 2)
        #expect(proposal.prompt.contains("a\\nb"))
        #expect(proposal.prompt.contains("second"))
        #expect(proposal.prompt.contains("+4"))
        #expect(proposal.prompt.contains("✅"))
        #expect(proposal.prompt.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil)
        try notes.validate(proposal)
        let first = try #require(proposal.comments.first)
        notes.toggleResolved(first.id)
        #expect(notes.pending(in: current).count == 1)
        #expect(throws: GitChangeReadError.self) { try notes.validate(proposal) }
        notes.toggleResolved(first.id)
        var edited = first
        edited.body = "new"
        try notes.save(edited)
        #expect(throws: GitChangeReadError.self) { try notes.validate(proposal) }
        notes.removeDraft(first.id)
        #expect(notes.comments.count == 1)
    }

    @Test func previousTurnAndChangedWorktreeNotesCannotBePastedTogether() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("old", "item")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let first = try await version(snapshot)
        let file = try #require(snapshot.files.first)
        let notes = Notes()
        try notes.save(comment(file, version: first))
        let otherTask = Notes.Version(conversation: first.conversation, taskID: UUID(),
                                      checkout: first.checkout, revisions: nil)
        #expect(notes.visible(in: otherTask).isEmpty)
        #expect(notes.pending(in: otherTask).isEmpty)
        let anotherCommit = Notes.Version(conversation: first.conversation, taskID: first.taskID,
                                          checkout: first.checkout, revisions: .init(base: "a", tip: "b", kind: .range))
        #expect(notes.pending(in: anotherCommit).isEmpty)
        try repo.write("new", "item")
        let changed = try await version(WorkspaceGitChanges.snapshot(in: repo.root))
        let fresh = Notes.Version(conversation: first.conversation, taskID: first.taskID,
                                  checkout: changed.checkout, revisions: nil)
        #expect(notes.pending(in: fresh).isEmpty)
        #expect(notes.visible(in: fresh).count == 1)
        #expect(throws: GitChangeReadError.self) { try Notes.Proposal(version: fresh, comments: notes.comments) }
    }

    @Test func compareUsesOnlyPostRequestTextChangesAndKeepsResolutionPerComment() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("base\n", "item")
        try repo.git("add", "item")
        try repo.git("commit", "-m", "base")
        try repo.write("prior edits\nneeds work\n", "item")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let current = try await version(snapshot)
        let file = try #require(snapshot.files.first)
        let notes = Notes()
        try notes.save(comment(file, version: current))
        try notes.save(comment(file, version: current))
        let proposal = try Notes.Proposal(version: current, comments: notes.pending(in: current))
        let baselines = try await WorkspaceReviewBaseline.capture(proposal.comments, in: snapshot)
        #expect(baselines.count == 1)
        notes.record(proposal, baselines: baselines)
        #expect(notes.pending(in: current).isEmpty)
        let next = Notes.Version(conversation: current.conversation, taskID: UUID(),
                                 checkout: current.checkout, revisions: nil)
        let comments = notes.visible(in: next)
        try #require(comments.count == 2)
        notes.toggleResolved(comments[0].id)
        #expect(notes.visible(in: next).map(\.resolved) == [true, false])
        let anotherSession = Notes.Version(conversation: UUID(), taskID: next.taskID,
                                           checkout: next.checkout, revisions: nil)
        #expect(notes.visible(in: anotherSession).isEmpty)
        let baseline = try #require(comments[0].baseline)
        try repo.write("prior edits\nfixed\n", "item")
        let diff = try await baseline.compare("item", in: repo.root, identity: current.checkout.identity)
        #expect(diff.additions == 1 && diff.deletions == 1)
        #expect(diff.rows.first?.hunk == nil)
        #expect(diff.rows.last?.new?.text == "fixed")
    }
}
