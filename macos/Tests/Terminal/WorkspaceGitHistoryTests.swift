import Foundation
import Testing
@testable import Ghostty

struct WorkspaceGitHistoryTests {
    private typealias Repository = WorkspaceGitChangesTests.Repository

    private func commit(_ repo: Repository, _ name: String) async throws -> String {
        try repo.write(name, name)
        try repo.git("add", ".")
        try repo.git("commit", "-m", name)
        return try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD")
    }

    private func operations(_ repo: Repository) async throws -> WorkspaceGitOperations {
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        return try WorkspaceGitOperations(snapshot: snapshot, identity: WorkspaceCheckoutIdentity(repo.root))
    }

    @Test func multipleParentsAndUnrelatedRootsKeepIndependentLanes() {
        var graph = GitCommitGraph()
        func append(_ id: String, parents: [String]) {
            graph.append(GitHistoryEntry(id: id, date: "", author: "", subject: id, parents: parents))
        }
        append("merge", parents: ["main", "left", "right"])
        append("right", parents: ["base"])
        append("left", parents: ["base"])
        append("unrelated", parents: [])
        append("main", parents: ["base"])
        append("base", parents: [])
        #expect(graph.rows[0].outgoing == [0, 1, 2])
        #expect(graph.rows[1].column == 2 && graph.rows[1].passing == IndexSet([0, 1]))
        #expect(graph.rows[3].column == 3 && graph.rows[3].incoming.isEmpty)
        #expect(graph.rows[4].passing == IndexSet([1, 2]))
        #expect(graph.rows[5].incoming == [0, 1, 2] && graph.rows[5].passing.isEmpty)
    }

    @Test func cleanRepositoryShowsUnmergedBranchesAndFollowsParentsAcrossPages() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let base = try await commit(repo, "初始提交")
        try repo.git("checkout", "-b", "feature")
        let feature = try await commit(repo, "feature")
        try repo.git("tag", "-a", "v1", "-m", "release")
        try repo.git("checkout", "main")
        let main = try await commit(repo, "mainline")
        try repo.git("merge", "--no-ff", "feature", "-m", "merge")
        let merge = try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD")
        try repo.git("checkout", "-b", "topic")
        let topic = try await commit(repo, "topic")
        try repo.git("update-ref", "refs/remotes/origin/topic", topic)
        try repo.git("checkout", "main")
        try repo.git("branch", "-D", "topic")

