import Foundation
import Testing
@testable import Ghostty

struct WorkspaceGitCommitSafetyTests {
    private typealias Repository = WorkspaceGitChangesTests.Repository

    private func prepare(_ repo: Repository, hook: String) async throws -> WorkspaceGitOperations {
        try repo.git("config", "user.name", "Workspace")
        try repo.git("config", "user.email", "test@example.invalid")
        try repo.git("config", "commit.gpgSign", "false")
        try repo.git("config", "core.hooksPath", ".git/hooks")
        try repo.write("original\n", "a")
        try repo.git("add", "a")
        try repo.git("commit", "-m", "initial")
        try repo.git("branch", "other")
        try repo.write("reviewed\n", "a")
        try repo.git("add", "a")
        try repo.write("unrelated\n", "b")
        try repo.write("#!/bin/sh\n\(hook)\n", ".git/hooks/pre-commit")
        let path = repo.root.appendingPathComponent(".git/hooks/pre-commit").path
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        return try await WorkspaceGitOperations(snapshot: WorkspaceGitChanges.snapshot(in: repo.root),
                                               identity: WorkspaceCheckoutIdentity(repo.root))
    }

    @Test func concurrentStageCannotExpandReviewedCommit() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let panel = try await prepare(repo, hook: "git add b")
        await #expect(throws: GitChangeReadError.indexChanged) { try await panel.perform(.commit("only a")) }
        let after = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(after.head == panel.snapshot.head)
        #expect(after.staged.map(\.path) == ["a", "b"])
    }

    @Test func switchToAnotherBranchAtSameCommitCannotRetargetCommit() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let panel = try await prepare(repo, hook: "git switch -q other")
        await #expect(throws: GitChangeReadError.indexChanged) { try await panel.perform(.commit("for main")) }
        let after = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(after.branch == "other")
        #expect(after.head == panel.snapshot.head)
        #expect(after.staged.map(\.path) == ["a"])
    }

    @Test func configuredReferenceHookStillReceivesThePreparedUpdateAndCanRejectIt() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let panel = try await prepare(repo, hook: "exit 0")
        let hook = ".git/hooks/reference-transaction"
        try repo.write("""
        #!/bin/sh
        if test "$1" = prepared; then
            cat >.git/prepared
            exit 1
        fi

        """, hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: repo.root.appendingPathComponent(hook).path)
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.commit("blocked")) }
        let prepared = try String(contentsOf: repo.root.appendingPathComponent(".git/prepared"), encoding: .utf8)
        #expect(prepared.contains("refs/heads/main"))
        #expect(try await WorkspaceGitChanges.snapshot(in: repo.root).head == panel.snapshot.head)
    }

    @Test func commitInLinkedWorktreeUsesItsOwnIndexAndCommonHooks() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let main = try await prepare(repo, hook: "exit 0")
        try repo.git("config", "--unset", "core.hooksPath")
        let linked = Repository(folder: repo.folder, root: repo.folder.appendingPathComponent("linked"))
        try repo.git("worktree", "add", "--detach", linked.root.path, "HEAD")
        try linked.write("another edit\n", "a")
        try linked.git("add", "a")
        let post = repo.root.appendingPathComponent(".git/hooks/post-commit")
        try repo.write("#!/bin/sh\necho finished > hook-result\n", ".git/hooks/post-commit")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: post.path)
        let panel = try await WorkspaceGitOperations(snapshot: WorkspaceGitChanges.snapshot(in: linked.root),
                                                     identity: WorkspaceCheckoutIdentity(linked.root))
        try await panel.perform(.commit("detached"))
        let after = try await WorkspaceGitChanges.snapshot(in: linked.root)
        #expect(after.head != panel.snapshot.head && after.staged.isEmpty)
        #expect(FileManager.default.fileExists(atPath: linked.root.appendingPathComponent("hook-result").path))
        let untouched = try await main.validate()
        #expect(untouched.staged.map(\.path) == ["a"])
    }
}
