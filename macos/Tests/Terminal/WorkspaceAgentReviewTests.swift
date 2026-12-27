import Foundation
import Testing
@testable import Ghostty

struct WorkspaceAgentReviewTests {
    typealias Repository = WorkspaceGitChangesTests.Repository

    @Test func separatedHistoryWorkingTreeAndUntrackedFiles() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let path = "first\tline\n中文"
        try repo.write("old\n", path)
        try repo.git("add", ".")
        try repo.git("commit", "-m", "start")
        let base = try await WorkspaceReviewBase.capture(in: repo.root)
        try repo.write("updated\nsecond\n", path)
        try repo.git("commit", "-am", "committed")
        try repo.write("staged\n", path)
        try repo.git("add", ".")
        try repo.write("updated\nsecond\nlocal\n", path)
        try repo.write("untracked\n", "notes")
        let review = try await WorkspaceAgentReview.read(from: base)
        #expect(review.committed == .init(added: 2, removed: 1, paths: [path]))
        #expect(review.working == .init(added: 1, paths: [path]))
        #expect(review.untracked == ["notes"])
        #expect(review.commits.map(\.subject) == ["committed"])
        let start = try #require(base.commit)
        let tip = try #require(review.head)
        #expect(review.comparison == .range(from: start, to: tip))
        let tree = try await WorkspaceGitRevisions(root: repo.root).snapshot(.range(from: start, to: tip))
        #expect(tree.files.map(\.path) == [path])
    }

    @Test func noHistoryAtLaunchAndFirstCommit() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let base = try await WorkspaceReviewBase.capture(in: repo.root)
        #expect(base.commit == nil)
        try repo.write("new\n", "file")
        try repo.git("add", ".")
        let initial = try await WorkspaceAgentReview.read(from: base)
        #expect(initial.working.added == 1)
        try repo.git("commit", "-m", "one")
        let after = try await WorkspaceAgentReview.read(from: base)
        #expect(after.commits.map(\.subject) == ["one"])
        #expect(after.working.paths.isEmpty)
    }

    @Test func differentBranchAndReplacedCheckoutCannotMasqueradeAsAgentChanges() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        try repo.git("checkout", "-b", "task")
        try repo.git("commit", "--allow-empty", "-m", "task")
        let base = try await WorkspaceReviewBase.capture(in: repo.root)
        try repo.git("checkout", "main")
        let review = try await WorkspaceAgentReview.read(from: base)
        #expect(review.diverged)
        #expect(review.comparison == nil)
        #expect(review.commits.isEmpty)
        try FileManager.default.moveItem(at: repo.root, to: repo.folder.appendingPathComponent("other"))
        try FileManager.default.createDirectory(at: repo.root, withIntermediateDirectories: true)
        try repo.git("init", "-b", "main")
        await #expect(throws: WorkspaceGitError.self) { try await WorkspaceAgentReview.read(from: base) }
    }

    @Test func aRenameCountsOneDestinationAndNoInsertedLines() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("unchanged\n", "source")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "initial")
        let base = try await WorkspaceReviewBase.capture(in: repo.root)
        try repo.git("mv", "source", "new\tname")
        let local = try await WorkspaceAgentReview.read(from: base)
        #expect(local.working == .init(paths: ["new\tname"]))
        try repo.git("commit", "-m", "move")
        let after = try await WorkspaceAgentReview.read(from: base)
        #expect(after.committed == local.working)
        #expect(after.working == .init())
    }

    @Test func binaryAndInvalidCounts() throws {
        let data = Data("-\t-\timage\0".utf8)
        #expect(try WorkspaceChangeCount.parse(data) == .init(binary: 1, paths: ["image"]))
        #expect(throws: WorkspaceGitError.self) { try WorkspaceChangeCount.parse(Data("1\t-1\tpath\0".utf8)) }
    }
}
