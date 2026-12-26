import Foundation
import Testing
@testable import Ghostty

struct WorkspaceWorktreeTests {
    func git(_ arguments: String..., in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path, "-c", "user.name=Workspace",
                             "-c", "user.email=test@example.invalid", "-c", "core.hooksPath=/dev/null"] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    @MainActor
    @Test func newBranchUsesPreviewedCommitAndPreservesSharedChanges() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = root.appendingPathComponent("Local Project")
        let child = repo.appendingPathComponent("app one")
        try files.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(repo)
        let plain = try await WorkspaceRepository.inspect(project.directory)
        #expect(plain == nil)
        try git("init", "-b", "main", in: repo)
        let file = child.appendingPathComponent("code")
        try "base".write(to: file, atomically: true, encoding: .utf8)
        try git("add", ".", in: repo)
        try git("commit", "-m", "First", in: repo)
        let snapshot = try await WorkspaceRepository.inspect(project.directory)
        let plan = try #require(snapshot)
        #expect(plan.branch == "main")
        try "later".write(to: file, atomically: true, encoding: .utf8)
        try git("commit", "-am", "Next", in: repo)
        try "dirty".write(to: file, atomically: true, encoding: .utf8)
        let selection = try project.sessionDirectory(WorkspaceCatalog.checkedDirectory(child))
        let tree = try await plan.create(branch: "work/search", sessionDirectory: selection)
        #expect(tree.directory.path == plan.destination(for: "work/search").path)
        let target = tree.directory.appendingPathComponent("app one")
        #expect(try String(contentsOf: target.appendingPathComponent("code"), encoding: .utf8) == "base")
        #expect(try String(contentsOf: file, encoding: .utf8) == "dirty")
        #expect(throws: WorkspaceLaunchError.outsideProject) { try project.sessionDirectory(target) }
        #expect(try project.sessionDirectory(target, worktree: tree).path == target.path)
        catalog.recordConversation(UUID(), tool: .codex, title: nil, projectID: project.id,
                                   directory: target, worktree: tree)
        let history = try #require(WorkspaceCatalog(defaults: defaults).projects.first?.conversations?.first)
        #expect(history.subdirectory == "app one")
        #expect(try history.directory(in: project).path == target.path)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = project.id
        config.workspaceProjectDirectory = project.directory
        config.workspaceWorktree = tree
        config.workingDirectory = target.path
        try config.prepareWorkspaceDirectory(in: catalog)
        try files.moveItem(at: tree.directory.appendingPathComponent(".git"),
                           to: tree.directory.appendingPathComponent("moved"))
        #expect(throws: (any Error).self) { try history.directory(in: project) }
        #expect(throws: (any Error).self) { try config.prepareWorkspaceDirectory(in: catalog) }
        catalog.remove(project.id)
        #expect(files.fileExists(atPath: target.path))
    }

    @MainActor
    @Test func linkedProjectSupportsAnotherWorktreeAndRejectsForeignHistory() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = root.appendingPathComponent("project")
        let linked = root.appendingPathComponent("linked")
        let other = root.appendingPathComponent("other")
        try files.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: other, withIntermediateDirectories: false)
        try git("init", "-b", "main", in: repo)
        try git("commit", "--allow-empty", "-m", "First", in: repo)
        try git("worktree", "add", "-b", "linked", linked.path, in: repo)
        let directory = try WorkspaceCatalog.checkedDirectory(linked)
        let snapshot = try await WorkspaceRepository.inspect(directory)
        let plan = try #require(snapshot)
        let tree = try await plan.create(branch: "review", sessionDirectory: directory)
        try tree.validate(for: directory)
        try git("init", "-b", "main", in: other)
        #expect(throws: WorkspaceGitError.self) {
            try tree.validate(for: WorkspaceCatalog.checkedDirectory(other))
        }
        let original = tree.directory
        let moved = root.appendingPathComponent("moved")
        try files.moveItem(at: original, to: moved)
        try files.createSymbolicLink(at: original, withDestinationURL: moved)
        #expect(throws: WorkspaceGitError.self) { try tree.validate(for: directory) }
    }

    @MainActor
    @Test func conflictsAreRejectedBeforeCreatingAWorktree() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = root.appendingPathComponent("Project")
        try files.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let directory = try WorkspaceCatalog.checkedDirectory(repo)
        try git("init", "-b", "main", in: repo)
        try git("commit", "--allow-empty", "-m", "First", in: repo)
        let snapshot = try await WorkspaceRepository.inspect(directory)
        let plan = try #require(snapshot)
        let existing = plan.destination(for: "collision")
        try files.createDirectory(at: existing, withIntermediateDirectories: false)
        let untracked = directory.appendingPathComponent("untracked")
        try files.createDirectory(at: untracked, withIntermediateDirectories: false)
        for branch in ["main", "-f", "@{-1}", "../outside", "bad name", "collision"] {
            await #expect(throws: (any Error).self) {
                try await plan.create(branch: branch, sessionDirectory: directory)
            }
        }
        await #expect(throws: (any Error).self) {
            try await plan.create(branch: "task", sessionDirectory: untracked)
        }
        #expect(try files.contentsOfDirectory(atPath: existing.path).isEmpty)
        #expect(!files.fileExists(atPath: plan.destination(for: "task").path))
        try git("branch", "task", in: repo)
        try git("branch", "collision", in: repo)
    }

    @MainActor
    @Test func missingWorktreeHistoryNeverReopensInTheSharedDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("child"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = WorkspaceProject(id: UUID(), directory: try WorkspaceCatalog.checkedDirectory(root), name: "Project")
        let missing = root.appendingPathComponent(UUID().uuidString)
        let data = try JSONSerialization.data(withJSONObject: [
            "tool": "Codex", "sessionID": UUID().uuidString, "updated": 0, "subdirectory": "child",
            "worktree": ["directory": missing.absoluteString, "gitDirectory": missing.absoluteString],
        ])
        let item = try JSONDecoder().decode(WorkspaceConversation.self, from: data)
        #expect(throws: (any Error).self) { try item.directory(in: project) }
    }
}
