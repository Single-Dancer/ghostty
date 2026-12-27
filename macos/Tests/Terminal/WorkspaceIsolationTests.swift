import Foundation
import Testing
@testable import Ghostty

struct WorkspaceIsolationTests {
    @MainActor
    @Test func queuedDispatchRejectsChangesAfterProvisioning() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let preview = try await WorkspaceIsolation(dispatch: fixture.dispatch)
        let ready = try await preview.provision(fixture.dispatch, in: fixture.catalog)
        let recipient = try #require(ready.recipients.first)
        let branch = try #require(preview.branch(for: recipient))
        let repo = WorkspaceGitChangesTests.Repository(folder: fixture.repo.folder, root: recipient.root.directory)
        try await ready.validateLaunch(in: fixture.catalog)
        try repo.git("switch", "-c", "other")
        await #expect(throws: WorkspaceGitError.self) { try await ready.validateLaunch(in: fixture.catalog) }
        try repo.git("switch", branch)
        try repo.write("edits", "local")
        await #expect(throws: WorkspaceGitError.self) { try await ready.validateLaunch(in: fixture.catalog) }
        try repo.git("add", "local")
        try repo.git("commit", "-m", "changed")
        await #expect(throws: WorkspaceGitError.self) { try await ready.validateLaunch(in: fixture.catalog) }
    }

    @MainActor
    @Test func isolatedAssignmentsShareABaseButNeverAnUncommittedFile() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let preview = try await WorkspaceIsolation(dispatch: fixture.dispatch)
        let repo = fixture.repo
        try repo.git("commit", "--allow-empty", "-m", "after preview")
        try repo.write("private", "untracked")
        let result = try await preview.provision(fixture.dispatch, in: fixture.catalog)
        #expect(!result.sharesDirectory)
        #expect(result.recipients.map(\.prompt) == fixture.dispatch.recipients.map(\.prompt))
        #expect(result.bases.count == 2)
        for task in result.recipients {
            let tree = try #require(task.tree)
            let branch = try #require(preview.branch(for: task))
            #expect(tree.directory == preview.repository.destination(for: branch))
            #expect(try result.bases[task.root]?.get().commit == preview.repository.commit)
            #expect(!FileManager.default.fileExists(atPath: tree.directory.appendingPathComponent("untracked").path))
        }
        #expect(try String(contentsOf: repo.root.appendingPathComponent("untracked"), encoding: .utf8) == "private")
    }

    @MainActor
    @Test func partialCreationRetriesOnlyMissingTreesAndRefusesChangedOnes() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let dispatch = fixture.dispatch
        let preview = try await WorkspaceIsolation(dispatch: dispatch)
        let second = try #require(preview.branch(for: dispatch.recipients[1]))
        let collision = preview.repository.destination(for: second)
        try "existing".write(to: collision, atomically: true, encoding: .utf8)
        await #expect(throws: WorkspaceGitError.self) { try await preview.provision(dispatch, in: fixture.catalog) }
        let first = try #require(preview.created[dispatch.recipients[0].id])
        #expect(preview.created.count == 1)
        #expect(try String(contentsOf: collision, encoding: .utf8) == "existing")
        try FileManager.default.moveItem(at: collision, to: fixture.repo.folder.appendingPathComponent("preserved"))
        let edited = first.directory.appendingPathComponent("local")
        try "edits".write(to: edited, atomically: true, encoding: .utf8)
        await #expect(throws: WorkspaceGitError.self) { try await preview.provision(dispatch, in: fixture.catalog) }
        try FileManager.default.moveItem(at: edited, to: fixture.repo.folder.appendingPathComponent("edits"))
        let ready = try await preview.provision(dispatch, in: fixture.catalog)
        #expect(ready.recipients.first?.tree == first)
        #expect(ready.recipients.count == 2)
    }

    @MainActor
    @Test func removedProjectCannotCreateBranches() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let preview = try await WorkspaceIsolation(dispatch: fixture.dispatch)
        fixture.catalog.remove(fixture.dispatch.project.id)
        await #expect(throws: (any Error).self) {
            try await preview.provision(fixture.dispatch, in: fixture.catalog)
        }
        #expect(preview.created.isEmpty)
    }

    @MainActor
    private struct Fixture {
        let repo: WorkspaceGitChangesTests.Repository
        let catalog: WorkspaceCatalog
        let dispatch: WorkspaceDispatch
        let suite = UUID().uuidString

        init() throws {
            repo = try WorkspaceGitChangesTests.Repository()
            try repo.git("commit", "--allow-empty", "-m", "base")
            let defaults = try #require(UserDefaults(suiteName: suite))
            catalog = WorkspaceCatalog(defaults: defaults)
            dispatch = try WorkspaceDispatch(
                project: catalog.add(repo.root), groupID: nil, trees: [],
                drafts: [.init(instruction: "first"), .init(tool: .claude, instruction: "second")], context: ""
            )
        }

        func cleanUp() {
            repo.cleanUp()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }
}
