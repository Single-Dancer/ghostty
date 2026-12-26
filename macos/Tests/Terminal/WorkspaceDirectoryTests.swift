import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceDirectoryTests {
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func restoredMissingDirectoryKeepsTheSplitWithoutStartingAShell() throws {
        let id = UUID()
        let session = WorkspaceSession(projectID: UUID(), order: 2)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString).path
        let saved: [String: Any] = [
            "uuid": id.uuidString, "pwd": missing, "title": "Review",
            "workspaceSession": try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)),
        ]
        let data = try JSONSerialization.data(withJSONObject: saved)
        let first = try JSONDecoder().decode(Ghostty.SurfaceView.self, from: data)
        let second = try JSONDecoder().decode(Ghostty.SurfaceView.self, from: JSONEncoder().encode(first))
        for view in [first, second] {
            #expect(view.surface == nil)
            #expect(view.id == id)
            #expect(view.workspaceSession == session)
            #expect(view.pwd == missing)
            #expect(view.title == "Review")
        }
    }

    @Test func onlyAnAbsentPathUsesTheProjectDirectory() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(URL(fileURLWithPath: "/Users"))
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = project.id
        try config.prepareWorkspaceDirectory(in: catalog)
        #expect(config.workingDirectory == project.directory.path)
        config.workingDirectory = "/Users/Shared"
        try config.prepareWorkspaceDirectory(in: catalog)
        #expect(config.workingDirectory == "/Users/Shared")

        for path in ["relative", "/bin/sh", "/Users/\(suite)"] {
            config.workingDirectory = path
            #expect(throws: WorkspaceCatalog.DirectoryError.unavailable) {
                try config.prepareWorkspaceDirectory(in: catalog)
            }
            #expect(config.workingDirectory == path)
        }
        config.workingDirectory = nil
        catalog.remove(project.id)
        #expect(throws: WorkspaceCatalog.DirectoryError.unavailable) {
            try config.prepareWorkspaceDirectory(in: catalog)
        }
        config.workspaceSession.projectID = nil
        try config.prepareWorkspaceDirectory(in: catalog)
        #expect(config.workingDirectory == nil)
    }
}
