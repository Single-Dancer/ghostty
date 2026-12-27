import Foundation
import Testing
@testable import Ghostty

extension WorkspaceWorktreeTests {
    func withRepository(_ body: (URL) async throws -> Void) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("Local Project", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try git("init", "-b", "main", in: directory)
        try git("commit", "--allow-empty", "-m", "Créé", in: directory)
        try await body(directory.resolvingSymlinksInPath())
    }

    private func preview(_ directory: URL) async throws -> WorkspaceRepository {
        let repository = try await WorkspaceRepository.inspect(directory)
        return try #require(repository)
    }

    @Test func replacingBothCheckoutAndRegistrationInvalidatesSavedIdentity() async throws {
        try await withRepository { project in
            let plan = try await preview(project)
            let tree = try await plan.create(branch: "feature/search", sessionDirectory: project)
            let data = try PropertyListEncoder().encode(tree)
            let saved = try PropertyListDecoder().decode(WorkspaceWorktree.self, from: data)
            try git("commit", "--allow-empty", "-m", "Next", in: tree.directory)
            try saved.validate(for: project)
            try git("checkout", "-q", "--detach", in: tree.directory)
            try saved.validate(for: project)
            try git("worktree", "remove", tree.directory.path, in: project)
            let replacement = try await plan.create(branch: "feature-search", sessionDirectory: project)
            #expect(replacement.directory == tree.directory)
            #expect(replacement.gitDirectory == tree.gitDirectory)
            #expect(throws: WorkspaceGitError.self) { try saved.validate(for: project) }
            #expect(throws: WorkspaceGitError.self) { try saved.relocated(to: replacement.directory, for: project) }
        }
    }

    @Test func legacyPathsAloneDoNotAuthorizeAnExistingCheckout() async throws {
        try await withRepository { project in
            let tree = try await preview(project).create(branch: "legacy", sessionDirectory: project)
            let data = try JSONEncoder().encode(["directory": tree.directory, "gitDirectory": tree.gitDirectory])
            let legacy = try JSONDecoder().decode(WorkspaceWorktree.self, from: data)
            #expect(!legacy.hasRecordedIdentity)
            #expect(throws: WorkspaceGitError.self) { try legacy.validate(for: project) }
            #expect(throws: WorkspaceGitError.self) { try legacy.relocated(to: tree.directory, for: project) }
        }
    }

    @Test func relocationFollowsOnlyTheOriginalRegisteredCheckout() async throws {
        try await withRepository { project in
            let plan = try await preview(project)
            let tree = try await plan.create(branch: "original", sessionDirectory: project)
            let other = try await plan.create(branch: "other", sessionDirectory: project)
            let moved = project.deletingLastPathComponent().appendingPathComponent("moved", isDirectory: true)
            try git("worktree", "move", tree.directory.path, moved.path, in: project)
            #expect(tree.hasRecordedIdentity)
            #expect(throws: WorkspaceGitError.self) { try tree.validate(for: project) }
            #expect(throws: WorkspaceGitError.self) { try tree.relocated(to: project, for: project) }
            #expect(throws: WorkspaceGitError.self) { try tree.relocated(to: other.directory, for: project) }
            let relocated = try tree.relocated(to: moved, for: project)
            #expect(relocated.directory == moved)
            try relocated.validate(for: project)
        }
    }

