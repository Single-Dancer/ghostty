import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceServiceDispatchTests {
    @Test func aShellCheckoutFromAnotherWindowSurvivesPreviewButNotRegistrationReplacement() async throws {
        let fixture = try WorkspaceDependencyBatchTests.Fixture()
        defer { fixture.cleanUp() }
        let project = fixture.dispatch.project
        let directory = fixture.repo.folder.appendingPathComponent("shell", isDirectory: true)
        try fixture.repo.git("worktree", "add", "-b", "shell", directory.path)
        let identity = try WorkspaceCheckoutIdentity(directory)
        let tree = WorkspaceWorktree(directory: directory, gitDirectory: identity.gitDirectory, identity: identity)
        let sidebar = TerminalSidebarModel()
        #expect(sidebar.dispatchTrees(in: project).isEmpty)
        let targets = sidebar.dispatchTrees(in: project, including: tree)
        #expect(targets == [tree])
        let root = try WorkspaceFilesRoot(directory)
        let draft = WorkspaceTaskDraft(instruction: "review selected text", checkout: directory, workingDirectory: root)
        let dispatch = try WorkspaceDispatch(
            project: project, groupID: nil, trees: targets, drafts: [draft], context: ""
        )
        try dispatch.check(in: fixture.catalog)
        #expect(dispatch.recipients.first?.tree == tree)
        #expect(dispatch.recipients.first?.root == root)
        try fixture.repo.git("worktree", "move", directory.path, fixture.repo.folder.appendingPathComponent("moved").path)
        #expect(throws: (any Error).self) { try dispatch.check(in: fixture.catalog) }
    }

    @Test func staleLogConsentRejectsDelayedDispatchWithoutOpeningAnAgentOrOfferingRetry() async throws {
        let fixture = try WorkspaceDependencyBatchTests.Fixture()
        defer { fixture.cleanUp() }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null"
        let owner = TerminalController(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        let stale = WorkspaceServices.shared.privacyGeneration &+ 1
        let dispatch = try WorkspaceDispatch(
            project: fixture.dispatch.project, groupID: nil, trees: [], drafts: [fixture.left], context: "",
            servicePrivacyGeneration: stale
        )
        let unsent = dispatch.selecting { _ in true }
        #expect(throws: WorkspaceServiceError.self) { try unsent.check(in: fixture.catalog) }
        var attempts = 0
        let queue = WorkspaceDependencyQueue(catalog: fixture.catalog, decisions: fixture.decisions) { _, _, _, _ in
            attempts += 1
            throw WorkspaceLaunchError.cannotCreateTab
        }
        await queue.start(dispatch, from: owner.sidebar) { _, _, _ in
            Issue.record("Revoked log access must not be retried")
            return false
        }
        #expect(attempts == 0)
        #expect(queue.pendingDirectories.isEmpty && queue.batches.isEmpty)
        let task = try #require(unsent.recipients.first)
        let assignment = WorkspaceAssignment(task.prompt, root: task.root, servicePrivacyGeneration: stale)
        #expect(throws: WorkspaceServiceError.self) { try assignment.takeForLaunch() }
        #expect(try assignment.takeForLaunch() == nil)
        try fixture.dispatch.check(in: fixture.catalog)
    }
}
