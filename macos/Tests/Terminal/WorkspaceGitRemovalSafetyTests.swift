import AppKit
import Testing
@testable import Ghostty

struct WorkspaceGitRemovalSafetyTests {
    private typealias Repository = WorkspaceGitChangesTests.Repository

    private func linkedTree(in repo: Repository) throws -> Repository {
        try repo.write("committed\n", "notes")
        try repo.git("add", "notes")
        try repo.git("commit", "-m", "base")
        let linked = repo.folder.appendingPathComponent("linked tree")
        try repo.git("worktree", "add", "-b", "task", linked.path)
        return Repository(folder: repo.folder, root: linked)
    }

    private func removeTree(in repo: Repository) async throws {
        let panel = try await WorkspaceGitOperations(
            snapshot: WorkspaceGitChanges.snapshot(in: repo.root),
            identity: WorkspaceCheckoutIdentity(repo.root)
        )
        let branches = try await panel.branches()
        let task = try #require(branches.first { $0.id == "task" })
        try await panel.perform(.remove(task))
    }

    @Test(arguments: ["switch", "detach", "commit", "target"])
    func checkoutChangesDuringRemovalScanAreRejected(change: String) async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let tree = try linkedTree(in: repo)
        try tree.git("switch", "-c", "unmerged")
        try tree.git("commit", "--allow-empty", "-m", "other work")
        try tree.git("switch", "task")
        let panel = try await WorkspaceGitOperations(
            snapshot: WorkspaceGitChanges.snapshot(in: repo.root), identity: WorkspaceCheckoutIdentity(repo.root)
        )
        let branches = try await panel.branches()
        let branch = try #require(branches.first { $0.id == "task" })
        let original = try WorkspaceCheckoutIdentity(tree.root)
        var scanned = false
        await #expect(throws: WorkspaceGitError.self) {
            try await panel.removalIdentity(branch, confirming: true) { _ in
                switch change {
                case "switch": try tree.git("switch", "unmerged")
                case "detach": try tree.git("switch", "--detach", "HEAD")
                case "commit": try tree.git("commit", "--allow-empty", "-m", "new tip")
                default: try repo.git("switch", "-c", "different-target")
                }
                scanned = true
                return false
            }
        }
        #expect(scanned)
        #expect(try WorkspaceCheckoutIdentity(tree.root) == original)
    }

    @Test(arguments: ["--assume-unchanged", "--skip-worktree"])
    func hiddenChangesSurviveRemovalAttempt(flag: String) async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let tree = try linkedTree(in: repo)
        try tree.git("update-index", flag, "--", "notes")
        try tree.write("only on disk\n", "notes")
        let status = try await WorkspaceGit.preview(
            in: tree.root, WorkspaceGit.previewCheckout + [
                "status", "--porcelain", "-z", "--untracked-files=all", "--ignored", "--ignore-submodules=none",
            ], maxBytes: 4096
        )
        try #require(status.isEmpty)
        await #expect(throws: WorkspaceGitError.self) { try await removeTree(in: repo) }
        let notes = try String(contentsOf: tree.root.appendingPathComponent("notes"), encoding: .utf8)
        #expect(notes == "only on disk\n")
    }

    @Test func checkingForChangesDoesNotInvokeCleanFilters() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let tree = try linkedTree(in: repo)
        try repo.git("config", "filter.forbidden.clean", "touch ran; cat")
        try repo.write("notes filter=forbidden\n", ".git/info/attributes")
        try tree.write("different\n", "notes") // Same size, so status may invoke the clean filter.

        await #expect(throws: WorkspaceGitError.self) { try await removeTree(in: repo) }
        #expect(!FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("ran").path))
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent("ran").path))
        #expect(FileManager.default.fileExists(atPath: tree.root.path))
    }

    @Test func removalIndexUsesByteRecordsAndRejectsUnknownFlags() {
        let regular = Data("H file\nS another name\t".utf8) + Data([0xff, 0])
        #expect(WorkspaceGitOperations.hasOnlyVisibleIndexEntries(regular))
        #expect(WorkspaceGitOperations.hasOnlyVisibleIndexEntries(Data()))
        for suffix in ["h file\0", "S file\0", "s file\0", "? file\0", "H \0", "H incomplete", "\0"] {
            #expect(!WorkspaceGitOperations.hasOnlyVisibleIndexEntries(regular + Data(suffix.utf8)))
        }
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate }, arguments: [true, false])
    func openSessionUnderSymlinkProtectsWorktree(little: Bool) async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let tree = try linkedTree(in: repo)
        let alias = repo.folder.appendingPathComponent("shortcut")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: tree.root)
        try FileManager.default.createDirectory(at: tree.root.appendingPathComponent("child"), withIntermediateDirectories: false)

        let ghostty = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(ghostty.app)
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null" // Placeholder surface without a child shell.
        let surface = Ghostty.SurfaceView(handle, baseConfig: config)
        try #require(surface.surface == nil)
        surface.pwd = alias.appendingPathComponent("child").path
        let controller: BaseTerminalController = little
            ? LittleTerminalController(ghostty)
            : TerminalController(ghostty, withSurfaceTree: .init())
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.window = window
        defer { controller.window = nil; window.close() }
        controller.surfaceTree = SplitTree(view: surface)
        try #require(NSApp.windows.contains(window) && window.windowController === controller)

        await #expect(throws: WorkspaceGitError.self) { try await removeTree(in: repo) }
        #expect(FileManager.default.fileExists(atPath: tree.root.path))
        surface.pwd = repo.root.path
        try await removeTree(in: repo)
        #expect(!FileManager.default.fileExists(atPath: tree.root.path))
    }
}
