import AppKit
import Combine
import GhosttyKit
import SwiftUI

/// A tab represents one native window, including all of its splits. Keep the
/// reference weak so a sidebar in another window cannot keep a closed tab alive.
@MainActor
final class TerminalSidebarTab: ObservableObject, Identifiable {
    weak var window: TerminalWindow?
    @Published var title = ""
    @Published var directory: String?

    nonisolated static func directoryName(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return (path as NSString).lastPathComponent
    }

    func select() {
        window?.makeKeyAndOrderFront(nil)
    }

    func rename() {
        select()
        window?.terminalController?.promptTabTitle()
    }

    func close() {
        select()
        window?.terminalController?.closeTab(nil)
    }
}

/// Project the AppKit tab group into the selected window's sidebar. AppKit
/// remains the authority for selection, tab order, and window membership.
@MainActor
final class TerminalSidebarModel: ObservableObject {
    static let width: CGFloat = 160
    static let inset: CGFloat = 6
    let current = TerminalSidebarTab()
    @Published private(set) var tabs: [TerminalSidebarTab] = []
    @Published private(set) var isVisible = true
    @Published private(set) var background = Color.clear
    @Published private(set) var foreground = Color.primary
    private(set) var isAvailable = false
    private weak var observedGroup: NSWindowTabGroup?
    private var windowsObservation: NSKeyValueObservation?
    private var selectionObservation: NSKeyValueObservation?

    var layoutWidth: CGFloat {
        isVisible ? Self.width + 2 * Self.inset : 0
    }

    func attach(to window: TerminalWindow, config: Ghostty.Config) {
        current.window = window
        current.title = window.title
        // An explicit titlebar-tabs style owns its own tab strip. Borderless
        // windows and the hidden-titlebar style don't support native tabs.
        isAvailable = config.windowDecorations && window.tabbingMode != .disallowed &&
            (config.macosTitlebarStyle == .transparent || config.macosTitlebarStyle == .native)
        isVisible = isAvailable && isVisible
        tabs = [current]
    }

    func syncColors(config: Ghostty.Config, backgroundColor: NSColor?) {
        guard isAvailable, let handle = config.config else { return }
        let newBackground = backgroundColor.map(Color.init(nsColor:)) ?? config.backgroundColor
        if background != newBackground { background = newBackground }
        var color = ghostty_config_color_s()
        let key = "foreground"
        guard ghostty_config_get(handle, &color, key, UInt(key.utf8.count)) else { return }
        let newForeground = Color(
            red: Double(color.r) / 255,
            green: Double(color.g) / 255,
            blue: Double(color.b) / 255
        )
        if foreground != newForeground { foreground = newForeground }
    }

    func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        // New tabs inherit their parent's setting before their nib is loaded.
        guard current.window == nil || isAvailable else { return }
        isVisible = visible
        guard let window = current.window else { return }
        window.syncSidebarTabBar()
        window.contentView?.invalidateIntrinsicContentSize()
        window.invalidateRestorableState()
        refresh()
    }

    func refresh() {
        guard let window = current.window else { return }
        let group = isVisible ? window.tabGroup : nil
        if observedGroup !== group {
            observedGroup = group
            // AppKit can still be moving a tab while KVO is firing. Rebind
            // on the next turn, after the window has joined its new group.
            windowsObservation = group?.observe(\.windows) { [weak self] _, _ in
                DispatchQueue.main.async { self?.refresh() }
            }
            selectionObservation = group?.observe(\.selectedWindow) { [weak self] _, _ in
                DispatchQueue.main.async { self?.refresh() }
            }
        }

        guard isVisible, group?.selectedWindow == nil || group?.selectedWindow === window else {
            if !tabs.isEmpty { tabs = [] }
            return
        }
        let items = group?.windows.compactMap {
            ($0.windowController as? TerminalController)?.sidebar.current
        } ?? []
        let ordered = items.isEmpty ? [current] : items
        if !tabs.elementsEqual(ordered, by: { $0 === $1 }) { tabs = ordered }
    }
}

extension TerminalController {
    static func installSidebarMenuItem(in menu: NSMenu?) {
        guard let menu else { return }
        let item = NSMenuItem(
            title: "Show Sidebar",
            action: #selector(toggleTerminalSidebar(_:)),
            keyEquivalent: ""
        )
        item.setImageIfDesired(systemSymbolName: "sidebar.left")
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
    }

    @IBAction func toggleTerminalSidebar(_ sender: Any?) {
        guard let window, sidebar.isAvailable else { return }
        let visible = !sidebar.isVisible
        for tab in window.tabGroup?.windows ?? [window] {
            (tab.windowController as? TerminalController)?.sidebar.setVisible(visible)
        }
    }
}
