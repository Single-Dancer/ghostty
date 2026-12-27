import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceTemplateTests {
    @MainActor
    private struct Fixture {
        let files: WorkspaceFilesFixture
        let project: WorkspaceProject
        let catalog: WorkspaceCatalog
        let store: WorkspaceTemplateStore
        let commands: WorkspaceCommandsStore
        let service = WorkspaceCommand(name: "Server", text: "printf rendered", kind: .start)
        let defaults: UserDefaults
        private let suite = UUID().uuidString

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            files = try WorkspaceFilesFixture()
            catalog = WorkspaceCatalog(defaults: defaults)
            project = try catalog.add(files.root.directory)
            store = WorkspaceTemplateStore(defaults: defaults)
            commands = WorkspaceCommandsStore(defaults: defaults)
            try commands.change(projectID: project.id, from: nil, to: service)
        }

        func template(snapshot: WorkspaceSnapshot? = nil) throws -> WorkspaceTemplate {
            var draft = WorkspaceTemplateDraft(project: project, snapshot: snapshot)
            draft.name = "  Develop  "
            draft.services = [service.id]
            return try WorkspaceTemplate(draft: draft, project: project, catalog: catalog)
        }

        func preview() async throws -> WorkspaceTemplatePreview {
            let saved = try template()
            try store.insert(saved)
            return try await WorkspaceTemplatePreview(template: saved, store: store, catalog: catalog, commands: commands)
        }

        func cleanUp() {
            commands.runs.forEach { $0.stop(immediately: true) }
            defaults.removePersistentDomain(forName: suite)
            files.cleanUp()
        }
    }

    @Test func savedDirectoryIdentitiesUseTheVolumeUUIDAcrossMounts() throws {
        struct Identities: Decodable {
            let projectIdentity: String
            let paneIdentities: [UUID: String]
        }

        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let project = fixture.project
        let subdirectory = project.directory.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
        let pane = WorkspaceSnapshot.Pane(id: UUID(), title: nil, directory: subdirectory,
                                          session: .init(projectID: project.id), checkout: nil, agent: nil)
        let snapshot = WorkspaceSnapshot(id: UUID(), name: "Layout", created: Date(), selectedTab: 0, tabs: [
            .init(title: nil, color: .none, root: .pane(pane), focused: pane.id, zoomed: nil),
        ], projects: [], repositories: [:])
        let template = try fixture.template(snapshot: snapshot)
        let data = try PropertyListEncoder().encode(template)
        let saved = try PropertyListDecoder().decode(Identities.self, from: data)
        let volume = try #require(try project.directory.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        #expect(saved.projectIdentity.hasPrefix(volume + ":"))
        let child = try #require(saved.paneIdentities[pane.id])
        #expect(child.hasPrefix(volume + ":"))
        #expect(child != saved.projectIdentity)
        let restored = try PropertyListDecoder().decode(WorkspaceTemplate.self, from: data)
        #expect(try restored.checkedRoot(in: fixture.catalog) == fixture.files.root)

        // Hold the inode and birth time constant to isolate the volume check.
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        var fields = try #require(plist as? [String: Any])
        fields["projectIdentity"] = saved.projectIdentity.replacingOccurrences(of: volume, with: UUID().uuidString)
        let changed = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        let foreign = try PropertyListDecoder().decode(WorkspaceTemplate.self, from: changed)
        #expect(throws: WorkspaceLaunchError.directoryChanged) { try foreign.checkedRoot(in: fixture.catalog) }
    }

    @Test func existingTemplatesRequireTheExactLegacyIdentity() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let template = try fixture.template()
        let data = try PropertyListEncoder().encode(template)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        var fields = try #require(plist as? [String: Any])
        let pane = try #require(template.layout.panes.first)
        let legacy = fixture.files.root.statIdentity
        fields["projectIdentity"] = legacy
        fields["paneIdentities"] = [pane.id.uuidString, legacy]
        let encoded = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        let restored = try PropertyListDecoder().decode(WorkspaceTemplate.self, from: encoded)
        #expect(try restored.checkedRoot(in: fixture.catalog) == fixture.files.root)
        try FileManager.default.moveItem(at: fixture.project.directory, to: fixture.files.base.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: fixture.project.directory, withIntermediateDirectories: false)
        #expect(throws: WorkspaceLaunchError.directoryChanged) { try restored.checkedRoot(in: fixture.catalog) }
    }

    @Test func savedLayoutDropsUnrelatedPanesAndOnlyOpensFreshAgents() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let project = fixture.project
        let conversation = UUID()
        let first = WorkspaceSnapshot.Pane(
            id: UUID(), title: "Reviewer", directory: project.directory, session: .init(projectID: project.id),
            checkout: nil, agent: .init(tool: .claude, projectID: project.id, groupID: nil, sessionID: conversation)
        )
        let second = WorkspaceSnapshot.Pane(id: UUID(), title: nil, directory: project.directory,
                                            session: .init(projectID: project.id), checkout: nil, agent: nil)
        let outside = WorkspaceSnapshot.Pane(id: UUID(), title: "Other project", directory: fixture.files.base,
                                             session: .init(projectID: UUID()), checkout: nil, agent: nil)
        let unassigned = WorkspaceSnapshot.Pane(id: UUID(), title: nil, directory: fixture.files.base,
                                                session: .init(), checkout: nil, agent: nil)
        let root = WorkspaceSnapshot.Node.split(.vertical, 0.38, .pane(first),
                                               .split(.horizontal, 0.6, .pane(second), .pane(outside)))
        let snapshot = WorkspaceSnapshot(id: UUID(), name: "Work", created: Date(), selectedTab: 0, tabs: [
            .init(title: nil, color: .none, root: .pane(unassigned), focused: unassigned.id, zoomed: nil),
            .init(title: "Other project", color: .blue, root: root, focused: outside.id, zoomed: nil),
        ], projects: [], repositories: [:])
        let saved = try fixture.template(snapshot: snapshot)
        try fixture.store.insert(saved)
        let restored = WorkspaceTemplateStore(defaults: fixture.defaults)
        let template = try #require(restored.templates.first)
        #expect(template.name == "Develop")
        #expect(template.layout.panes.map(\.id) == [first.id, second.id])
        let tab = try #require(template.layout.tabs.first)
        #expect(tab.focused == first.id)
        #expect(tab.title == nil)
        guard case .split(.vertical, 0.38, .pane, .pane) = tab.root else {
            Issue.record("The project split was lost")
            return
        }
        let encoded = try #require(String(data: JSONEncoder().encode(template), encoding: .utf8))
        #expect(!encoded.contains(conversation.uuidString))
        #expect(!encoded.contains("Other project"))
        #expect(!encoded.contains(fixture.service.text))
        let configs = try template.configurations(in: fixture.catalog)
        let agent = try #require(configs[first.id])
        #expect(agent.workspaceAgent == .claude)
        #expect(agent.workspaceResumeID == nil)
        #expect(agent.workspaceAssignment == nil)
        #expect(agent.initialInput == "")
        #expect(agent.command?.contains(fixture.files.root.statIdentity) == true)
        #expect(configs[second.id]?.command == nil)
        #expect(throws: WorkspaceTemplateError.self) { try restored.insert(fixture.template()) }
        try restored.remove(template.id)
        #expect(WorkspaceTemplateStore(defaults: fixture.defaults).templates.isEmpty)
    }

    @Test func previewLaunchesNothingUntilConfirmedAndCannotBeReplayed() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let preview = try await fixture.preview()
        #expect(preview.services == [fixture.service])
        #expect(fixture.commands.runs.isEmpty)
        var opened = 0
        let runs = try await preview.launch { configs in
            opened += 1
            #expect(configs.count == 1)
            #expect(configs.values.first?.workingDirectory == fixture.project.directory.path)
            #expect(fixture.commands.runs.isEmpty)
        }
        let run = try #require(runs.first)
        for _ in 0..<150 where run.state.active { try await Task.sleep(for: .milliseconds(20)) }
        #expect(run.output == "rendered")
        #expect(run.state == .exited(0))
        await #expect(throws: WorkspaceTemplateError.self) {
            try await preview.launch { _ in opened += 1 }
        }
        #expect(opened == 1)
        #expect(fixture.commands.runs.count == 1)
    }

    @Test func confirmationRejectsChangedCommandOrRemovedTemplateBeforeOpening() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let preview = try await fixture.preview()
        var updated = fixture.service
        updated.text = "printf changed"
        try fixture.commands.change(projectID: fixture.project.id, from: fixture.service, to: updated)
        await #expect(throws: WorkspaceCommandsError.changed) {
            try await preview.launch { _ in Issue.record("Opened despite a changed command") }
        }
        let current = try await WorkspaceTemplatePreview(template: preview.template, store: fixture.store,
                                                         catalog: fixture.catalog, commands: fixture.commands)
        #expect(current.services == [updated])
        try fixture.store.remove(preview.template.id)
        await #expect(throws: WorkspaceTemplateError.self) {
            try await current.launch { _ in Issue.record("Opened a deleted template") }
        }
        #expect(fixture.commands.runs.isEmpty)
    }

    @Test func projectReplacementCannotReceiveALaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let plan = try await fixture.preview()
        try FileManager.default.moveItem(at: fixture.project.directory, to: fixture.files.base.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: fixture.project.directory, withIntermediateDirectories: false)
        await #expect(throws: WorkspaceLaunchError.directoryChanged) {
            try await plan.launch { _ in Issue.record("Opened a replacement directory") }
        }
        #expect(fixture.commands.runs.isEmpty)
    }

    @Test func concurrentServiceStartBlocksDuplicateLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var active = fixture.service
        active.text = "exec /bin/sleep 10"
        try fixture.commands.change(projectID: fixture.project.id, from: fixture.service, to: active)
        let plan = try await fixture.preview()
        try fixture.commands.run(active, projectID: fixture.project.id, root: fixture.files.root)
        await #expect(throws: WorkspaceCommandsError.busy) {
            try await plan.launch { _ in Issue.record("Opened despite a duplicate service") }
        }
        #expect(fixture.commands.runs.count == 1)
    }

    @Test func branchChangeAfterPreviewRequiresNewConfirmation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let git = WorkspaceWorktreeTests()
        try git.git("init", "-b", "main", in: fixture.project.directory)
        try git.git("commit", "--allow-empty", "-m", "Base", in: fixture.project.directory)
        let plan = try await fixture.preview()
        try git.git("switch", "-c", "feature", in: fixture.project.directory)
        await #expect(throws: WorkspaceGitError.self) {
            try await plan.launch { _ in Issue.record("Opened a different branch") }
        }
        #expect(fixture.commands.runs.isEmpty)
    }

    @Test func partialRestoreNeverStartsServicesOrReplaysAnOpenedWindow() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let plan = try await fixture.preview()
        await #expect(throws: WorkspaceSnapshotError.partialRestore) {
            try await plan.launch { _ in throw WorkspaceSnapshotError.partialRestore }
        }
        await #expect(throws: WorkspaceTemplateError.self) {
            try await plan.launch { _ in Issue.record("Replayed an earlier launch") }
        }
        #expect(fixture.commands.runs.isEmpty)
    }

    @Test func unreadablePreferencesArePreserved() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let invalid = Data("invalid".utf8)
        fixture.defaults.set(invalid, forKey: WorkspaceTemplateStore.key)
        let store = WorkspaceTemplateStore(defaults: fixture.defaults)
        #expect(store.unreadable)
        #expect(throws: WorkspaceTemplateError.self) { try store.insert(fixture.template()) }
        #expect(throws: WorkspaceTemplateError.self) { try store.remove(UUID()) }
        #expect(fixture.defaults.data(forKey: WorkspaceTemplateStore.key) == invalid)
    }
}
