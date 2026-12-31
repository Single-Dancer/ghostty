import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspacePendingNavigationTests {
    @Test func nextSkipsCurrentBlockedSnoozedAndStaleRequestsThenWraps() {
        let first = row(), blocked = row(), current = row(), snoozed = row(until: .distantFuture), last = row()
        let rows = [first, blocked, current, snoozed, last]
        func next(_ id: UUID?, excluding: [UUID] = []) -> UUID? {
            WorkspacePendingNavigation.nextRow(in: rows, after: id) { !excluding.contains($0.id) }?.id
        }
        #expect(next(nil) == first.id)
        #expect(next(UUID()) == first.id)
        #expect(next(first.id, excluding: [blocked.id]) == current.id)
        #expect(next(current.id) == last.id)
        #expect(next(last.id) == first.id)
        #expect(next(current.id, excluding: [last.id, first.id, blocked.id]) == nil)
    }

    @Test func preferencesPersistAndConflictsPreserveThePreviousShortcut() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = WorkspacePendingSettings(defaults: defaults)
        #expect(settings.showMenuBar)
        #expect(settings.notificationsEnabled)
        #expect(!settings.globalShortcuts)
        #expect(settings.shortcut(.open).description == "⌥⌘U")
        #expect(settings.shortcut(.next).description == "⌥⌘J")
        #expect(settings.shortcut(.back).description == "⌥⌘K")
        let custom = try #require(WorkspacePendingShortcut(key: "x", modifiers: [.command, .control, .shift]))
        try #require(settings.assign(custom, to: .next))
        #expect(!settings.assign(custom, to: .open))
        settings.showMenuBar = false
        settings.notificationsEnabled = false
        settings.globalShortcuts = true
        let restored = WorkspacePendingSettings(defaults: defaults)
        #expect(!restored.showMenuBar)
        #expect(!restored.notificationsEnabled)
        #expect(restored.globalShortcuts)
        #expect(restored.shortcut(.next) == custom)
        #expect(restored.shortcut(.open).description == "⌥⌘U")
        restored.resetShortcuts()
        #expect(restored.shortcut(.next).description == "⌥⌘J")
        #expect(restored.globalShortcuts)
    }

    @Test func commandLineDefaultsCanDisableTheMenuAndNotifications() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("NO", forKey: "WorkspacePendingShowMenuBar")
        defaults.set("NO", forKey: "WorkspacePendingNotifications")
        let settings = WorkspacePendingSettings(defaults: defaults)
        #expect(!settings.showMenuBar)
        #expect(!settings.notificationsEnabled)
    }

    @Test func shortcutConflictsPreferMenusAndConfiguredBindingsAfterReload() throws {
        let menu = NSMenu()
        let submenu = NSMenu()
        menu.addItem(withTitle: "Terminal", action: nil, keyEquivalent: "").submenu = submenu
        let item = submenu.addItem(withTitle: "Existing", action: nil, keyEquivalent: "U")
        item.keyEquivalentModifierMask = [.command, .option]
        let shortcut = try #require(WorkspacePendingShortcut(key: "u", modifiers: [.command, .option, .shift]))
        #expect(shortcut.conflicts(in: menu))
        #expect(!WorkspacePendingAction.open.defaultShortcut.conflicts(in: menu))
        let config = try TemporaryConfig("keybind=super+alt+u=toggle_little_terminal")
        #expect(WorkspacePendingAction.open.defaultShortcut.conflicts(in: config))
        try config.reload("")
        #expect(!WorkspacePendingAction.open.defaultShortcut.conflicts(in: config))
        #expect(WorkspacePendingShortcut(key: "x", modifiers: [.shift]) == nil)
        #expect(WorkspacePendingShortcut(key: "x", modifiers: []) == nil)
    }

    @Test func aConsumedPressEatsOnlyItsRepeatsAndReleaseEvenWhenModifiersChange() throws {
        let shortcuts = WorkspacePendingShortcuts(settings: .shared)
        let press = try key(.keyDown)
        shortcuts.consume(press)
        #expect(shortcuts.consumeContinuation(try key(.keyDown, repeatPress: true)))
        #expect(shortcuts.consumeContinuation(try key(.keyUp, modifiers: [])))
        #expect(!shortcuts.consumeContinuation(try key(.keyUp)))
        shortcuts.consume(press)
        #expect(!shortcuts.consumeContinuation(try key(.keyDown, modifiers: [])))
        #expect(!shortcuts.consumeContinuation(try key(.keyUp, modifiers: [])))
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func blockedTargetsPreserveTheCoveringUIAndRejectLightMode() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = "/dev/null"
        let owner = TerminalController(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        window.tabbingIdentifier = UUID().uuidString
        owner.sidebar.setMode(.workspace)
        #expect(WorkspacePendingNavigation.obstruction(in: owner) == nil)
        owner.commandPaletteIsShowing = true
        #expect(WorkspacePendingNavigation.obstruction(in: owner) != nil)
        #expect(owner.commandPaletteIsShowing)
        owner.commandPaletteIsShowing = false
        owner.sidebar.setMode(.light)
        #expect(WorkspacePendingNavigation.obstruction(in: owner) != nil)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func aStaleRequestCannotReachAReplacementAgentInTheSameSplit() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null"
        let surface = AgentSurface(try #require(app.app), baseConfig: config)
        let owner = TerminalController(app, withSurfaceTree: .init(view: surface))
        let window = try #require(owner.window)
        defer { window.close() }
        window.tabbingIdentifier = UUID().uuidString
        owner.sidebar.setMode(.workspace)
        owner.sidebar.setVisible(false)
        config.workspaceSession.projectID = nil
        config.workingDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let original = try WorkspaceAgentSession(.codex, surface: surface, config: &config)
        surface.agent = original
        original.exit(failed: true)
        let label = WorkspacePendingLabel(tool: "Codex", title: "Same", project: nil, anonymousNumber: nil)
        let old = try #require(WorkspacePendingRow.make(
            id: original.instanceID, requests: original.status.pendingRequests, label: label
        ))
        let center = WorkspacePendingCenter.shared
        #expect(center.resolve(old)?.surface === surface)
        let replacement = try WorkspaceAgentSession(.codex, surface: surface, config: &config)
        surface.agent = replacement
        replacement.exit(failed: true)
        #expect(center.resolve(old) == nil)
        #expect(WorkspacePendingNavigation.shared.visit(old) != nil)
        let fresh = try #require(WorkspacePendingRow.make(
            id: replacement.instanceID, requests: replacement.status.pendingRequests, label: label
        ))
        #expect(center.resolve(fresh)?.surface === surface)
        let failure = try #require(fresh.requestIDs.first)
        replacement.ignoreFailure(failure)
        #expect(WorkspacePendingNavigation.shared.visit(fresh) != nil)
    }

    private final class AgentSurface: Ghostty.SurfaceView {
        var agent: WorkspaceAgentSession?
        override var workspaceAgent: WorkspaceAgentSession? { agent }
    }

    private func key(
        _ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = [.command, .option], repeatPress: Bool = false
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
            context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: repeatPress, keyCode: 38
        ))
    }

    private func row(until: Date? = nil) -> WorkspacePendingRow {
        .init(id: UUID(), requestIDs: [UUID()], kind: .approval, tool: "Agent", title: "Test",
              project: nil, isPrivate: false, since: .now, requestCount: 1, until: until)
    }
}
