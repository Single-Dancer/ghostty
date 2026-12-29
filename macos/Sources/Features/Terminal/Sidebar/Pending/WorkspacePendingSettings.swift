import AppKit
import ApplicationServices
import Combine
import SwiftUI
import UserNotifications

/// Only preferences belong in defaults. Requests, pending selections and
/// terminal identities must never survive the process that created them.
@MainActor
final class WorkspacePendingSettings: ObservableObject {
    static let shared = WorkspacePendingSettings(defaults: .ghostty, changed: notify)

    private static func notify(globalChanged: Bool) {
        if globalChanged { WorkspacePendingShortcuts.shared.syncGlobalTap() }
        WorkspacePendingCenter.shared.preferencesDidChange()
    }

    private enum Key {
        static let menuBar = "WorkspacePendingShowMenuBar"
        static let notifications = "WorkspacePendingNotifications"
        static let global = "WorkspacePendingGlobalShortcuts"
        static let shortcuts = "WorkspacePendingShortcuts"
    }

    private let defaults: UserDefaults
    private let changed: (Bool) -> Void
    @Published var showMenuBar: Bool {
        didSet { defaults.set(showMenuBar, forKey: Key.menuBar); changed(false) }
    }
    @Published var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: Key.notifications); changed(false) }
    }
    @Published var globalShortcuts: Bool {
        didSet { defaults.set(globalShortcuts, forKey: Key.global); changed(true) }
    }
    @Published private var custom: [WorkspacePendingAction: WorkspacePendingShortcut] = [:]

    init(defaults: UserDefaults, changed: @escaping (Bool) -> Void = { _ in }) {
        self.defaults = defaults
        self.changed = changed
        showMenuBar = defaults.object(forKey: Key.menuBar) == nil || defaults.bool(forKey: Key.menuBar)
        notificationsEnabled = defaults.object(forKey: Key.notifications) == nil || defaults.bool(forKey: Key.notifications)
        globalShortcuts = defaults.bool(forKey: Key.global)
        let stored = defaults.dictionary(forKey: Key.shortcuts) ?? [:]
        for action in WorkspacePendingAction.allCases {
            guard let value = stored[action.rawValue] as? [String: Any],
                  let key = (value["key"] as? String)?.first, let flags = value["modifiers"] as? UInt else { continue }
            custom[action] = WorkspacePendingShortcut(key: key, modifiers: .init(rawValue: flags))
        }
    }

    func shortcut(_ action: WorkspacePendingAction) -> WorkspacePendingShortcut {
        custom[action] ?? action.defaultShortcut
    }

    func assign(_ shortcut: WorkspacePendingShortcut, to action: WorkspacePendingAction) -> Bool {
        guard !WorkspacePendingAction.allCases.contains(where: { $0 != action && self.shortcut($0) == shortcut }) else {
            return false
        }
        custom[action] = shortcut
        var stored: [String: [String: Any]] = [:]
        for (action, binding) in custom {
            stored[action.rawValue] = ["key": String(binding.key), "modifiers": binding.modifiers.rawValue]
        }
        defaults.set(stored, forKey: Key.shortcuts)
        changed(false)
        return true
    }

    func resetShortcuts() {
        custom = [:]
        defaults.removeObject(forKey: Key.shortcuts)
        changed(false)
    }
}

@MainActor
final class WorkspacePendingSettingsWindow: NSWindowController, NSWindowDelegate {
    private var language: AnyCancellable?

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 412, height: 410),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentView = NSHostingView(rootView: WorkspacePendingSettingsView().interfaceLanguage())
        window.contentMinSize = NSSize(width: 320, height: 280)
        window.center()
        language = InterfaceLanguageStore.shared.observe { [weak window] in
            window?.title = pendingNavigationText("Pending Center Settings")
        }
    }

    required init?(coder: NSCoder) { nil }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        WorkspacePendingShortcuts.shared.recording = nil
    }

    func windowWillClose(_ notification: Notification) {
        WorkspacePendingShortcuts.shared.recording = nil
        WorkspacePendingShortcuts.shared.warning = nil
    }
}

struct WorkspacePendingSettingsView: View {
    @ObservedObject private var settings = WorkspacePendingSettings.shared
    @ObservedObject private var shortcuts = WorkspacePendingShortcuts.shared
    @ObservedObject private var tap = GlobalEventTap.shared
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @State private var notificationsDenied = false
    @State private var trusted = AXIsProcessTrusted()

    var body: some View {
        Form {
            Section {
                Toggle(pendingNavigationText("Show in menu bar"), isOn: $settings.showMenuBar)
                Toggle(pendingNavigationText("Notify when the app is in the background"), isOn: $settings.notificationsEnabled)
                if settings.notificationsEnabled && notificationsDenied {
                    feedback(pendingNavigationText("Allow notifications for this app in System Settings."))
                }
            }
            Section(pendingNavigationText("Keyboard Shortcuts")) {
                ForEach(WorkspacePendingAction.allCases, id: \.self) { action in
                    shortcutRow(action)
                }
                if let warning = shortcuts.warning {
                    feedback(warning)
                } else if shortcuts.recording != nil {
                    Text(pendingNavigationText("Press a shortcut, or Escape to cancel."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Toggle(pendingNavigationText("Use shortcuts in other apps"), isOn: $settings.globalShortcuts)
                if settings.globalShortcuts && !trusted && !tap.isEnabled {
                    feedback(pendingNavigationText("Allow this app in Privacy & Security → Accessibility. In-app shortcuts still work."))
                } else if settings.globalShortcuts && !tap.isEnabled {
                    feedback(pendingNavigationText("Global shortcuts are unavailable. In-app shortcuts still work."))
                }
            }
            Button(pendingNavigationText("Restore Default Shortcuts")) {
                shortcuts.recording = nil
                shortcuts.warning = nil
                settings.resetShortcuts()
            }
        }
        .formStyle(.grouped)
        .task { await refreshPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard (notification.object as? NSWindow)?.windowController is WorkspacePendingSettingsWindow else { return }
            Task { await refreshPermissions() }
        }
    }

    @MainActor
    private func refreshPermissions() async {
        trusted = AXIsProcessTrusted()
        let status = await UNUserNotificationCenter.current().notificationSettings()
        notificationsDenied = status.authorizationStatus == .denied
    }

    private func shortcutRow(_ action: WorkspacePendingAction) -> some View {
        let shortcut = settings.shortcut(action)
        let recording = shortcuts.recording == action
        return LabeledContent {
            Button {
                shortcuts.warning = nil
                shortcuts.recording = recording ? nil : action
            } label: {
                Text(recording ? pendingNavigationText("Press keys…") : shortcut.description)
                    .frame(minWidth: 72)
            }
            .accessibilityIdentifier("WorkspacePendingShortcut.\(action.rawValue)")
            .accessibilityLabel(action.title)
            .accessibilityValue(recording ? pendingNavigationText("Press keys…") : shortcut.description)
        } label: {
            Text(action.title)
            if !recording && shortcut.isTaken() {
                feedback(pendingNavigationText("Already in use by this app"))
            }
        }
    }

    private func feedback(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
