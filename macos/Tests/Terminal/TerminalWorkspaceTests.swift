import AppKit
import Testing
@testable import Ghostty

@MainActor
struct TerminalWorkspaceTests {
    @Test func menuExposesModesIndependentlyOfVisibility() {
        let menu = NSMenu()
        TerminalController.installSidebarMenuItem(in: menu)
        let actions = menu.items.compactMap { $0.action.map(NSStringFromSelector) }
        #expect(actions == ["toggleTerminalSidebar:", "showLightSidebar:", "showProjectWorkspace:", "showSessionSwitcher:", "toggleWorkspaceCanvas:"])
    }

    @Test func commandSTogglesSidebar() throws {
        let menu = NSMenu()
        TerminalController.installSidebarMenuItem(in: menu)
        let toggle = try #require(menu.items.first { $0.action == #selector(TerminalController.toggleTerminalSidebar(_:)) })
        let config = try TemporaryConfig("")
        for binding in ["show_session_switcher", "ignore", "new_tab"] {
            try config.reload("keybind=clear\nkeybind=super+s=\(binding)")
            TerminalController.syncSidebarShortcut(config, in: menu)
            #expect(toggle.keyEquivalent.isEmpty)
            #expect(toggle.keyEquivalentModifierMask.isEmpty)
        }
        try config.reload("")
        TerminalController.syncSidebarShortcut(config, in: menu)
        #expect(toggle.keyEquivalent == "s")
        #expect(toggle.keyEquivalentModifierMask == .command)
    }

    @Test func sessionSwitcherShortcutTracksConfigurationChanges() throws {
        let menu = NSMenu()
        let item = try #require(TerminalController.installSidebarMenuItem(in: menu))
        let config = try TemporaryConfig("")
        let sidebar = TerminalSidebarModel()
        let manager = Ghostty.MenuShortcutManager()
        func sync() {
            manager.reset()
            manager.syncMenuShortcut(config, action: TerminalController.sessionSwitcherAction, menuItem: item)
            sidebar.syncSessionSwitcherShortcut(config)
        }
        sync()
        #expect(item.action == #selector(TerminalController.showSessionSwitcher(_:)))
        #expect(sidebar.sessionSwitcherShortcut == "⌘P")
        #expect(item.keyEquivalent == "p")
        #expect(item.keyEquivalentModifierMask == .command)
        for binding in ["clear", "super+p=unbind", "super+p=new_tab"] {
            try config.reload("keybind=\(binding)")
            sync()
            #expect(item.keyEquivalent.isEmpty)
            #expect(item.keyEquivalentModifierMask.isEmpty)
            #expect(sidebar.sessionSwitcherShortcut == nil)
        }
        try config.reload("keybind=clear\nkeybind=super+shift+j=show_session_switcher")
        sync()
        #expect(item.keyEquivalent == "j")
        #expect(item.keyEquivalentModifierMask == [.command, .shift])
        #expect(sidebar.sessionSwitcherShortcut == "⇧⌘J")
        try config.reload("")
        sync()
        #expect(item.keyEquivalent == "p")
        #expect(item.keyEquivalentModifierMask == .command)
    }

    @Test func restoringAHiddenWorkspaceKeepsItsMode() throws {
        typealias State = TerminalRestorableState.InternalState<MockView>
        let (tree, _, right) = try SplitTreeTests.makeHorizontalSplit()
        let original = State(
            focusedSurface: right.id.uuidString,
            surfaceTree: tree,
            effectiveFullscreenMode: nil,
            tabColor: nil,
            titleOverride: nil,
            sidebarVisible: false
        )
        let data = try JSONEncoder().encode(original)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["sidebarMode"] = "workspace"
        let decoded = try JSONDecoder().decode(State.self, from: JSONSerialization.data(withJSONObject: fields))
        let encoded = try JSONEncoder().encode(decoded)
        let restored = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(restored["sidebarMode"] as? String == "workspace")
        #expect(decoded.sidebarVisible == false)
        #expect(decoded.focusedSurface == right.id.uuidString)
    }

    @Test func hidingAndShowingDoesNotChangeModeOrOtherWindows() {
        let sidebar = TerminalSidebarModel()
        let other = TerminalSidebarModel()
        sidebar.setMode(.workspace)
        let width = sidebar.layoutWidth
        #expect(width > other.layoutWidth)
        sidebar.setVisible(false)
        #expect(sidebar.layoutWidth == 0)
        sidebar.setVisible(true)
        #expect(sidebar.layoutWidth == width)
        #expect(other.mode == .light)
    }

