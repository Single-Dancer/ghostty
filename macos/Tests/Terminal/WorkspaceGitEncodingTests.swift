import Foundation
import Testing
@testable import Ghostty

struct WorkspaceGitEncodingTests {
    private typealias Repository = WorkspaceGitChangesTests.Repository

    private func packNonUTF8Refs(_ prefixes: [String], at commit: String, in repo: Repository) throws {
        // Packed refs preserve arbitrary Git name bytes without filesystem normalization.
        var refs = Data()
        for prefix in prefixes {
            refs.append(contentsOf: "\(commit) \(prefix)/r".utf8)
            refs.append(0xe9)
            refs.append(contentsOf: "lease\n".utf8)
        }
        try refs.write(to: repo.root.appendingPathComponent(".git/packed-refs"))
        try repo.git("fsck", "--no-progress")
    }

    @Test func nonUTF8TagDoesNotHideCommitHistory() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let base = try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD")
        try repo.git("commit", "--allow-empty", "-m", "tip")
        try packNonUTF8Refs(["refs/tags"], at: base, in: repo)
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let operations = try WorkspaceGitOperations(snapshot: snapshot, identity: WorkspaceCheckoutIdentity(repo.root))
        for allBranches in [true, false] {
            let page = try await operations.historyPage(allBranches: allBranches)
            #expect(page.rows.map(\.id) == [snapshot.head, base])
            let tagged = try #require(page.rows.last?.commit)
            #expect(tagged.references.contains("tag: r\u{fffd}lease"))
        }
    }

    @Test func nonUTF8BranchNamesRemainInvalidForOperations() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        try packNonUTF8Refs(["refs/heads", "refs/remotes/origin"], at: snapshot.head, in: repo)
        let operations = try WorkspaceGitOperations(snapshot: snapshot, identity: WorkspaceCheckoutIdentity(repo.root))
        await #expect(throws: WorkspaceGitError.self) { _ = try await operations.branches() }
        await #expect(throws: WorkspaceGitError.self) { _ = try await operations.trackingBranches() }
    }

    @Test func leadingByteOrderMarkIsPartOfTheGitPath() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let base = try await WorkspaceReviewBase.capture(in: repo.root)
        let paths = ["file", "\u{feff}file"]
        for path in paths { try repo.write("data", path) }
        let untracked = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(untracked.files.map(\.path) == paths)
        try repo.git("add", ".")
        let staged = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(staged.files.map(\.path) == paths)
        try repo.git("commit", "-m", "add files")
        let review = try await WorkspaceAgentReview.read(from: base)
        #expect(review.committed?.paths == paths)
        let tip = try #require(review.head)
        let snapshot = try await WorkspaceGitRevisions(root: repo.root).snapshot(.commit(tip))
        #expect(snapshot.files.map(\.path) == paths)
        #expect(Set(snapshot.files.map(\.id)).count == paths.count)
    }

    @MainActor
    @Test func navigationDistinguishesCanonicallyEquivalentNamesWithIdenticalBlobs() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        // A cached patch bypasses filename normalization by both Process and the filesystem.
        let patch = ["e\u{301}.txt", "é.txt"].map {
            "--- /dev/null\n+++ b/\($0)\n@@ -0,0 +1 @@\n+data\n"
        }.joined()
        try repo.write(patch, ".git/changes.patch")
        try repo.git("-c", "core.precomposeUnicode=false", "apply", "--cached", ".git/changes.patch")
        let staged = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(Set(staged.files.map(\.id)).count == staged.files.count)
        try repo.git("commit", "-m", "two names")
        let tip = try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD")
        let review = WorkspaceGitPreview(source: UUID(), directory: repo.root, comparison: .commit(tip))
        defer { review.stop() }
        review.refresh()
        for _ in 0..<200 {
            if !review.loading { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let files = try #require(review.snapshot?.files)
        try #require(files.count == 2 && files[0].id != files[1].id)
        #expect(review.selected?.id == files[0].id)
        review.move(1)
        #expect(review.selected?.id == files[1].id)
        review.move(-1)
        #expect(review.selected?.id == files[0].id)
    }

    @Test func legacyCommitEncodingPreservesTheOriginalParentAtAShallowBoundary() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("unchanged", "base")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        let parent = try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD")
        try repo.write("new", "change")
        try repo.git("add", ".")
        try Data([0x63, 0x61, 0x66, 0xe9, 0x0a]).write(to: repo.root.appendingPathComponent(".git/message"))
        try repo.git("config", "i18n.commitEncoding", "ISO-8859-1")
        try repo.git("commit", "-F", ".git/message")
        let tip = try await WorkspaceGit.read(in: repo.root, "rev-parse", "HEAD")
        // Keep the parent object locally but hide it from ordinary revision walks.
        try repo.write("\(tip)\n", ".git/shallow")
        let working = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let operations = try WorkspaceGitOperations(snapshot: working, identity: WorkspaceCheckoutIdentity(repo.root))
        let entries = try await operations.history()
        #expect(entries.first?.subject == "café")
        let snapshot = try await WorkspaceGitRevisions(root: repo.root).snapshot(.commit(tip))
        #expect(snapshot.revisions == .init(base: parent, tip: tip, kind: .commit(subject: "café", merge: false)))
        #expect(snapshot.files.map(\.path) == ["change"])
    }
}
