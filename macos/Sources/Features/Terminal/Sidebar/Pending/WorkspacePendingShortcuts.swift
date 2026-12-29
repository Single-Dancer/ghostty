import AppKit
import GhosttyKit
import SwiftUI

enum WorkspacePendingAction: String, CaseIterable {
    case open, next, back

    var title: String {
        switch self {
        case .open: return pendingNavigationText("Open Pending Center")
        case .next: return pendingNavigationText("Next pending session")
        case .back: return pendingNavigationText("Return to previous location")
        }
    }

    var defaultShortcut: WorkspacePendingShortcut {
        switch self {
        case .open: return .init(defaultKey: "u")
        case .next: return .init(defaultKey: "j")
        case .back: return .init(defaultKey: "k")
        }
    }

    @MainActor func perform() {
        switch self {
        case .open: WorkspacePendingCenter.shared.togglePanel()
        case .next: WorkspacePendingNavigation.shared.next()
        case .back: WorkspacePendingNavigation.shared.goBack()
        }
    }
}

struct WorkspacePendingShortcut: Equatable, CustomStringConvertible {
    let key: Character
    let modifiers: NSEvent.ModifierFlags

    fileprivate init(defaultKey: Character) {
        key = defaultKey
        modifiers = [.command, .option]
    }

    // Do not capture unmodified text, composition keys or ordinary Option input.
    init?(key: Character, modifiers: NSEvent.ModifierFlags) {
        guard key.isLetter || key.isNumber, !modifiers.isDisjoint(with: [.control, .command]) else { return nil }
        self.key = key.lowercased().first ?? key
        self.modifiers = modifiers.intersection([.command, .option, .control, .shift])
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags
        guard !flags.isDisjoint(with: [.control, .command]),
              let text = event.characters(byApplyingModifiers: flags.intersection(.command)) ?? event.charactersIgnoringModifiers,
              text.count == 1, let key = text.first else { return nil }
        self.init(key: key, modifiers: flags)
    }

    var description: String {
        KeyboardShortcut(KeyEquivalent(key), modifiers: .init(nsFlags: modifiers)).description
    }

    @MainActor
    func conflicts(in menu: NSMenu) -> Bool {
        typealias MenuKey = Ghostty.MenuShortcutManager.MenuShortcutKey
        let expected = MenuKey(keyEquivalent: String(key), modifiers: modifiers)
        return menu.items.contains { item in
            if MenuKey(keyEquivalent: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask) == expected {
                return true
            }
            return item.submenu.map { conflicts(in: $0) } ?? false
        }
    }

    @MainActor
    func conflicts(in config: Ghostty.Config) -> Bool {
        guard let handle = config.config else { return false }
        let physical = Ghostty.Input.Key.allCases.first { candidate in
            guard let code = candidate.keyCode else { return false }
            return KeyboardLayout.character(for: code, modifiers: modifiers.intersection(.command)) == key
        }
        guard let physical else { return false }
        let flags = Ghostty.Input.Mods(nsFlags: modifiers)
        let event = Ghostty.Input.KeyEvent(synthesizing: physical, action: .press, mods: flags, translationMods: flags)
        return event.withCValue { ghostty_config_key_is_binding(handle, $0) }
    }

    /// Use the live event for dispatch so physical bindings, key tables and
    /// prefixes retain precedence even after a keyboard layout/config change.
    @MainActor
    func isTaken(event: NSEvent? = nil, surface: Ghostty.SurfaceView? = nil) -> Bool {
        if let menu = NSApp.mainMenu, conflicts(in: menu) { return true }
        guard let config = (NSApp.delegate as? AppDelegate)?.ghostty.config else { return false }
        guard let event, let handle = config.config else { return conflicts(in: config) }
        var keyEvent = event.ghosttyKeyEvent(GHOSTTY_ACTION_PRESS)
        return (event.characters ?? "").withCString { text in
            keyEvent.text = text
            return ghostty_config_key_is_binding(handle, keyEvent) || surface?.surfaceModel?.keyIsBinding(keyEvent) != nil
        }
    }
}

