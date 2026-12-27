import Foundation
import Testing
@testable import Ghostty

struct WorkspaceGitIndexSafetyTests {
    private typealias Repository = WorkspaceGitChangesTests.Repository

    private func operations(_ repo: Repository) async throws -> WorkspaceGitOperations {
        try await WorkspaceGitOperations(snapshot: WorkspaceGitChanges.snapshot(in: repo.root),
                                         identity: WorkspaceCheckoutIdentity(repo.root))
    }

    @Test(arguments: [false, true])
    func addingFileCannotRemoveIndexedChildren(hideDeletions: Bool) async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let directory = repo.root.appendingPathComponent("pack")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try repo.write("one\n", "pack/a")
        try repo.write("two\n", "pack/b")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        try repo.write("staged edit\n", "pack/a")
        try repo.git("add", "pack/a")
        if hideDeletions {
            try repo.git("update-index", "--assume-unchanged", "pack/a", "pack/b")
        }
        try FileManager.default.moveItem(at: directory, to: repo.folder.appendingPathComponent("saved"))
        try repo.write("replacement\n", "pack")
        try repo.write("other\n", "pack-other")

        let panel = try await operations(repo)
        let file = try #require(panel.snapshot.files.first { $0.group == .untracked && $0.path == "pack" })
        let other = try #require(panel.snapshot.files.first { $0.path == "pack-other" })
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.index([file])) }
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.index([other, file])) }
        let unchanged = try await operations(repo)
        #expect(unchanged.snapshot.staged == panel.snapshot.staged)
        try await WorkspaceGitChangesTests().check(unchanged.snapshot, .staged, "pack/a", "one\n", "staged edit\n")
        try await panel.perform(.index([other]))
        #expect(try await operations(repo).snapshot.staged.contains { $0.path == other.path })
    }

    @Test(arguments: ["child", "\u{0301}accent"])
    func addingChildCannotStageParentDeletionAndResettingParentCannotRemoveChild(name: String) async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("base\n", "pack")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        let path = repo.root.appendingPathComponent("pack")
        try FileManager.default.moveItem(at: path, to: repo.folder.appendingPathComponent("saved"))
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        try repo.write("new\n", "pack/\(name)")
        let panel = try await operations(repo)
        let child = try #require(panel.snapshot.files.first { $0.group == .untracked })
        let deletion = try #require(panel.snapshot.files.first { $0.group == .unstaged })
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.index([child])) }
        #expect(try await operations(repo).snapshot.staged.isEmpty)

        // An explicit deletion frees the path before the replacement is staged.
        try await panel.perform(.index([deletion]))
        try await operations(repo).perform(.index([child]))
        let staged = try await operations(repo)
        let parent = try #require(staged.snapshot.staged.first { $0.path == "pack" })
        let nested = try #require(staged.snapshot.staged.first { $0.path == child.path })
        for selected in [[parent], [nested], [parent, parent]] {
            await #expect(throws: WorkspaceGitError.self) { try await staged.perform(.index(selected)) }
            #expect(try await operations(repo).snapshot.staged == staged.snapshot.staged)
        }
        try await staged.perform(.index(staged.snapshot.staged))
        #expect(try await operations(repo).snapshot.staged.isEmpty)
    }

    @Test func stagingRechecksFiltersWithoutRunningThemAndAllowsReversingCanonicalChanges() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("BASE\n", "file")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        try repo.write("working\n", "file")
        let panel = try await operations(repo)
        let file = try #require(panel.snapshot.files.first { $0.group == .unstaged })
        let diff = try WorkspaceDiff.make(old: "BASE\n", new: "working\n", ignoringWhitespace: false, granularity: .word)
        #expect(try await file.canApplyHunks(in: panel.snapshot))
        try repo.write("* filter=unspecified text\n", ".git/info/attributes")
        #expect(try await !file.canApplyHunks(in: panel.snapshot))
        try repo.write("* filter=canonical\nfile !filter text\n", ".git/info/attributes")
        #expect(try await file.canApplyHunks(in: panel.snapshot))

        let marker = repo.root.appendingPathComponent(".git/ran")
        try repo.git("config", "filter.canonical.clean", "touch .git/ran; tr a-z A-Z")
        try repo.git("config", "filter.canonical.required", "true")
        try repo.write("file filter=canonical\n", ".git/info/attributes")
        #expect(try await !file.canApplyHunks(in: panel.snapshot))
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.hunk(file, diff, 0)) }
        #expect(try await operations(repo).snapshot.staged.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        try await panel.perform(.index([file]))
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let staged = try await operations(repo)
        try await WorkspaceGitChangesTests().check(staged.snapshot, .staged, "file", "BASE\n", "WORKING\n")
        let changed = try #require(staged.snapshot.staged.first)
        #expect(try await changed.canApplyHunks(in: staged.snapshot))
        let reverse = try WorkspaceDiff.make(old: "BASE\n", new: "WORKING\n", ignoringWhitespace: false, granularity: .word)
        try await staged.perform(.hunk(changed, reverse, 0))
        #expect(try await operations(repo).snapshot.staged.isEmpty)
    }
}
