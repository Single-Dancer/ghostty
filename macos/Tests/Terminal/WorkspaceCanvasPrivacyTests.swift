import AppKit
import Combine
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceCanvasPrivacyTests {
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func passwordProtectionRevokesAnOpenCanvasSearch() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let owner = TerminalController(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        let sidebar = owner.sidebar
        sidebar.setMode(.workspace)
        let services = WorkspaceServices()
        services.attach(sidebar)
        defer { services.detach(sidebar) }
        sidebar.openCanvas()
        let surface = try #require(owner.surfaceTree.first)
        try #require(sidebar.canvas != nil)
        // Protection spans all PTYs in this test host. A concurrent password
        // prompt can already be active when we attach. The real switcher
        // cannot open until that prompt clears.
        services.updateProtection()
        for _ in 0..<125 where services.protected {
            try await Task.sleep(for: .milliseconds(40))
            services.updateProtection()
        }
        try #require(!services.protected)
        sidebar.sessionSwitcher = sidebar.sessionSearch(in: .shared)
        try #require(sidebar.sessionSwitcher != nil)

        surface.passwordInput = true
        defer { surface.passwordInput = false }
        services.updateProtection()
        try #require(services.protected)
        #expect(sidebar.sessionSwitcher == nil)
        #expect(sidebar.canvas != nil)
    }

    @Test func typingCoalescesCatalogWritesWithoutLosingTheLatestNote() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(FileManager.default.temporaryDirectory)
        let group = try catalog.saveGroup(in: project.id, name: "Review")
        func savedNote() -> String? { WorkspaceCatalog(defaults: defaults).projects.first?.group(group)?.note }
        var serviceRefreshes = 0
        let observation = catalog.serviceChanges.sink { serviceRefreshes += 1 }
        defer { observation.cancel() }
        catalog.setCanvasNote("", for: group)
        let original = savedNote()
        #expect(original == "")
        let item = try #require(catalog.projects.first?.group(group))
        let draft = WorkspaceCanvasNoteDraft(group: item, catalog: catalog)
        for text in ["a", "ab", "abc"] { draft.edit(text) }
        #expect(draft.text == "abc")
        #expect(savedNote() == original)
        for _ in 0..<50 where savedNote() != "abc" {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(catalog.projects.first?.group(group)?.note == "abc")
        #expect(savedNote() == "abc")
        draft.edit("finished")
        draft.flush()
        #expect(savedNote() == "finished")
        #expect(serviceRefreshes == 0)
        catalog.rename(project.id, to: "Renamed")
        #expect(serviceRefreshes == 1)
    }
}