    @Test func projectCatalogPersistsOrderNamesAndDisclosure() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(defaults.object(forKey: "TerminalWorkspaceProjects") == nil)
        let catalog = WorkspaceCatalog(defaults: defaults)
        #expect(catalog.storageError == nil)
        let first = try catalog.add(URL(fileURLWithPath: "/tmp"))
        let duplicate = try catalog.add(URL(fileURLWithPath: "/private/tmp/./"))
        #expect(first.id == duplicate.id)
        let second = try catalog.add(URL(fileURLWithPath: "/Users"))
        catalog.rename(first.id, to: "  临时项目  ")
        catalog.setCollapsed(true, for: first.id)
        catalog.move(second.id, by: -1)
        let restored = WorkspaceCatalog(defaults: defaults)
        #expect(restored.projects.map(\.id) == [second.id, first.id])
        #expect(restored.projects.last?.name == "临时项目")
        #expect(restored.projects.last?.isCollapsed == true)
        restored.remove(first.id)
        #expect(WorkspaceCatalog(defaults: defaults).projects == [second])
    }

    @Test func unavailableOrDuplicateDestinationNeverRedirectsASession() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let first = try catalog.add(URL(fileURLWithPath: "/tmp"))
        let second = try catalog.add(URL(fileURLWithPath: "/Users"))
        let missing = first.directory.appendingPathComponent(UUID().uuidString)
        #expect(throws: WorkspaceCatalog.DirectoryError.unavailable) { try catalog.add(missing) }
        #expect(throws: WorkspaceCatalog.DirectoryError.unavailable) { try catalog.add(URL(fileURLWithPath: "/bin/sh")) }
        #expect(throws: WorkspaceCatalog.DirectoryError.duplicate) { try catalog.relocate(first.id, to: second.directory) }
        #expect(catalog.projects == [first, second])
        try catalog.relocate(first.id, to: URL(fileURLWithPath: "/Applications"))
        #expect(catalog.projects.first?.id == first.id)
        #expect(catalog.projects.first?.directory.path == "/Applications")
    }

    @Test func splitMetadataRoundTripsWithoutTerminalOutput() throws {
        let session = WorkspaceSession(projectID: UUID(), order: 1, lastFocused: Date(timeIntervalSince1970: 42))
        let data = try JSONEncoder().encode(session)
        #expect(try JSONDecoder().decode(WorkspaceSession.self, from: data) == session)
        #expect(try JSONDecoder().decode(WorkspaceSession.self, from: Data("{}".utf8)) == WorkspaceSession())
    }

    @Test func nativePositionsDistinguishSameDirectorySessions() {
        let left = WorkspaceLocation(tab: 1, split: 1)
        let right = WorkspaceLocation(tab: 1, split: 2)
        let another = WorkspaceLocation(tab: 2, split: nil)
        #expect(left.detail(directory: "demo", project: "demo", title: "搜索") == localized("Tab \(1) · Split \(1)"))
        #expect(right.detail(directory: "demo", project: "demo", title: "搜索") == localized("Tab \(1) · Split \(2)"))
        #expect(another.detail(directory: "demo", project: nil, title: "demo") == localized("Tab \(2)"))
        #expect(another.detail(directory: "site", project: "demo", title: "搜索") == "site · " + localized("Tab \(2)"))
    }

    @Test func glassShellLabelsOnlyShowPositionsForDuplicatesWithinAProject() {
        let project = UUID()
        let shell = WorkspaceShellLabel(projectID: project, title: "zsh", directory: "demo")
        let renamed = WorkspaceShellLabel(projectID: project, title: "server", directory: "demo")
        let moved = WorkspaceShellLabel(projectID: project, title: "zsh", directory: "src")
        let other = WorkspaceShellLabel(projectID: UUID(), title: "zsh", directory: "demo")
        let first = WorkspaceLocation(tab: 1, split: nil)
        let second = WorkspaceLocation(tab: 4, split: nil)
        var counts = [shell: 1, renamed: 1, moved: 1, other: 1]
        let unique = WorkspaceShellLabelCounts.duplicates(in: counts)
        #expect(unique.isEmpty)
        #expect(shell.detail(at: first, project: "demo", duplicates: unique) == "demo")

        // A second task group contributes another visible shell to the same project.
        WorkspaceShellLabelCounts.reduce(value: &counts) { [shell: 1] }
        let repeated = WorkspaceShellLabelCounts.duplicates(in: counts)
        #expect(repeated == [shell])
        #expect(shell.detail(at: first, project: "demo", duplicates: repeated) == localized("Tab \(1)"))
        #expect(shell.detail(at: second, project: "demo", duplicates: repeated) == localized("Tab \(4)"))
        #expect(shell.detail(at: second, project: "app", duplicates: repeated) == "demo · " + localized("Tab \(4)"))
        #expect(other.detail(at: second, project: "demo", duplicates: repeated) == "demo")
    }

    @Test func unreadableCatalogIsNeverOverwritten() throws {
        try checkCatalogIsPreserved(Data("broken".utf8))
    }

    @Test func nonDataCatalogIsNeverOverwritten() throws {
        try checkCatalogIsPreserved(["legacy-project"])
    }

    @Test func duplicateProjectIDsAreRejectedWithoutOverwritingCatalog() throws {
        let id = UUID()
        let projects = [
            WorkspaceProject(id: id, directory: URL(fileURLWithPath: "/tmp"), name: "First"),
            WorkspaceProject(id: id, directory: URL(fileURLWithPath: "/Users"), name: "Second")
        ]
        try checkCatalogIsPreserved(PropertyListEncoder().encode(projects))
    }

    private func checkCatalogIsPreserved<Value: Equatable>(_ original: Value) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(original, forKey: "TerminalWorkspaceProjects")
        let catalog = WorkspaceCatalog(defaults: defaults)
        #expect(catalog.storageError != nil)
        #expect(throws: WorkspaceCatalog.DirectoryError.storageUnavailable) {
            try catalog.add(URL(fileURLWithPath: "/Users"))
        }
        #expect(catalog.projects.isEmpty)
        catalog.remove(UUID())
        #expect(defaults.object(forKey: "TerminalWorkspaceProjects") as? Value == original)
    }
}