/// A single owner follows both ends of a press across a change of key window.
/// A nonactivating panel can be key while another process is frontmost.
@MainActor
final class WorkspacePendingShortcuts: ObservableObject {
    static let shared = WorkspacePendingShortcuts(settings: .shared)
    let settings: WorkspacePendingSettings
    @Published var recording: WorkspacePendingAction?
    @Published var warning: String?
    private var consumed = Set<UInt16>()

    init(settings: WorkspacePendingSettings) {
        self.settings = settings
    }

    var wantsGlobalTap: Bool { settings.globalShortcuts }

    func syncGlobalTap() {
        let app = (NSApp.delegate as? AppDelegate)?.ghostty.app
        if wantsGlobalTap || app.map({ ghostty_app_has_global_keybinds($0) }) == true {
            GlobalEventTap.shared.enable()
        } else {
            GlobalEventTap.shared.disable()
        }
    }

    func consume(_ event: NSEvent) {
        consumed.insert(event.keyCode)
    }

    func consumeContinuation(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown || event.type == .keyUp, consumed.contains(event.keyCode) else { return false }
        if event.type == .keyDown && event.isARepeat { return true }
        // A missing release must not swallow the next independent press.
        consumed.remove(event.keyCode)
        return event.type == .keyUp
    }

    func handle(_ event: NSEvent) -> Bool {
        if WorkspacePendingPanel.handleKeyEvent(event) {
            consume(event)
            return true
        }
        if consumeContinuation(event) { return true }
        guard event.type == .keyDown, !event.isARepeat else { return false }
        if let recording {
            consume(event)
            record(event, for: recording)
            return true
        }
        guard let action = action(for: event, global: false) else {
            WorkspacePendingNavigation.shared.userInteracted()
            return false
        }
        consume(event)
        action.perform()
        return true
    }

    func handleGlobal(_ event: NSEvent) -> Bool {
        guard wantsGlobalTap, !NSApp.isActive, !WorkspacePendingPanel.shared.isVisible else { return false }
        if consumeContinuation(event) { return true }
        guard event.type == .keyDown, !event.isARepeat, let action = action(for: event, global: true) else { return false }
        consume(event)
        // Keep the event tap short. If another app took over in the meantime,
        // the user has moved on and the keystroke must not steal focus back.
        let source = NSWorkspace.shared.frontmostApplication
        DispatchQueue.main.async { [weak self] in
            guard self?.wantsGlobalTap == true, NSWorkspace.shared.frontmostApplication == source else { return }
            action.perform()
        }
        return true
    }

    private func action(for event: NSEvent, global: Bool) -> WorkspacePendingAction? {
        guard let shortcut = WorkspacePendingShortcut(event: event),
              let action = WorkspacePendingAction.allCases.first(where: { settings.shortcut($0) == shortcut }) else { return nil }
        var surface: Ghostty.SurfaceView?
        if global {
            guard !WorkspacePendingCenter.shared.workspaces.isEmpty else { return nil }
        } else if !WorkspacePendingPanel.shared.isVisible {
            guard let window = event.window ?? NSApp.keyWindow,
                  let owner = window.windowController as? TerminalController,
                  WorkspacePendingNavigation.obstruction(in: owner) == nil else { return nil }
            surface = window.firstResponder as? Ghostty.SurfaceView
            if surface?.keySequence.isEmpty == false || surface?.keyTables.isEmpty == false { return nil }
        }
        guard !shortcut.isTaken(event: event, surface: surface) else { return nil }
        return action
    }

    private func record(_ event: NSEvent, for action: WorkspacePendingAction) {
        defer { recording = nil }
        warning = nil
        if event.keyCode == Ghostty.Input.Key.escape.keyCode { return }
        guard let shortcut = WorkspacePendingShortcut(event: event) else {
            warning = pendingNavigationText("Use Command or Control with a letter or number.")
            return
        }
        guard !shortcut.isTaken(event: event), settings.assign(shortcut, to: action) else {
            warning = pendingNavigationText("That shortcut is already in use. Choose another.")
            return
        }
    }
}
