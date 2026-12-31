import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspacePersistentTests {
    private func reference() -> WorkspacePersistentSession {
        WorkspacePersistentSession(id: UUID(), user: geteuid(), server: 42, started: 100, number: 7, created: 111)
    }

    @Test func innerPasswordModeHidesPreviewWhileRawApplicationsStayVisible() {
        #expect(!WorkspacePersistentTTY.canPreview(flags: UInt(ICANON)))
        #expect(WorkspacePersistentTTY.canPreview(flags: UInt(ICANON | ECHO)))
        #expect(WorkspacePersistentTTY.canPreview(flags: 0))
    }

    @Test func persistentMetadataFollowsUserEdits() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = WorkspacePersistentRecord(
            session: reference(), projectID: UUID(), groupID: UUID(),
            directory: FileManager.default.temporaryDirectory, worktree: nil, title: "Build"
        )
        defaults.set(try PropertyListEncoder().encode([original]), forKey: "TerminalWorkspacePersistentSessions")
        let store = WorkspacePersistentStore(defaults: defaults)
        let session = original.session
        let project = original.projectID
        let replacement = WorkspacePersistentSession(
            id: session.id, user: geteuid(), server: 43, started: 100, number: 7, created: 111
        )
        store.updateMetadata(for: replacement, in: project) { $0.title = "Wrong server" }
        store.updateMetadata(for: session, in: UUID()) { $0.groupID = nil }
        #expect(store.records == [original])

        var expected = original
        expected.groupID = UUID()
        expected.title = "Tests"
        store.updateMetadata(for: session, in: project) { $0.groupID = expected.groupID }
        store.updateMetadata(for: session, in: project) { $0.title = expected.title }
        #expect(WorkspacePersistentStore(defaults: defaults).records == [expected])
        store.updateMetadata(for: session, in: project) { $0.title = nil }
        store.updateMetadata(for: session, in: project) { $0.groupID = nil }
        expected.title = nil
        expected.groupID = nil
        #expect(WorkspacePersistentStore(defaults: defaults).records == [expected])
    }

    @Test func unavailableToolDoesNotAffectRegularShells() throws {
        #expect(throws: WorkspacePersistentError.missing) {
            try WorkspacePersistentTool(environment: ["PATH": ".:relative"], additionalPaths: [])
        }
        let config = Ghostty.SurfaceConfiguration()
        #expect(config.command == nil)
        #expect(config.workspacePersistent == nil)
        #expect(!config.connectPersistent)
    }

    @Test func sessionIdentityRequiresUserServerAndSession() throws {
        let original = reference()
        #expect(try WorkspacePersistentSession.parse(original.identity, for: original.id) == original)
        #expect(throws: WorkspacePersistentError.changed) {
            try WorkspacePersistentSession.parse(original.identity, for: UUID())
        }
        for value in [
            "invalid", original.identity + ":suffix",
            original.identity.replacingOccurrences(of: "$7", with: "7"),
            original.identity.replacingOccurrences(of: "\(geteuid()):42:", with: "\(geteuid() + 1):42:")
        ] {
            #expect(throws: WorkspacePersistentError.changed) {
                try WorkspacePersistentSession.parse(value, for: original.id)
            }
        }
        for value in [
            original.identity.replacingOccurrences(of: "$7", with: "$8"),
            original.identity.replacingOccurrences(of: ":42:", with: ":43:"),
            original.identity.replacingOccurrences(of: ":100:", with: ":101:")
        ] {
            #expect(try WorkspacePersistentSession.parse(value, for: original.id) != original)
        }
    }

    @Test func connectionAndTerminationCannotCreateOrTakeOver() {
        let session = reference()
        let arguments = session.guardedArguments(ending: false)
        #expect(arguments.first == "-N")
        #expect(arguments.contains { $0.contains(session.identity + ":0:0") })
        #expect(arguments.contains { $0.hasPrefix("attach-session -E -t =") })
        #expect(!arguments.contains { $0.contains("new-session") || $0.contains(" -d ") || $0.contains("kill-") })
        let end = session.guardedArguments(ending: true)
        #expect(end.contains { $0.contains(session.identity) })
        #expect(end.contains { $0.hasPrefix("kill-session -t =") })
        #expect(!end.contains { $0.contains("kill-server") })
    }

    @Test func oldSnapshotsStayOrdinaryAndPersistentPanesOnlyRecoverReferences() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        var pane = WorkspaceSnapshot.Pane(id: UUID(), title: nil, directory: directory,
                                          session: .init(), checkout: nil, agent: nil)
        let ordinary = try JSONDecoder().decode(WorkspaceSnapshot.Pane.self, from: JSONEncoder().encode(pane))
        #expect(ordinary.persistent == nil)
        pane.persistent = reference()
        let saved = try JSONEncoder().encode(pane)
        let restored = try JSONDecoder().decode(WorkspaceSnapshot.Pane.self, from: saved)
        let config = try restored.configuration(resuming: false, in: [])
        #expect(config.initialInput == "")
        #expect(config.command == nil)
        #expect(config.workspaceAgent == nil)
        #expect(config.workspacePersistent == pane.persistent)
        #expect(throws: WorkspaceSnapshotError.invalid) {
            try restored.configuration(resuming: true, in: [])
        }
        var duplicate = WorkspaceSnapshot.Pane(id: UUID(), title: nil, directory: directory,
                                               session: .init(), checkout: nil, agent: nil)
        duplicate.persistent = pane.persistent
        let snapshot = WorkspaceSnapshot(
            id: UUID(), name: "Duplicate", created: Date(), selectedTab: 0, tabs: [
                .init(title: nil, color: .none, root: .split(.horizontal, 0.5, .pane(pane), .pane(duplicate)),
                      focused: pane.id, zoomed: nil)
            ], projects: [], repositories: [:]
        )
        #expect(throws: WorkspaceSnapshotError.invalid) { try snapshot.validate() }
    }
}
