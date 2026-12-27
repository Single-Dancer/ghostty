import Foundation
import Testing
@testable import Ghostty

extension WorkspaceIntegrationTests {
    @Test(arguments: ["directory", "file", "link", "sibling"])
    func previewChecksIgnoredPathsIncludingAncestorsAndDescendants(obstacle: String) async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        try repo.write("local\n", ".gitignore")
        try repo.git("add", ".gitignore")
        try repo.git("commit", "-m", "ignore local")
        let path = obstacle == "directory" ? "local" : "local/new"
        let tree = try await task("feature", file: path, in: repo)
        let files = FileManager.default
        let local = repo.root.appendingPathComponent("local")
        switch obstacle {
        case "file":
            try repo.write("local only", "local")
        case "link":
            try files.createSymbolicLink(atPath: local.path, withDestinationPath: "missing")
        default:
            try files.createDirectory(at: local, withIntermediateDirectories: false)
            try repo.write("local only", "local/old")
        }
        if obstacle == "sibling" {
            let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [tree])
            try await plan.merge {}
            #expect(try String(contentsOf: local.appendingPathComponent("old"), encoding: .utf8) == "local only")
            #expect(try String(contentsOf: local.appendingPathComponent("new"), encoding: .utf8) == "feature")
        } else {
            await #expect(throws: WorkspaceGitError.self) {
                try await WorkspaceIntegration.prepare(in: repo.root, trees: [tree])
            }
        }
    }

    @MainActor
    @Test func checksIgnoredFilesAgainBeforeEachMerge() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        try repo.write("local.cfg\n", ".gitignore")
        try repo.git("add", ".gitignore")
        try repo.git("commit", "-m", "ignore local")
        let first = try await task("first", file: "a", in: repo)
        let second = try await task("second", file: "local.cfg", in: repo)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [first, second])
        var confirmations = 0
        await #expect(throws: WorkspaceGitError.self) {
            try await plan.merge {
                confirmations += 1
                if confirmations == 3 { try repo.write("local only", "local.cfg") }
            }
        }
        #expect(confirmations == 3)
        #expect(try await WorkspaceReviewBase.head(in: repo.root) == plan.sources[0].snapshot.head)
        #expect(try String(contentsOf: repo.root.appendingPathComponent("local.cfg"), encoding: .utf8) == "local only")
    }

    @Test func branchSwitchInsideMergeHookCannotRetargetUpdate() async throws {
        let repo = try seed()
        defer { repo.cleanUp() }
        let tree = try await task("feature", file: "result", in: repo)
        try repo.git("commit", "--allow-empty", "-m", "diverge")
        try repo.git("branch", "other")
        try repo.git("config", "core.hooksPath", ".git/hooks")
        let hook = ".git/hooks/pre-merge-commit"
        try repo.write("#!/bin/sh\n/usr/bin/git symbolic-ref HEAD refs/heads/other\n", hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: repo.root.appendingPathComponent(hook).path)
        let plan = try await WorkspaceIntegration.prepare(in: repo.root, trees: [tree])
        await #expect(throws: WorkspaceGitError.self) { try await plan.merge {} }
        #expect(try await WorkspaceGit.read(in: repo.root, "branch", "--show-current") == "other")
        #expect(try await WorkspaceGit.read(in: repo.root, "rev-parse", "main") == plan.target.head)
        #expect(try await WorkspaceGit.read(in: repo.root, "rev-parse", "other") == plan.target.head)
    }
}