        let panel = try await operations(repo)
        #expect(panel.snapshot.files.isEmpty)
        let first = try await panel.historyPage(allBranches: true, limit: 2)
        #expect(first.hasMore && first.rows.map(\.id) == [topic, merge])
        #expect(first.rows[0].commit.references.contains("origin/topic"))
        #expect(first.rows[1].commit.parents == [main, feature])
        #expect(first.rows[1].outgoing == [0, 1])
        let full = try await panel.historyPage(allBranches: true, after: first, limit: 3)
        #expect(!full.hasMore && full.rows.count == 5)
        let tip = try #require(full.rows.first { $0.id == feature })
        #expect(tip.column == 1 && tip.commit.references.contains("tag: v1"))
        let root = try #require(full.rows.last)
        #expect(root.id == base && root.commit.subject == "初始提交")
        #expect(root.incoming == [0, 1] && root.outgoing.isEmpty)
        let current = try await panel.historyPage(allBranches: false)
        #expect(current.rows.map(\.id) == full.rows.dropFirst().map(\.id))
        #expect(current.rows.first?.commit.references.contains("HEAD") == true)
        #expect(try await panel.history().map(\.id).contains(topic) == false)
    }

    @Test func emptyOrDetachedHeadAndChangedHistoryBoundaries() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let unborn = try await operations(repo)
        #expect(try await unborn.historyPage(allBranches: true).rows.isEmpty)
        #expect(try await unborn.historyPage(allBranches: false).rows.isEmpty)
        _ = try await commit(repo, "base")
        _ = try await commit(repo, "next")
        let panel = try await operations(repo)
        let page = try await panel.historyPage(allBranches: true, limit: 1)
        _ = try await commit(repo, "newer")
        await #expect(throws: WorkspaceGitError.self) {
            try await panel.historyPage(allBranches: true, after: page)
        }
        try repo.git("checkout", "--detach")
        let detached = try await commit(repo, "detached")
        let other = try await operations(repo)
        #expect(try await other.historyPage(allBranches: true).rows.first?.id == detached)
        try repo.git("checkout", "--orphan", "unborn")
        let orphan = try await operations(repo)
        #expect(try await orphan.historyPage(allBranches: false).rows.isEmpty)
        #expect(try await orphan.historyPage(allBranches: true).rows.count == 3)
    }

    @Test func movingRemoteCannotDropAParentBehindAnUnchangedPageBoundary() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let base = try await commit(repo, "base")
        let main = try await commit(repo, "mainline")
        try repo.git("checkout", "--detach", base)
        let side = try await commit(repo, "side")
        try repo.git("merge", "--no-ff", "main", "-m", "old")
        let old = try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD")
        try repo.git("update-ref", "refs/remotes/origin/topic", old)
        // Both tips descend from main, fixing the boundary regardless of commit timestamps.
        try repo.git("checkout", "--detach", main)
        let replacement = try await commit(repo, "replacement")
        try repo.git("checkout", "main")
        let panel = try await operations(repo)
        let first = try await panel.historyPage(allBranches: true, limit: 2)
        try #require(first.rows.map(\.id) == [old, main] && first.hasMore)
        let second = try await panel.historyPage(allBranches: true, after: first, limit: 1)
        let selection = try #require(second.rows.last?.id)
        let restored = try await panel.restoredHistory(second, allBranches: true, selection: selection)
        #expect(restored.rows.map(\.id) == [old, main, side] && restored.hasMore)
        #expect(restored.rows.last?.id == selection)
        let complete = try await panel.historyPage(allBranches: true, after: first, limit: 2)
        try #require(complete.rows.map(\.id) == [old, main, side, base])
        try repo.git("update-ref", "refs/remotes/origin/topic", replacement)
        let fresh = try await panel.historyPage(allBranches: true, limit: 2)
        try #require(fresh.rows.map(\.id) == [replacement, main])
        do {
            _ = try await panel.historyPage(allBranches: true, after: first, limit: 2)
            Issue.record("A moved remote silently removed the pending parent of the old merge.")
        } catch WorkspaceGitError.repositoryChanged {}
    }

    @Test func changingRemoteSymbolicTargetInvalidatesThePageEvenAtTheSameID() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        _ = try await commit(repo, "base")
        let head = try await commit(repo, "tip")
        try repo.git("update-ref", "refs/remotes/origin/main", head)
        try repo.git("update-ref", "refs/remotes/origin/release", head)
        try repo.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
        let panel = try await operations(repo)
        let first = try await panel.historyPage(allBranches: false, limit: 1)
        try repo.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/release")
        do {
            _ = try await panel.historyPage(allBranches: false, after: first, limit: 1)
            Issue.record("The graph reused an outdated remote HEAD.")
        } catch WorkspaceGitError.repositoryChanged {}
    }

    @MainActor
    private func settle(_ preview: WorkspaceGitPreview) async throws {
        for _ in 0..<200 where preview.loading || preview.history.loading {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!preview.loading && !preview.history.loading && preview.failure == nil && preview.history.error == nil)
    }

    @MainActor
    @Test func returningToHistoryRechecksSymbolicHeadAndDecorationsAtTheSameCommit() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let head = try await commit(repo, "base")
        try repo.git("branch", "release")
        let preview = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        defer { preview.stop() }
        preview.refresh()
        try await settle(preview)
        let before = try #require(preview.operations)
        try #require(preview.history.graph.rows.first?.commit.references.contains("HEAD -> main") == true)
        preview.history.selection = head
        preview.showComparison(.commit(head))
        try await settle(preview)
        try repo.git("checkout", "release")
        do {
            _ = try await before.historyPage(allBranches: false)
            Issue.record("A stale worktree snapshot was accepted on the first page.")
        } catch WorkspaceGitError.repositoryChanged {}
        preview.showWorktree()
        try await settle(preview)
        #expect(preview.snapshot?.branch == "release" && preview.snapshot?.head == head)
        #expect(preview.history.graph.rows.first?.commit.references.contains("HEAD -> release") == true)
        #expect(preview.history.selection == head)
        preview.showComparison(.commit(head))
        try await settle(preview)
        try repo.git("tag", "recent")
        preview.showWorktree()
        try await settle(preview)
        #expect(preview.history.graph.rows.first?.commit.references.contains("tag: recent") == true)
        #expect(preview.history.selection == head)
    }

    @MainActor
    @Test(arguments: [true, false])
    func previewSelectsTheRightSectionAndReturnsToHistory(clean: Bool) async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let head = try await commit(repo, "file")
        if !clean {
            try repo.write("edit", "file")
            try repo.git("add", ".")
        }
        let review = WorkspaceGitPreview(source: UUID(), directory: repo.root)
        defer { review.stop() }
        review.refresh()
        try await settle(review)
        #expect(review.showingHistory == clean)
        review.commitMessage = "draft"
        review.selectSection(.history)
        #expect(review.showingHistory && !review.canCommit && !review.canFind)
        review.showComparison(.commit(head))
        try await settle(review)
        #expect(!review.showingHistory && review.operations == nil)
        #expect(review.snapshot?.revisions?.tip == head)
        review.showWorktree()
        try await settle(review)
        #expect(review.showingHistory)
        review.selectSection(.changes)
        #expect(!review.showingHistory && review.commitMessage == "draft")
        #expect(review.canCommit == !clean)
    }
}
