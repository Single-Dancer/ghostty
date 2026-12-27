import Foundation
import Testing
@testable import Ghostty

struct WorkspaceWorktreeInventoryTests {
    typealias Repository = WorkspaceGitChangesTests.Repository

    @Test func refreshingOpenInventoryUsesTheNewTargetHead() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let task = repo.folder.appendingPathComponent("task")
        try repo.git("worktree", "add", "-b", "task", task.path)
        let tree = Repository(folder: repo.folder, root: task)
        try tree.git("commit", "--allow-empty", "-m", "feature")
        let panel = try await WorkspaceGitOperations(
            snapshot: WorkspaceGitChanges.snapshot(in: repo.root), identity: WorkspaceCheckoutIdentity(repo.root)
        )
        let initial = try await panel.worktrees()
        let before = try #require(initial.first { $0.path == task.path })
        let pending = await panel.inspect(before)
        #expect(!pending.merged)
        #expect(pending.removable == nil)

        try repo.git("merge", "--ff-only", "task")
        let refreshed = try await panel.worktrees()
        let after = try #require(refreshed.first { $0.path == task.path })
        let ready = await panel.inspect(after)
        #expect(ready.merged)
        #expect(ready.removable != nil)
        let confirmed = try await after.target.validate()
        #expect(confirmed.head == after.branch?.commit)
        try repo.git("switch", "-c", "different-target")
        await #expect(throws: GitChangeReadError.self) { try await after.target.validate() }
        let switched = try await panel.worktrees()
        #expect(switched.first?.target.snapshot.branch == "different-target")
    }

    @Test func protectsDetachedLockedAndUnmergedCheckouts() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let task = repo.folder.appendingPathComponent("task dir")
        let detached = repo.folder.appendingPathComponent("detached")
        try repo.git("worktree", "add", "-b", "task", task.path)
        try repo.git("worktree", "add", "--detach", detached.path)
        let operations = try await WorkspaceGitOperations(
            snapshot: WorkspaceGitChanges.snapshot(in: repo.root), identity: WorkspaceCheckoutIdentity(repo.root)
        )
        let registrations = try await operations.worktrees()
        #expect(registrations.count == 3)
        #expect(registrations.first?.main == true)
        let detachedEntry = try #require(registrations.first { $0.path == detached.path })
        #expect(detachedEntry.branch == nil)
        let entry = try #require(registrations.first { $0.path == task.path })
        let initial = await operations.inspect(entry)
        #expect(initial.removable != nil)
        let branch = try #require(entry.branch)
        let tree = Repository(folder: repo.folder, root: task)
        try tree.write("*.tmp\n", ".gitignore")
        try tree.write("private", "build.tmp")
        let dirty = await operations.inspect(entry)
        #expect(dirty.removable == nil)
        try tree.git("add", ".gitignore")
        try tree.git("commit", "-m", "unmerged")
        let updated = try await operations.worktrees()
        let change = try #require(updated.first { $0.path == task.path })
        let unmerged = await operations.inspect(change)
        #expect(!unmerged.merged && unmerged.removable == nil)
        await #expect(throws: WorkspaceGitError.self) { try await operations.perform(.remove(branch)) }
        try repo.git("worktree", "lock", task.path)
        let locked = try await operations.worktrees()
        #expect(locked.first { $0.path == task.path }?.locked == true)
        #expect(FileManager.default.fileExists(atPath: task.path))
    }

    @Test func confirmationDoesNotAuthorizeReplacementAtSamePath() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.git("commit", "--allow-empty", "-m", "base")
        let task = repo.folder.appendingPathComponent("task")
        try repo.git("worktree", "add", "-b", "task", task.path)
        let operations = try await WorkspaceGitOperations(
            snapshot: WorkspaceGitChanges.snapshot(in: repo.root), identity: WorkspaceCheckoutIdentity(repo.root)
        )
        let entries = try await operations.worktrees()
        let entry = try #require(entries.first { $0.path == task.path })
        let report = await operations.inspect(entry)
        let original = try #require(report.removable)
        let branch = try #require(entry.branch)
        try repo.git("worktree", "remove", "--", task.path)
        try repo.git("worktree", "add", task.path, "task")
        await #expect(throws: WorkspaceGitError.self) {
            try await operations.perform(.remove(branch, expected: original))
        }
        #expect(FileManager.default.fileExists(atPath: task.path))
    }
}