    @Test func replacingTheProjectWithACloneInvalidatesPreview() async throws {
        try await withRepository { project in
            let plan = try await preview(project)
            let moved = project.deletingLastPathComponent().appendingPathComponent("original")
            try FileManager.default.moveItem(at: project, to: moved)
            try git("clone", "--quiet", moved.path, project.path, in: moved)
            await #expect(throws: (any Error).self) {
                try await plan.create(branch: "clone", sessionDirectory: project)
            }
            #expect(!FileManager.default.fileExists(atPath: plan.destination(for: "clone").path))
            try git("branch", "clone", in: project)
        }
    }

    @Test func changingOnlyGitAdministrationInvalidatesPreview() async throws {
        try await withRepository { project in
            let plan = try await preview(project)
            let metadata = project.appendingPathComponent(".git")
            let moved = project.appendingPathComponent("backup")
            try FileManager.default.moveItem(at: metadata, to: moved)
            try FileManager.default.copyItem(at: moved, to: metadata)
            await #expect(throws: (any Error).self) {
                try await plan.create(branch: "replacement", sessionDirectory: project)
            }
            try git("branch", "replacement", in: project)
        }
    }

    @Test func redirectedProjectInvalidatesPreviewBeforeCreatingAnything() async throws {
        try await withRepository { project in
            try git("config", "extensions.worktreeConfig", "true", in: project)
            let plan = try await preview(project)
            let other = project.deletingLastPathComponent().appendingPathComponent("unrelated")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            try git("config", "--worktree", "core.worktree", other.path, in: project)
            do {
                _ = try await plan.create(branch: "drift", sessionDirectory: project)
                Issue.record("The preview no longer refers to this repository root")
            } catch WorkspaceGitError.repositoryChanged {
                // The panel will require a new preview before it can submit again.
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
            try git("config", "--worktree", "--unset", "core.worktree", in: project)
            #expect(!FileManager.default.fileExists(atPath: plan.destination(for: "drift").path))
            let branches = try await WorkspaceGit.read(in: project, "branch", "--list", "drift")
            let trees = try await WorkspaceGit.read(in: project, "worktree", "list", "--porcelain")
            #expect(branches.isEmpty)
            #expect(!trees.contains("--drift"))
        }
    }

    @Test func corruptRegistrationCannotBeReopened() async throws {
        try await withRepository { project in
            let files = FileManager.default
            let tree = try await preview(project).create(branch: "corrupt", sessionDirectory: project)
            let metadata = tree.directory.appendingPathComponent(".git")
            let registration = ["HEAD", "commondir"].map { tree.gitDirectory.appendingPathComponent($0) }
            for path in registration + [metadata] {
                let original = try Data(contentsOf: path)
                try files.removeItem(at: path)
                #expect(throws: WorkspaceGitError.self) { try tree.validate(for: project) }
                try "invalid\n".write(to: path, atomically: true, encoding: .utf8)
                #expect(throws: WorkspaceGitError.self) { try tree.validate(for: project) }
                try (Data([0x0a]) + original).write(to: path)
                #expect(throws: WorkspaceGitError.self) { try tree.validate(for: project) }
                try original.write(to: path)
                try tree.validate(for: project)
            }
        }
    }

    @Test func checkoutConfigurationCannotRedirectTheGitRoot() async throws {
        try await withRepository { project in
            let tree = try await preview(project).create(branch: "redirect", sessionDirectory: project)
            try git("config", "extensions.worktreeConfig", "true", in: project)
            try git("config", "--worktree", "core.worktree", project.path, in: tree.directory)
            await #expect(throws: WorkspaceGitError.self) { try await tree.validateGit(for: project) }
            try git("config", "--worktree", "--unset", "core.worktree", in: tree.directory)
            try await tree.validateGit(for: project)
            try git("config", "--worktree", "core.bare", "true", in: tree.directory)
            await #expect(throws: WorkspaceGitError.self) { try await tree.validateGit(for: project) }
        }
    }

    @Test(arguments: [("stale/path", "stale-path"), ("t/Est", "t-est")])
    func staleRegistrationDoesNotLeaveANewBranchOnRetry(originalName: String, retryName: String) async throws {
        try await withRepository { project in
            try git("config", "core.ignorecase", "true", in: project)
            let plan = try await preview(project)
            let original = try await plan.create(branch: originalName, sessionDirectory: project)
            let moved = project.deletingLastPathComponent().appendingPathComponent("moved")
            try FileManager.default.moveItem(at: original.directory, to: moved)
            for _ in 0..<2 {
                do {
                    _ = try await plan.create(branch: retryName, sessionDirectory: project)
                    Issue.record("The missing checkout still has a registration")
                } catch WorkspaceGitError.destinationRegistered {
                    continue
                }
            }
            #expect(FileManager.default.fileExists(atPath: original.gitDirectory.path))
            #expect(FileManager.default.fileExists(atPath: moved.path))
            try git("branch", retryName, in: project)
        }
    }

    @Test func failedAddReportsAndPreservesTheBranchGitAlreadyCreated() async throws {
        try await withRepository { project in
            let plan = try await preview(project)
            // Git creates the branch before trying to create this administration directory.
            let obstruction = project.appendingPathComponent(".git/worktrees")
            try Data().write(to: obstruction)
            do {
                _ = try await plan.create(branch: "partial", sessionDirectory: project)
                Issue.record("Git cannot create the administration directory")
            } catch {
                let message = error.localizedDescription
                #expect(message.contains(localized("Branch exists")))
                #expect(message.contains(localized("Directory does not exist")))
                #expect(message.contains(localized("Worktree not registered")))
            }
            try git("show-ref", "--verify", "refs/heads/partial", in: project)
            await #expect(throws: WorkspaceGitError.self) {
                try await plan.create(branch: "partial", sessionDirectory: project)
            }
        }
    }

    @Test func nonUTF8CheckoutOutputDoesNotTurnSuccessIntoFailure() async throws {
        try await withRepository { project in
            try git("config", "i18n.logOutputEncoding", "ISO-8859-1", in: project)
            let tree = try await preview(project).create(branch: "encoded", sessionDirectory: project)
            try tree.validate(for: project)
        }
    }

    @Test func warningsDoNotPolluteStructuredGitOutput() async throws {
        try await withRepository { project in
            // rev-parse still returns the commit but warns that HEAD is ambiguous.
            try git("update-ref", "refs/tags/HEAD", "HEAD", in: project)
            let plan = try await preview(project)
            let tree = try await plan.create(branch: "warn", sessionDirectory: project)
            try tree.validate(for: project)
        }
    }
}
