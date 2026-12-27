import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceTaskHistoryTests {
    @Test func survivesRestartAndKeepsArchivesOutsideRecentLimit() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceTaskHistory(defaults: defaults, recentLimit: 2)
        let task = WorkspaceTaskRecord(
            id: UUID(), projectID: UUID(), project: "Orchid", title: "会话检索", tool: .codex, phase: .idle
        )
        store.save(task)
        store.archive(task.id, archived: true)
        for index in 1...3 {
            store.save(.init(id: UUID(), projectID: task.projectID, project: "Orchid",
                             title: "other-\(index)", tool: .claude, phase: .exited))
        }
        let reopened = WorkspaceTaskHistory(defaults: defaults, recentLimit: 2)
        #expect(reopened.records.count == 3)
        #expect(reopened.records.first?.title == "other-3")
        let archive = try #require(reopened.records.first { $0.archived })
        #expect(archive.id == task.id)
        #expect(archive.matches("会话 orchid"))
        #expect(!archive.matches("会话 missing"))
        reopened.archive(task.id, archived: false)
        #expect(reopened.records.first?.id == task.id)
        #expect(reopened.records.count == 2)
    }

    @Test func corruptDataIsPreserved() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let invalid = Data([42])
        defaults.set(invalid, forKey: WorkspaceTaskHistory.key)
        let store = WorkspaceTaskHistory(defaults: defaults)
        #expect(store.failure != nil)
        store.save(.init(id: UUID(), projectID: UUID(), project: "Orchid",
                         title: "Review", tool: .codex, phase: .failed))
        #expect(defaults.data(forKey: WorkspaceTaskHistory.key) == invalid)
        #expect(store.records.isEmpty)
    }

    @Test func staleTestResultCannotReplaceNewerRun() {
        var task = WorkspaceTaskRecord(id: UUID(), projectID: UUID(), project: "Orchid",
                                       title: "Tests", tool: .claude, phase: .idle)
        let now = Date()
        task.recordTest(.init(name: "B", date: now, status: "OK", commit: "123"))
        task.recordTest(.init(name: "A", date: now.addingTimeInterval(-1), status: "FAIL", commit: nil))
        #expect(task.test?.name == "B")
        #expect(task.matches("Tests 123"))
    }

    @Test func newSubmissionAfterInterruptionDoesNotOverwriteThePreviousTask() {
        var cursor = WorkspaceTaskIdentity()
        let launch = cursor.id
        var status = WorkspaceAgentStatus()
        func apply(_ kind: WorkspaceAgentEvent.Kind) {
            let event = WorkspaceAgentEvent(kind)
            let previous = status
            status.apply(event)
            _ = cursor.observe(event, from: previous, to: status)
        }
        apply(.started)
        apply(.submitted)
        apply(.interrupted)
        #expect(cursor.id == launch)
        apply(.submitted)
        #expect(cursor.id != launch)
        let second = cursor.id
        apply(.startedTool)
        apply(.stopped)
        #expect(cursor.id == second)
        apply(.submitted)
        #expect(cursor.id != second)
    }

    @Test func committedChangesAndWorkingTreeHaveSeparateCounts() async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.write("first\n", "notes")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "first")
        let base = try await WorkspaceReviewBase.capture(in: repo.root)
        try repo.write("second\n", "notes")
        try repo.git("commit", "-am", "second")
        try repo.write("third\n", "notes")
        let changes = try await WorkspaceTaskRecord.Changes(WorkspaceAgentReview.read(from: base))
        #expect(changes.count == 1)
        #expect(changes.committed?.added == 1)
        #expect(changes.working.added == 1)
        #expect(changes.paths == ["notes"])
    }

    @Test(arguments: [false, true])
    func rapidSubmissionNeverFilesTheNextReviewUnderThePreviousTask(alreadyRead: Bool) async throws {
        let repo = try WorkspaceGitChangesTests.Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let base = try await WorkspaceReviewBase.capture(in: repo.root)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceTaskHistory(defaults: defaults)
        let first = WorkspaceTaskRecord(id: UUID(), projectID: UUID(), project: "App", title: "First", tool: .codex, phase: .idle)
        store.save(first)
        try repo.write("one", "first")
        if alreadyRead {
            await store.captureChanges(for: first.id) { try await WorkspaceAgentReview.read(from: base) }
        }
        let (started, start) = AsyncStream<Void>.makeStream()
        let (reviews, finish) = AsyncStream<WorkspaceAgentReview>.makeStream()
        let pending = Task {
            await store.captureChanges(for: first.id) {
                start.finish()
                // Emulate a slow read returning after the CLI received a new prompt.
                for await review in reviews { return review }
                throw CancellationError()
            }
        }
        for await _ in started {}
        let next = WorkspaceTaskRecord(id: UUID(), projectID: first.projectID, project: "App", title: "Next", tool: .codex, phase: .running)
        store.save(next)
        try repo.write("two", "second")
        let later = try await WorkspaceAgentReview.read(from: base)
        finish.yield(later)
        finish.finish()
        pending.cancel()
        await pending.value
        let reopened = WorkspaceTaskHistory(defaults: defaults)
        #expect(reopened.records.first == next)
        let previous = try #require(reopened.records.first { $0.id == first.id })
        #expect(previous.changes?.paths == (alreadyRead ? ["first"] : nil))
        #expect((previous.changesUnavailable == true) == !alreadyRead)
    }
}
