import Foundation
import Testing
@testable import Ghostty

struct WorkspaceGitRevisionsTests {
    private typealias Repository = WorkspaceGitChangesTests.Repository

    private func commit(_ repo: Repository, _ subject: String) async throws -> String {
        try repo.git("add", ".")
        try repo.git("commit", "-m", subject)
        return try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD")
    }

    @Test func firstCommitAndArbitraryEndpointsIgnoreWorktreeAndIndex() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let reader = WorkspaceGitRevisions(root: repo.root)
        let firstPath = "a\n中文"
        let movedPath = "moved\tname"
        try repo.write("same", firstPath)
        try repo.write("first", "edit")
        try repo.write("removed", "deleted")
        let first = try await commit(repo, "first")
        try repo.git("mv", firstPath, movedPath)
        try repo.git("rm", "deleted")
        try repo.write("second", "edit")
        try Data([0, 1, 2]).write(to: repo.root.appendingPathComponent("binary"))
        let second = try await commit(repo, "second")
        try repo.write("staged", "edit")
        try repo.git("add", "edit")
        try repo.write("working", "edit")
        let initial = try await reader.snapshot(.commit(String(first.prefix(12))))
        #expect(initial.revisions == GitRevisionReview(base: nil, tip: first, kind: .commit(subject: "first", merge: false)))
        #expect(initial.files.count == 3)
        #expect(initial.files.allSatisfy { $0.status == "A" && !$0.canChangeIndex && !$0.readsWorkingFile })
        try await WorkspaceGitChangesTests().check(initial, .committed, firstPath, "", "same")

