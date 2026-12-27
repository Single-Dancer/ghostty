import Foundation
import Testing
@testable import Ghostty

struct WorkspaceIntegrationTests {
    typealias Repository = WorkspaceGitChangesTests.Repository

    @Test func nonFastForwardPreservesIgnoredLocalFile() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let tree = try await task("feature", file: "local.cfg", in: repo)
        try repo.write("local.cfg\n", ".gitignore")
        try repo.git("add", ".gitignore")
        try repo.git("commit", "-m", "ignore local configuration")
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [tree])
        try repo.write("local only", "local.cfg")
        try await assertPreserved(repo, plan: plan)
    }

    @Test func failedMergePreservesAssumeUnchangedEdit() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        try repo.write("original", "local.cfg")
        try repo.git("add", "local.cfg")
        try repo.git("commit", "-m", "tracked configuration")
        let tree = try await task("feature", file: "local.cfg", in: repo)
        try repo.git("commit", "--allow-empty", "-m", "diverge")
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [tree])
        try repo.git("update-index", "--assume-unchanged", "local.cfg")
        try repo.write("local only", "local.cfg")
        try await assertPreserved(repo, plan: plan)
    }

    private func assertPreserved(_ repo: Repository, plan: WorkspaceIntegration) async throws {
        let index = try await WorkspaceGit.read(in: repo.root, "ls-files", "--stage", "-v")
        await #expect(throws: WorkspaceGitError.self) { try await plan.merge {} }
        #expect(try String(contentsOf: repo.root.appendingPathComponent("local.cfg"), encoding: .utf8) == "local only")
        #expect(try await WorkspaceReviewBase.head(in: repo.root) == plan.target.head)
        #expect(try await WorkspaceGit.read(in: repo.root, "ls-files", "--stage", "-v") == index)
    }

    @Test(arguments: [false, true])
    func previewHonorsTrackedMergeAttributes(union: Bool) async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        try repo.write("one\ntwo\nthree\nfour\n", "file")
        try repo.write(union ? "file merge=union\n" : "file -merge\n", ".gitattributes")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base attributes")
        let tree = try await task("feature", file: "file", in: repo, text: "feature\ntwo\nthree\nfour\n")
        try repo.write(union ? "main\ntwo\nthree\nfour\n" : "one\ntwo\nthree\nmain\n", "file")
        try repo.git("commit", "-am", "diverge")
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [tree])
        if union {
            try #require(plan.preview.conflicts.isEmpty)
            try await plan.merge {}
            let content = try String(contentsOf: repo.root.appendingPathComponent("file"), encoding: .utf8)
            #expect(content.contains("main\n") && content.contains("feature\n"))
        } else {
            #expect(plan.preview.conflicts == ["file"])
            #expect(try await WorkspaceReviewBase.head(in: repo.root) == plan.target.head)
        }
    }

    @Test func branchMergeOptionsCannotSilentlyDropTask() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let tree = try await task("feature", file: "result", in: repo)
        try repo.git("commit", "--allow-empty", "-m", "diverge")
        try repo.git("config", "branch.main.mergeOptions", "--strategy=ours")
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [tree])
        try await plan.merge {}
        #expect(try String(contentsOf: repo.root.appendingPathComponent("result"), encoding: .utf8) == "feature")
        #expect(try await WorkspaceGit.read(in: repo.root, "config", "branch.main.mergeOptions") == "--strategy=ours")
    }

    @MainActor
    @Test func targetSwitchDuringFinalConfirmationMovesNeitherBranch() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let tree = try await task("feature", file: "result", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [tree])
        var confirmations = 0
        await #expect(throws: (any Error).self) {
            try await plan.merge {
                confirmations += 1
                if confirmations == 2 { try repo.git("switch", "-c", "other") }
            }
        }
        #expect(confirmations == 2)
        #expect(try await WorkspaceGit.read(in: repo.root, "rev-parse", "main") == plan.target.head)
        #expect(try await WorkspaceGit.read(in: repo.root, "rev-parse", "other") == plan.target.head)
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent("result").path))
    }

    @Test func previewDetectsConflictBetweenTasksWithoutTouchingTarget() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let first = try await task("first", file: "same", in: repo)
        let middle = try await task("middle", file: "other", in: repo)
        let last = try await task("last", file: "same", in: repo)
        let initial = try await WorkspaceReviewBase.head(in: repo.root)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [first, middle, last])
        #expect(plan.preview.conflicts == ["same"])
        await #expect(throws: WorkspaceGitError.self) { try await plan.merge {} }
        #expect(try await WorkspaceReviewBase.head(in: repo.root) == initial)
        #expect(try await WorkspaceGitChanges.snapshot(in: repo.root).files.isEmpty)
    }

    @Test func chosenBranchesMergeInOrderAndStalePreviewCannotReplay() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let first = try await task("first", file: "a", in: repo)
        let second = try await task("second", file: "b", in: repo)
        let other = try await task("other", file: "c", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [first, first, second])
        #expect(plan.preview.conflicts.isEmpty)
        #expect(plan.preview.steps.map(\.source.branch) == ["first", "second"])
        try await plan.merge {}
        await #expect(throws: (any Error).self) { try await plan.merge {} }
        #expect(try String(contentsOf: repo.root.appendingPathComponent("a"), encoding: .utf8) == "first")
        #expect(try String(contentsOf: repo.root.appendingPathComponent("b"), encoding: .utf8) == "second")
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent("c").path))
        try other.validate(for: repo.root)
        let again = try await WorkspaceIntegration.prepare(in: repo.root, trees: [first, second])
        #expect(again.preview.steps.isEmpty)
    }

    @Test func rejectsDirtySourceOrTargetAndMovedTipsBeforeFirstWrite() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let first = try await task("first", file: "a", in: repo)
        let second = try await task("second", file: "b", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [first, second])
        let later = Repository(folder: repo.folder, root: second.directory)
        try later.write("untracked", "notes")
        await #expect(throws: WorkspaceGitError.self) { try await plan.merge {} }
        try later.git("add", "notes")
        try later.git("commit", "-m", "after review")
        await #expect(throws: WorkspaceGitError.self) { try await plan.merge {} }
        try repo.write("local", "notes")
        await #expect(throws: WorkspaceGitError.self) { try await WorkspaceIntegration.prepare(in: repo.root, trees: [first]) }
        #expect(try await WorkspaceReviewBase.head(in: repo.root) == plan.target.head)
        #expect(try String(contentsOf: repo.root.appendingPathComponent("notes"), encoding: .utf8) == "local")
    }

    @Test func cancellationAndRevokedApprovalDoNotAdvanceTarget() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let first = try await task("first", file: "a", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [first])
        await #expect(throws: WorkspaceGitError.self) {
            try await plan.merge { throw WorkspaceGitError.repositoryChanged }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WorkspaceIntegration.prepare(in: repo.root, trees: [first])
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await WorkspaceReviewBase.head(in: repo.root) == plan.target.head)
    }

    func seed() throws -> Repository {
        let repo = try Repository()
        try repo.git("config", "core.hooksPath", "/dev/null")
        try repo.git("config", "user.name", "Test")
        try repo.git("config", "user.email", "test@example.invalid")
        try repo.git("config", "commit.gpgSign", "false")
        try repo.git("commit", "--allow-empty", "-m", "base")
        return repo
    }

    func task(_ name: String, file: String, in repo: Repository, text: String? = nil) async throws -> WorkspaceWorktree {
        let source = try await WorkspaceRepository.inspect(repo.root)
        let checkout = try #require(source)
        let tree = try await checkout.create(branch: name, sessionDirectory: repo.root)
        let linked = Repository(folder: repo.folder, root: tree.directory)
        let parent = linked.root.appendingPathComponent(file).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try linked.write(text ?? name, file)
        try linked.git("add", "-f", file)
        try linked.git("commit", "-m", name)
        return tree
    }
}
