import Foundation
import Testing
@testable import Ghostty

struct WorkspaceGitOperationsTests {
    typealias Repository = WorkspaceGitChangesTests.Repository

    private func operations(_ repo: Repository) async throws -> WorkspaceGitOperations {
        try await WorkspaceGitOperations(snapshot: WorkspaceGitChanges.snapshot(in: repo.root),
                                         identity: WorkspaceCheckoutIdentity(repo.root))
    }

    private func seed(_ repo: Repository) throws {
        try repo.write("original\n", "file")
        try repo.git("add", "file")
        try repo.git("commit", "-m", "Initial commit")
    }

    @Test func literalUnbornPathsAndFilteredStaging() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let name = ":(glob)*\n中文"
        try repo.write("private", ".env")
        try repo.write("new", name)
        let panel = try await operations(repo)
        try await panel.perform(.index(panel.snapshot.files.filter { $0.path == name }))
        let staged = try await operations(repo)
        #expect(staged.snapshot.staged.map(\.path) == [name])
        try await staged.perform(.index(staged.snapshot.staged))
        let refreshed = try await operations(repo)
        #expect(refreshed.snapshot.files.count == 2)
        #expect(refreshed.snapshot.staged.isEmpty)
    }

    @Test func trackedDeletionDoesNotStageNewDirectoryContents() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try seed(repo)
        let path = repo.root.appendingPathComponent("file")
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        try repo.write("private", "file/secret")
        let panel = try await operations(repo)
        try await panel.perform(.index(panel.snapshot.files.filter { $0.group == .unstaged }))
        let staged = try await operations(repo)
        #expect(staged.snapshot.staged.map(\.path) == ["file"])
        #expect(staged.snapshot.files.contains { $0.path == "file/secret" && $0.group == .untracked })
    }

    @Test func unstagingDirectoryReplacementCannotAffectHiddenChildren() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try seed(repo)
        try repo.git("rm", "file")
        try FileManager.default.createDirectory(at: repo.root.appendingPathComponent("file"), withIntermediateDirectories: false)
        try repo.write("new", "file/child")
        try repo.git("add", "file/child")
        let panel = try await operations(repo)
        let deletion = try #require(panel.snapshot.staged.first { $0.path == "file" })
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.index([deletion])) }
        let unchanged = try await operations(repo)
        #expect(unchanged.snapshot.staged.count == 2)
        try await panel.perform(.index(panel.snapshot.staged))
        let cleared = try await operations(repo)
        #expect(cleared.snapshot.staged.isEmpty)
    }

    @Test func promptContainsOnlyStagedText() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("include this", "file")
        try repo.git("add", "file")
        try repo.write("private draft", "file")
        try repo.write("other content", "secret")
        let panel = try await operations(repo)
        let prompt = try await panel.stagedPrompt()
        let text = try #require(String(data: prompt, encoding: .utf8))
        #expect(text.contains("include this"))
        #expect(!text.contains("private draft") && !text.contains("other content"))
    }

    @Test func unstageRenameKeepsBothWorkingFiles() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try seed(repo)
        try repo.git("mv", "file", "renamed")
        try repo.write("new contents", "file")
        let panel = try await operations(repo)
        try await panel.perform(.index(panel.snapshot.staged))
        let result = try await operations(repo)
        #expect(result.snapshot.staged.isEmpty)
        #expect(Set(result.snapshot.files.map(\.path)) == ["file", "renamed"])
    }

    @Test func changedIndexOrBranchCannotBeCommitted() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try seed(repo)
        try repo.write("staged", "file")
        try repo.git("add", ".")
        let panel = try await operations(repo)
        try repo.git("checkout", "-b", "other")
        await #expect(throws: GitChangeReadError.indexChanged) { try await panel.perform(.commit("stale")) }
        try repo.git("checkout", "main")
        try repo.write("different", "file")
        try repo.git("add", ".")
        await #expect(throws: GitChangeReadError.indexChanged) { try await panel.perform(.commit("stale")) }
        await #expect(throws: GitChangeReadError.indexChanged) { try await panel.perform(.index(panel.snapshot.staged)) }
    }

    @Test func commitsOnlyTheIndexAndRunsTheConfiguredHook() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.git("config", "user.name", "Tester")
        try repo.git("config", "user.email", "test@example.invalid")
        try repo.git("config", "commit.gpgSign", "false")
        try repo.git("config", "core.hooksPath", ".git/hooks")
        try repo.write("#!/bin/sh\nexit 1\n", ".git/hooks/pre-commit")
        let hook = repo.root.appendingPathComponent(".git/hooks/pre-commit")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try repo.write("index", "file")
        try repo.git("add", ".")
        try repo.write("worktree", "file")
        let panel = try await operations(repo)
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.commit("blocked")) }
        try repo.git("config", "core.hooksPath", "/dev/null")
        try await panel.perform(.commit("Add file\n\nBody"))
        let committed = try await operations(repo)
        #expect(committed.snapshot.staged.isEmpty)
        try await WorkspaceGitChangesTests().check(committed.snapshot, .unstaged, "file", "index", "worktree")
        let history = try await committed.history()
        #expect(history.map(\.subject) == ["Add file"])
        #expect(history.first?.author == "Tester")
    }

    @Test func hunkRoundTripPreservesOtherChangesAndMissingNewline() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let file = "中文 \"note\"\n"
        let before = "old\r\ncontext\r\nend"
        let after = "new\r\ncontext\r\nlast\n"
        try repo.write(before, file)
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        try repo.write(after, file)
        let panel = try await operations(repo)
        let diff = try WorkspaceDiff.make(old: before, new: after, ignoringWhitespace: false, granularity: .word)
        let changed = try #require(panel.snapshot.files.first)
        try await panel.perform(.hunk(changed, diff, 1))
        let partial = try await operations(repo)
        let middle = "old\r\ncontext\r\nlast\n"
        try await WorkspaceGitChangesTests().check(partial.snapshot, .staged, file, before, middle)
        try await WorkspaceGitChangesTests().check(partial.snapshot, .unstaged, file, middle, after)
        let reverse = try WorkspaceDiff.make(old: before, new: middle, ignoringWhitespace: false, granularity: .word)
        try await partial.perform(.hunk(try #require(partial.snapshot.staged.first), reverse, 0))
        let clean = try await operations(repo)
        #expect(clean.snapshot.staged.isEmpty)
        try await WorkspaceGitChangesTests().check(clean.snapshot, .unstaged, file, before, after)
    }

    @Test func linkedCheckoutMustBeMergedAndHaveNoIgnoredFilesForRemoval() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try seed(repo)
        let linked = repo.folder.appendingPathComponent("linked tree")
        try repo.git("worktree", "add", "-b", "task", linked.path)
        let tree = Repository(folder: repo.folder, root: linked)
        try tree.write("task", "file")
        try tree.git("commit", "-am", "task")
        let panel = try await operations(repo)
        let branches = try await panel.branches()
        let task = try #require(branches.first { $0.id == "task" })
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.remove(task)) }
        try await panel.perform(.merge(task))
        let updated = try await operations(repo)
        #expect(updated.snapshot.head == task.commit)
        try repo.write("secret\n", ".git/info/exclude")
        try tree.write("keep", "secret")
        await #expect(throws: WorkspaceGitError.self) { try await updated.perform(.remove(task)) }
        try FileManager.default.removeItem(at: linked.appendingPathComponent("secret"))
        try await updated.perform(.remove(task))
        #expect(!FileManager.default.fileExists(atPath: linked.path))
        try repo.git("show-ref", "--verify", "refs/heads/task")
    }

    @Test func syncWithLocalBareRemoteUsesOnlyTheConfiguredBranch() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try seed(repo)
        let bare = repo.folder.appendingPathComponent("target.git")
        try repo.git("init", "--bare", "-b", "remote-main", bare.path)
        try repo.git("remote", "add", "local", bare.path)
        try repo.git("push", "-u", "local", "main:remote-main")
        let other = repo.folder.appendingPathComponent("clone")
        try repo.git("clone", bare.path, other.path)
        let clone = Repository(folder: repo.folder, root: other)
        try repo.write("updated", "file")
        try repo.git("commit", "-am", "update")
        let panel = try await operations(repo)
        try await panel.perform(.push(try await panel.pushTarget()))
        let target = try await operations(clone)
        try await target.perform(.pull)
        let updated = try await operations(clone)
        #expect(updated.snapshot.head == panel.snapshot.head)
    }
}
