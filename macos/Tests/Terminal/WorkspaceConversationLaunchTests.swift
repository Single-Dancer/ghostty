import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceConversationLaunchTests {
    private func withProject(_ body: (WorkspaceCatalog, WorkspaceProject, URL, UserDefaults) throws -> Void) throws {
        let files = FileManager.default
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let parent = files.temporaryDirectory.appendingPathComponent(suite)
        let root = parent.appendingPathComponent("app")
        let other = parent.appendingPathComponent("other")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: parent) }
        try files.createDirectory(at: other, withIntermediateDirectories: true)
        try body(catalog, catalog.add(root), other, defaults)
    }

    @Test func replacedProjectRootRequiresExplicitRelocation() throws {
        try withProject { catalog, project, other, _ in
            let files = FileManager.default
            let item = WorkspaceConversation(
                tool: .codex, sessionID: UUID(), name: nil, subdirectory: "child", updated: Date()
            )
            for root in [project.directory, other] {
                try files.createDirectory(at: root.appendingPathComponent("child"), withIntermediateDirectories: false)
            }
            let directory = try item.directory(in: project)
            try files.moveItem(at: project.directory, to: other.appendingPathComponent("old"))
            try files.createSymbolicLink(at: project.directory, withDestinationURL: other)
            #expect(throws: WorkspaceLaunchError.directoryChanged) { try item.directory(in: project) }
            #expect(throws: WorkspaceLaunchError.directoryChanged) { try project.sessionDirectory(nil) }
            try catalog.relocate(project.id, to: other)
            let updated = try #require(catalog.projects.first)
            #expect(try item.directory(in: updated).path == other.appendingPathComponent("child").path)
            #expect(throws: WorkspaceLaunchError.directoryChanged) {
                try project.sessionDirectory(directory, in: catalog)
            }
        }
    }

    @Test func newSessionAndNativeRetryCheckTheSameConfirmedDirectory() throws {
        try withProject { catalog, project, other, _ in
            var config = Ghostty.SurfaceConfiguration()
            config.workspaceSession.projectID = project.id
            config.workspaceAgent = .claude
            config.workspaceProjectDirectory = project.directory
            config.workingDirectory = other.path
            #expect(throws: WorkspaceLaunchError.outsideProject) {
                try config.prepareWorkspaceDirectory(in: catalog)
            }
            let child = project.directory.appendingPathComponent("private")
            let files = FileManager.default
            try files.createDirectory(at: child, withIntermediateDirectories: false)
            try files.setAttributes([.posixPermissions: 0o100], ofItemAtPath: child.path)
            defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path) }
            config.workingDirectory = child.path
            #expect(throws: WorkspaceCatalog.DirectoryError.unavailable) { try project.sessionDirectory(child) }
            #expect(throws: WorkspaceCatalog.DirectoryError.unavailable) {
                try config.prepareWorkspaceDirectory(in: catalog)
            }
            config.workingDirectory = project.directory.path
            try config.prepareWorkspaceDirectory(in: catalog)
            try catalog.relocate(project.id, to: other)
            #expect(throws: WorkspaceLaunchError.directoryChanged) { try project.sessionDirectory(nil, in: catalog) }
            #expect(throws: WorkspaceLaunchError.directoryChanged) { try config.prepareWorkspaceDirectory(in: catalog) }
            #expect(throws: WorkspaceLaunchError.outsideProject) {
                try config.prepareWorkspaceDirectory(in: catalog, selection: project.directory)
            }
            var confirmed = config
            try confirmed.prepareWorkspaceDirectory(in: catalog, selection: other)
            #expect(confirmed.workspaceProjectDirectory?.path == other.path)
            #expect(confirmed.workingDirectory == other.path)
            config.workspaceAgent = nil
            try config.prepareWorkspaceDirectory(in: catalog)
            #expect(config.workingDirectory == project.directory.path)
        }
    }

    @Test func renamedHistoryStaysWithTheLaunchProjectAfterMovingAndRestarting() throws {
        try withProject { catalog, project, other, defaults in
            let childDirectory = project.directory.appendingPathComponent("child", isDirectory: true)
            try FileManager.default.createDirectory(at: childDirectory, withIntermediateDirectories: false)
            let child = try catalog.add(childDirectory)
            let sibling = try catalog.add(other)
            let id = UUID()
            catalog.recordConversation(id, tool: .codex, title: "旧名称", projectID: child.id, directory: child.directory)
            catalog.recordConversation(id, tool: .claude, title: nil, projectID: sibling.id, directory: other)
            catalog.recordConversation(id, tool: .codex, title: nil, projectID: project.id, directory: child.directory)
            let updated = try #require(catalog.projects.first?.conversations?.first?.updated)
            catalog.renameConversation(id, tool: .codex, projectID: project.id, to: "手动名称")
            catalog.renameConversation(UUID(), tool: .codex, projectID: sibling.id, to: "未验证")
            let restored = WorkspaceCatalog(defaults: defaults)
            let recent = try #require(restored.projects.first?.conversations)
            #expect(recent.count == 1)
            #expect(recent.first?.name == "手动名称")
            #expect(recent.first?.subdirectory == "child")
            #expect(recent.first?.updated == updated)
            #expect(restored.projects[1].conversations?.isEmpty == true)
            #expect(restored.projects[2].conversations?.map(\.tool) == [.claude])
            restored.renameConversation(id, tool: .codex, projectID: project.id, to: nil)
            #expect(restored.projects.first?.conversations?.first?.name == nil)
        }
    }

    @Test func runningConversationKeepsItsRelativePathAfterProjectRelocation() throws {
        try withProject { catalog, project, other, _ in
            try catalog.relocate(project.id, to: other)
            catalog.recordConversation(
                UUID(), tool: .codex, title: nil, projectID: project.id,
                directory: project.directory.appendingPathComponent("child"), projectDirectory: project.directory
            )
            #expect(catalog.projects.first?.conversations?.first?.subdirectory == "child")
        }
    }
}