        let single = try await reader.snapshot(.commit(second))
        let range = try await reader.snapshot(.range(from: first, to: String(second.prefix(10))))
        #expect(single.files == range.files)
        #expect(range.files.count == 4)
        #expect(range.files.first { $0.status == "R" }?.oldPath == firstPath)
        try await WorkspaceGitChangesTests().check(range, .committed, movedPath, "same", "same")
        try await WorkspaceGitChangesTests().check(range, .committed, "deleted", "removed", "")
        try await WorkspaceGitChangesTests().check(range, .committed, "edit", "first", "second")
        let binary = try #require(range.files.first { $0.path == "binary" })
        let value = try await WorkspaceGitChanges.content(of: binary, in: range, expanded: false)
        guard case .binary(0, 3) = value else { Issue.record("Expected a binary addition"); return }
        let reverse = try await reader.snapshot(.range(from: second, to: first))
        try await WorkspaceGitChangesTests().check(reverse, .committed, "edit", "second", "first")
        let same = try await reader.snapshot(.range(from: first, to: first))
        #expect(same.files.isEmpty)
        let current = try await WorkspaceGitChanges.snapshot(in: repo.root)
        try await WorkspaceGitChangesTests().check(current, .unstaged, "edit", "staged", "working")
    }

    @Test func divergedBranchesCompareFromCommonAncestorAndCountBothDirections() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("base", "base")
        let ancestor = try await commit(repo, "base")
        try repo.git("checkout", "-b", "target")
        try repo.write("other", "only-on-target")
        let target = try await commit(repo, "independent change")
        try repo.git("update-ref", "refs/remotes/origin/target", target)
        try repo.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/target")
        try repo.git("checkout", "main")
        try repo.write("first", "work")
        _ = try await commit(repo, "first")
        try repo.write("last", "work")
        let tip = try await commit(repo, "second")
        let reader = WorkspaceGitRevisions(root: repo.root)
        let local = try await reader.snapshot(.branch("target"))
        #expect(local.revisions == GitRevisionReview(
            base: ancestor, tip: tip, kind: .branch(name: "target", target: target, ahead: 2, behind: 1)
        ))
        #expect(local.files.map(\.path) == ["work"])
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let operations = try WorkspaceGitOperations(snapshot: snapshot, identity: WorkspaceCheckoutIdentity(repo.root))
        let remotes = try await operations.trackingBranches()
        #expect(remotes == ["origin/target"])
        let remote = try await reader.snapshot(.upstream("origin/target"))
        #expect(remote.files == local.files)

        try repo.git("merge", "--no-ff", "target", "-m", "merge")
        let merged = try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD")
        let merge = try await reader.snapshot(.commit(merged))
        #expect(merge.revisions == GitRevisionReview(base: tip, tip: merged, kind: .commit(subject: "merge", merge: true)))
        #expect(merge.files.map(\.path) == ["only-on-target"])
        try repo.git("checkout", "--orphan", "unrelated")
        _ = try await commit(repo, "orphan")
        await #expect(throws: WorkspaceGitError.self) { try await reader.snapshot(.branch("main")) }
    }

    @Test func revisionInputRejectsExpressionsOptionsAndNonCommits() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("payload", "file")
        let id = try await commit(repo, "base")
        let blob = try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD:file")
        let reader = WorkspaceGitRevisions(root: repo.root)
        for invalid in ["", "abc", "HEAD", "--all", "HEAD:file", "\(id)^", String(repeating: "0", count: 65), blob] {
            await #expect(throws: WorkspaceGitError.self) { try await reader.snapshot(.range(from: invalid, to: id)) }
        }
        let snapshot = try await reader.snapshot(.commit(id))
        let operations = try WorkspaceGitOperations(snapshot: snapshot, identity: WorkspaceCheckoutIdentity(repo.root))
        await #expect(throws: GitChangeReadError.indexChanged) { try await operations.validate() }
    }

    @Test func reviewsKeepByteDistinctFilenamesSeparate() {
        let first = GitChangeFile(group: .committed, path: "é.txt", oldPath: nil, status: "A")
        let second = GitChangeFile(group: .committed, path: "e\u{301}.txt", oldPath: nil, status: "A")
        #expect(first.path == second.path && first.id != second.id)
        let snapshot = GitChangeSnapshot(root: FileManager.default.temporaryDirectory, branch: "main", head: "",
                                         upstream: nil, files: [first])
        #expect(snapshot.containsCommittedFile(first))
        #expect(!snapshot.containsCommittedFile(second))
    }

    @MainActor
    @Test func openingReviewRejectsPreviousCheckoutIdentityAtTheSamePath() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let previous = try WorkspaceCheckoutIdentity(repo.root)
        try FileManager.default.moveItem(at: repo.root, to: repo.folder.appendingPathComponent("previous"))
        try FileManager.default.createDirectory(at: repo.root, withIntermediateDirectories: false)
        try repo.git("init", "-b", "main")
        try repo.write("new", "file")
        let id = try await commit(repo, "replacement")
        let review = WorkspaceGitPreview(source: UUID(), directory: repo.root, root: repo.root,
                                         comparison: .commit(id), identity: previous)
        defer { review.stop() }
        review.refresh()
        for _ in 0..<200 {
            if !review.loading { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(review.failure != nil && review.snapshot == nil && review.selected == nil)
    }

    @MainActor
    @Test func progressBelongsToImmutableEndpointsAndTheDraftSurvivesReturning() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("first\n", "file")
        let initial = try await commit(repo, "base")
        try repo.git("branch", "target")
        try repo.write("next\n", "file")
        let next = try await commit(repo, "next")
        try repo.write("different\n", "file")
        try repo.git("add", ".")
        let review = WorkspaceGitPreview(source: UUID(), directory: repo.root, comparison: .branch("target"))
        defer { review.stop() }
        func wait() async throws {
            for _ in 0..<250 {
                if review.canFind || review.failure != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(review.canFind)
        }
        review.refresh()
        try await wait()
        review.commitMessage = "draft"
        #expect(review.operations == nil && !review.showsCommitPanel && !review.canCommit && review.hunkAction == nil)
        let file = try #require(review.selected)
        review.toggleReviewed(file)
        #expect(review.reviewedFiles == [file.id])
        review.filter = "no-match"
        #expect(review.groups.isEmpty && review.reviewedFiles.count == 1)
        review.filter = ""
        review.refresh()
        try await wait()
        #expect(review.reviewedFiles == [file.id])
        review.showComparison(.range(from: next, to: initial))
        try await wait()
        #expect(review.reviewedFiles.isEmpty)
        review.showComparison(.branch("target"))
        try await wait()
        #expect(review.reviewedFiles.count == 1)
        try repo.git("commit", "-m", "move tip")
        review.refresh()
        try await wait()
        #expect(review.reviewedFiles.isEmpty)
        review.showComparison(.commit(initial))
        try repo.write("staged\n", "file")
        try repo.git("add", ".")
        review.showWorktree()
        try await wait()
        #expect(review.comparison == nil && review.commitMessage == "draft" && review.canCommit)
        #expect(review.selected?.group == .staged && review.reviewedFiles.isEmpty)
    }
}
