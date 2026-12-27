import Foundation
import Testing
@testable import Ghostty

struct WorkspaceGitSyncSafetyTests {
    private typealias Repository = WorkspaceGitChangesTests.Repository

    private func operations(_ repo: Repository) async throws -> WorkspaceGitOperations {
        try await WorkspaceGitOperations(snapshot: WorkspaceGitChanges.snapshot(in: repo.root),
                                         identity: WorkspaceCheckoutIdentity(repo.root))
    }

    private func seed(_ repo: Repository) throws {
        try repo.write("base\n", "file")
        try repo.git("add", "file")
        try repo.git("commit", "-m", "base")
    }

    private func remote(_ repo: Repository) throws -> (first: String, second: String) {
        try seed(repo)
        let first = repo.folder.appendingPathComponent("first.git").path
        let second = repo.folder.appendingPathComponent("second.git").path
        try repo.git("init", "--bare", "-b", "main", first)
        try repo.git("init", "--bare", "-b", "main", second)
        try repo.git("remote", "add", "origin", first)
        try repo.git("config", "branch.main.remote", "origin")
        try repo.git("config", "branch.main.merge", "refs/heads/main")
        return (first, second)
    }

    @Test func confirmationBindsBothRemoteAddressAndMappedBranch() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let urls = try remote(repo)
        let panel = try await operations(repo)
        let target = try await panel.pushTarget()
        try repo.git("remote", "set-url", "origin", urls.second)
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.push(target)) }
        try repo.git("-C", urls.second, "show-ref", "--quiet", status: 1)

        try repo.git("remote", "set-url", "origin", urls.first)
        try repo.git("config", "remote.origin.fetch", "+refs/heads/release:refs/remotes/origin/main")
        try repo.git("config", "branch.main.merge", "refs/heads/release")
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.push(target)) }
        try repo.git("-C", urls.first, "show-ref", "--quiet", status: 1)

        let updated = try await panel.pushTarget()
        #expect(updated.confirmationMessage.contains("origin/release"))
        #expect(updated.confirmationMessage.contains(urls.first))
        try await panel.perform(.push(updated))
        try repo.git("-C", urls.first, "show-ref", "--verify", "--quiet", "refs/heads/release")
        try repo.git("-C", urls.first, "show-ref", "--verify", "--quiet", "refs/heads/main", status: 1)
    }

    @Test func confirmationIncludesEveryEffectivePushURL() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let urls = try remote(repo)
        try repo.git("config", "--add", "remote.origin.url", urls.second)
        try repo.git("config", "url.\(urls.second).pushInsteadOf", urls.first)
        let panel = try await operations(repo)
        let rewritten = try await panel.pushTarget()
        #expect(rewritten.destinations == [urls.second])
        try repo.git("remote", "set-url", "--add", "--push", "origin", urls.second)
        try repo.git("remote", "set-url", "--add", "--push", "origin", urls.first)
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.push(rewritten)) }
        let confirmed = try await panel.pushTarget()
        #expect(confirmed.destinations == [urls.second, urls.first])
        try await panel.perform(.push(confirmed))
        for url in [urls.first, urls.second] {
            try repo.git("-C", url, "show-ref", "--verify", "--quiet", "refs/heads/main")
        }
    }

    @Test func confirmationBindsRemoteNameAndSourceCommit() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let urls = try remote(repo)
        let panel = try await operations(repo)
        let target = try await panel.pushTarget()
        try repo.git("remote", "add", "alternate", urls.first)
        try repo.git("config", "remote.alternate.fetch", "+refs/heads/main:refs/remotes/origin/main")
        try repo.git("config", "branch.main.remote", "alternate")
        await #expect(throws: WorkspaceGitError.self) { try await panel.perform(.push(target)) }
        try repo.git("config", "branch.main.remote", "origin")
        try repo.git("commit", "--allow-empty", "-m", "later")
        let refreshed = try await operations(repo)
        await #expect(throws: WorkspaceGitError.self) { try await refreshed.perform(.push(target)) }
        try repo.git("-C", urls.first, "show-ref", "--quiet", status: 1)
    }

    @Test func confirmedURLIsNotRewrittenTwice() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let urls = try remote(repo)
        let alias = repo.folder.appendingPathComponent("alias.git").path
        try repo.git("remote", "set-url", "origin", alias)
        try repo.git("config", "url.\(urls.first).insteadOf", alias)
        try repo.git("config", "url.\(urls.second).insteadOf", urls.first)
        let panel = try await operations(repo)
        let target = try await panel.pushTarget()
        #expect(target.destinations == [urls.first])
        try await panel.perform(.push(target))
        try repo.git("-C", urls.first, "show-ref", "--verify", "--quiet", "refs/heads/main")
        try repo.git("-C", urls.second, "show-ref", "--quiet", status: 1)
    }

    @Test func pushConfirmationStripsCredentialsAndRejectsAmbiguousAddresses() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        _ = try remote(repo)
        try repo.git("remote", "set-url", "--add", "--push", "origin", "https://user:example@example.invalid/project.git?test=example#test")
        try repo.git("remote", "set-url", "--add", "--push", "origin", "https://example.invalid/other.git")
        try repo.git("remote", "set-url", "--add", "--push", "origin", "git@example.invalid:team/project.git?test=example#test")
        let panel = try await operations(repo)
        let target = try await panel.pushTarget()
        #expect(target.destinations == [
            "https://example.invalid/project.git", "https://example.invalid/other.git", "example.invalid:team/project.git",
        ])
        #expect(!target.confirmationMessage.contains("@"))
        #expect(!target.confirmationMessage.contains("test=example"))
        try repo.git("remote", "set-url", "--add", "--push", "origin", "two\naddresses")
        await #expect(throws: WorkspaceGitError.self) { _ = try await panel.pushTarget() }
    }

    @Test func syncTransportErrorsHideGitDiagnostics() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        _ = try remote(repo)
        let missing = repo.folder.appendingPathComponent("unavailable-test-destination.git").path
        try repo.git("remote", "set-url", "origin", missing)
        let panel = try await operations(repo)
        let target = try await panel.pushTarget()
        for action in [WorkspaceGitOperations.Action.push(target), .pull] {
            do {
                try await panel.perform(action)
                Issue.record("Git accepted a missing destination")
            } catch let error as WorkspaceGitError {
                #expect(!error.localizedDescription.contains("unavailable-test-destination"))
            }
        }
    }

    @Test func fastForwardOverridesConfiguredSquashAndAllowsAnAncestor() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try seed(repo)
        try repo.git("branch", "base")
        try repo.git("checkout", "-b", "task")
        try repo.write("updated\n", "file")
        try repo.git("commit", "-am", "update")
        try repo.git("checkout", "main")
        try repo.git("config", "branch.main.mergeOptions", "--squash")
        let panel = try await operations(repo)
        let branches = try await panel.branches()
        let task = try #require(branches.first { $0.id == "task" })
        try await panel.perform(.merge(task))
        let updated = try await operations(repo)
        #expect(updated.snapshot.head == task.commit)
        #expect(updated.snapshot.staged.isEmpty)
        let base = try #require(branches.first { $0.id == "base" })
        try await updated.perform(.merge(base))
    }
}
