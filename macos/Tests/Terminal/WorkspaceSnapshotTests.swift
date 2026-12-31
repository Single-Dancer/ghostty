import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceSnapshotTests {
    private typealias Snapshot = WorkspaceSnapshot

    @MainActor
    private struct Fixture {
        let project = UUID()
        let group = WorkspaceTaskGroup(id: UUID(), name: "Review")
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let conversation = UUID()

        func pane(_ title: String) -> Snapshot.Pane {
            .init(id: UUID(), title: title, directory: directory,
                  session: .init(projectID: project, groupID: group.id, order: 1), checkout: nil,
                  agent: .init(tool: .codex, projectID: project, groupID: group.id, sessionID: conversation))
        }

        func snapshot() -> Snapshot {
            let first = pane("One")
            let second = pane("Two")
            let other = pane("Three")
            return Snapshot(
                id: UUID(), name: "Review", created: Date(), selectedTab: 1,
                tabs: [
                    .init(title: "Tools", color: .none, root: .pane(first), focused: first.id, zoomed: nil),
                    .init(title: "Code", color: .blue, root: .split(.vertical, 0.37, .pane(second), .pane(other)),
                          focused: other.id, zoomed: .init(path: [.right])),
                ],
                projects: [.init(id: project, directory: directory, name: "Saved", groups: [group])], repositories: [:]
            )
        }
    }

    @Test func saveReloadAndRemovePreserveLayoutAndAvoidNameCollisions() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceSnapshotStore(defaults: defaults)
        let fixture = Fixture()
        let snapshot = fixture.snapshot()
        try store.insert(snapshot)
        #expect(throws: WorkspaceSnapshotError.duplicate) { try store.insert(fixture.snapshot()) }
        let restored = WorkspaceSnapshotStore(defaults: defaults)
        let saved = try #require(restored.snapshots.first)
        #expect(saved.id == snapshot.id)
        #expect(saved.selectedTab == 1)
        #expect(saved.tabs.map(\.title) == ["Tools", "Code"])
        #expect(saved.tabs[1].color == .blue)
        #expect(saved.tabs[1].focused == snapshot.panes.last?.id)
        #expect(saved.tabs[1].zoomed?.path == [.right])
        #expect(saved.panes.map(\.session) == snapshot.panes.map(\.session))
        #expect(saved.panes.last?.agent?.sessionID == fixture.conversation)
        guard case .split(.vertical, 0.37, .pane(let left), .pane(let right)) = saved.tabs[1].root else {
            Issue.record("Lost split geometry")
            return
        }
        #expect(left.title == "Two")
        #expect(right.title == "Three")
        try restored.remove(saved.id)
        #expect(WorkspaceSnapshotStore(defaults: defaults).snapshots.isEmpty)
    }

    @Test func unreadableDataIsNeverOverwritten() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = Data("invalid".utf8)
        defaults.set(original, forKey: WorkspaceSnapshotStore.key)
        let store = WorkspaceSnapshotStore(defaults: defaults)
        #expect(store.unreadable)
        #expect(throws: WorkspaceSnapshotError.storageUnavailable) { try store.insert(Fixture().snapshot()) }
        #expect(throws: WorkspaceSnapshotError.storageUnavailable) { try store.remove(UUID()) }
        #expect(defaults.data(forKey: WorkspaceSnapshotStore.key) == original)
    }

    @Test func restoringMembershipNeverRevertsLiveProjectsOrDuplicatesIdentities() throws {
        let fixture = Fixture()
        let snapshot = fixture.snapshot()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        try catalog.restoreGroups(from: snapshot)
        #expect(catalog.projects.first?.group(fixture.group.id) == fixture.group)
        catalog.dissolveGroup(in: fixture.project, groupID: fixture.group.id)
        catalog.rename(fixture.project, to: "Live")
        catalog.recordConversation(UUID(), tool: .claude, title: "Other", projectID: fixture.project,
                                   directory: fixture.directory)
        try catalog.restoreGroups(from: snapshot)
        let restored = try #require(WorkspaceCatalog(defaults: defaults).projects.first)
        #expect(restored.name == "Live")
        #expect(restored.conversations?.first?.name == "Other")
        #expect(restored.groups == [fixture.group])
        catalog.dissolveGroup(in: fixture.project, groupID: fixture.group.id)
        try catalog.saveGroup(in: fixture.project, name: "Review")
        #expect(throws: WorkspaceGroupError.duplicate) { try catalog.restoreGroups(from: snapshot) }
        catalog.remove(fixture.project)
        try catalog.add(fixture.directory)
        #expect(throws: WorkspaceCatalog.DirectoryError.duplicate) { try catalog.restoreGroups(from: snapshot) }
        #expect(catalog.projects.count == 1)
    }

    @Test func resumeIsExplicitAndRepeatedConversationIDsCannotLaunchTwice() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let fixture = Fixture()
        let snapshot = fixture.snapshot()
        let ordinary = try snapshot.configurations(resuming: [], in: catalog)
        #expect(ordinary.count == 3)
        for configuration in ordinary.values {
            #expect(configuration.workingDirectory == fixture.directory.path)
            #expect(configuration.command == nil)
            #expect(configuration.initialInput == "")
            #expect(configuration.environmentVariables.isEmpty)
            #expect(configuration.workspaceAgent == nil)
        }
        let target = snapshot.panes[1].id
        let explicit = try snapshot.configurations(resuming: [target], in: catalog)
        #expect(explicit[target]?.workspaceResumeID == fixture.conversation)
        #expect(explicit[target]?.command?.contains(fixture.conversation.uuidString.lowercased()) == true)
        #expect(explicit[snapshot.panes[0].id]?.command == nil)
        #expect(throws: WorkspaceLaunchError.conversationInUse) {
            try snapshot.configurations(resuming: Set(snapshot.panes.map(\.id)), in: catalog)
        }
        #expect(catalog.projects.isEmpty)
    }

    @Test func snapshotsOnlyOfferConfirmedHistoryForTheCurrentSession() {
        let first = UUID()
        let second = UUID()
        var history = WorkspaceAgentHistory()
        history.observe(.init(.started, sessionID: first), receivedStop: false)
        #expect(history.sessionID == first)
        #expect(history.resumableID == nil)
        history.observe(.init(.submitted, sessionID: first), receivedStop: false)
        history.observe(.init(.stopped, sessionID: first), receivedStop: false)
        #expect(history.resumableID == nil)

        // A redelivered Stop can be the first event that sees the transcript.
        let stop = WorkspaceAgentEvent(.stopped, sessionID: first, hasHistory: true)
        let confirmed = history.observe(stop, receivedStop: true)
        #expect(confirmed == first)
        history.recorded(stop)
        #expect(!history.hasTurn)
        #expect(history.resumableID == first)
        history.observe(.init(.started, sessionID: second), receivedStop: false)
        #expect(history.sessionID == second)
        #expect(history.resumableID == nil)
        history.observe(.init(.submitted, sessionID: second, hasHistory: true), receivedStop: false)
        #expect(history.resumableID == second)

        var resumed = WorkspaceAgentHistory(resuming: first)
        resumed.observe(.init(.started, sessionID: first), receivedStop: false)
        #expect(resumed.resumableID == first)
        resumed.observe(.init(.started, sessionID: second), receivedStop: false)
        #expect(resumed.resumableID == nil)
    }

    @Test func directoryRedirectionDoesNotStartATerminalInAnotherFolder() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let pane = Snapshot.Pane(id: UUID(), title: nil, directory: root.appendingPathComponent("project"),
                                 session: .init(), checkout: nil, agent: nil)
        #expect(throws: (any Error).self) { try pane.configuration(resuming: false, in: []) }
        try files.createSymbolicLink(at: pane.directory, withDestinationURL: root)
        #expect(throws: WorkspaceLaunchError.directoryChanged) { try pane.configuration(resuming: false, in: []) }
    }

    @Test func gitChangesAreVisibleAndReplacingTheWorktreeBlocksRestoration() async throws {
        let git = WorkspaceWorktreeTests()
        try await git.withRepository { directory in
            let repository = try await WorkspaceRepository.inspect(directory)
            let plan = try #require(repository)
            let tree = try await plan.create(branch: "work/review", sessionDirectory: directory)
            let pane = Snapshot.Pane(id: UUID(), title: nil, directory: tree.directory,
                                     session: .init(), checkout: nil, agent: nil)
            let original = try await Snapshot.inspect([pane])
            let snapshot = Snapshot(id: UUID(), name: "Code", created: Date(), selectedTab: 0, tabs: [
                .init(title: nil, color: .none, root: .pane(pane), focused: pane.id, zoomed: nil),
            ], projects: [], repositories: original)
            #expect(try snapshot.branchChanges(comparedTo: original).isEmpty)
            try git.git("switch", "-c", "feature", in: tree.directory)
            let current = try await Snapshot.inspect([pane])
            #expect(try snapshot.branchChanges(comparedTo: current) == ["\(tree.directory.path)\nwork/review → feature"])
            try git.git("worktree", "remove", tree.directory.path, in: directory)
            _ = try await plan.create(branch: "work-review", sessionDirectory: directory)
            let replaced = try await Snapshot.inspect([pane])
            #expect(throws: WorkspaceGitError.self) { try snapshot.branchChanges(comparedTo: replaced) }
        }
    }

    @Test func aMissingOrForeignPersistentReferenceNeverBecomesAnOrdinaryLaunch() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        // Neither failure can depend on whether the test machine has tmux.
        try files.createSymbolicLink(atPath: directory.appendingPathComponent("tmux").path, withDestinationPath: "/usr/bin/false")
        let tool = try WorkspacePersistentTool(environment: ["PATH": directory.path], additionalPaths: [])
        for user in [geteuid(), geteuid() ^ 1] {
            let session = WorkspacePersistentSession(id: UUID(), user: user, server: 42, started: 7, number: 1, created: 8)
            let pane = Snapshot.Pane(id: UUID(), title: nil, directory: directory, session: .init(),
                                     checkout: nil, agent: nil, persistent: session)
            let saved = try PropertyListEncoder().encode(pane)
            let decoded = try PropertyListDecoder().decode(Snapshot.Pane.self, from: saved)
            let config = try decoded.configuration(resuming: false, in: [])
            let restored = try #require(config.workspacePersistent)
            #expect(config.connectPersistent && config.command == nil && config.initialInput == "")
            #expect(config.workspaceAgent == nil && config.workspaceResumeID == nil)
            let expected: WorkspacePersistentError = user == geteuid() ? .unavailable : .changed
            await #expect(throws: expected) { try await restored.connection(using: tool) }
        }
    }
}
