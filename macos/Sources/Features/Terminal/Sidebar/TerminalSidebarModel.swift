import AppKit
import Combine
import GhosttyKit
import SwiftUI

enum TerminalSidebarMode: String, Codable {
    case light
    case workspace
}

/// A tab represents one native window, including all of its splits. Keep the
/// reference weak so a sidebar in another window cannot keep a closed tab alive.
@MainActor
final class TerminalSidebarTab: ObservableObject, Identifiable {
    weak var window: TerminalWindow?
    @Published var title = ""
    @Published var location: WorkspaceSessionLocation?

    var directory: String? { Self.directoryName(location?.path) }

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
    @Published var newSessionRequest: WorkspaceSessionRequest?
    @Published var groupRequest: WorkspaceGroupRequest?
    @Published var historyProject: WorkspaceProject?
    @Published var sessionSwitcher: WorkspaceSessionSearch? {
        willSet {
            // SwiftUI clears the item before AppKit detaches the sheet and
            // restores the source's first responder, including on cancellation.
            if sessionSwitcher != nil && newValue == nil { isDismissingSessionSwitcher = true }
        }
    }
    var isDismissingSessionSwitcher = false
    var isSessionSwitcherActive: Bool { sessionSwitcher != nil || isDismissingSessionSwitcher }
    @Published var showsAgentOverview = false
    weak var overviewTarget: Ghostty.SurfaceView?
    weak var previousSession: Ghostty.SurfaceView?
    @Published private(set) var tabs: [TerminalSidebarTab] = []
    @Published private(set) var isVisible = true
    @Published private(set) var mode: TerminalSidebarMode = .light
    @Published private(set) var background = Color.clear
    @Published private(set) var foreground = Color.primary
    @Published private(set) var sessionSwitcherShortcut: String?
    private(set) var isAvailable = false
    private weak var observedGroup: NSWindowTabGroup?
    private var windowsObservation: NSKeyValueObservation?
    private var selectionObservation: NSKeyValueObservation?

    var contentWidth: CGFloat { mode == .light ? Self.width : 224 }
    var layoutWidth: CGFloat { isVisible ? contentWidth + 2 * Self.inset : 0 }

    func setMode(_ mode: TerminalSidebarMode) {
        guard self.mode != mode else { return }
        self.mode = mode
        current.window?.contentView?.invalidateIntrinsicContentSize()
        current.window?.invalidateRestorableState()
    }

    func attach(to window: TerminalWindow, config: Ghostty.Config) {
        current.window = window
        current.title = window.title
        syncSessionSwitcherShortcut(config)
        // An explicit titlebar-tabs style owns its own tab strip. Borderless
        // windows and the hidden-titlebar style don't support native tabs.
        isAvailable = config.windowDecorations && window.tabbingMode != .disallowed &&
            (config.macosTitlebarStyle == .transparent || config.macosTitlebarStyle == .native)
        isVisible = isAvailable && isVisible
        tabs = [current]
    }

    func syncSessionSwitcherShortcut(_ config: Ghostty.Config) {
        let shortcut = config.keyboardShortcut(for: TerminalController.sessionSwitcherAction)?.description
        if sessionSwitcherShortcut != shortcut { sessionSwitcherShortcut = shortcut }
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

    var windowTabs: [TerminalSidebarTab] {
        let items = current.window?.tabGroup?.windows.compactMap {
            ($0.windowController as? TerminalController)?.sidebar.current
        } ?? []
        return items.isEmpty ? [current] : items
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
        let ordered = windowTabs
        if !tabs.elementsEqual(ordered, by: { $0 === $1 }) { tabs = ordered }
    }
}

extension TerminalController {
    static let sessionSwitcherAction = "show_session_switcher"

    @discardableResult
    static func installSidebarMenuItem(in menu: NSMenu?) -> NSMenuItem? {
        guard let menu else { return nil }
        let item = NSMenuItem(
            title: "Show Sidebar",
            action: #selector(toggleTerminalSidebar(_:)),
            keyEquivalent: ""
        )
        item.setImageIfDesired(systemSymbolName: "sidebar.left")
        menu.insertItem(item, at: 0)
        menu.insertItem(withTitle: "轻量侧栏", action: #selector(showLightSidebar(_:)), keyEquivalent: "", at: 1)
        menu.insertItem(withTitle: "项目工作区", action: #selector(showProjectWorkspace(_:)), keyEquivalent: "", at: 2)
        let switcher = menu.insertItem(withTitle: "快速切换会话…", action: #selector(showSessionSwitcher(_:)), keyEquivalent: "", at: 3)
        menu.insertItem(.separator(), at: 4)
        return switcher
    }

    var canShowSessionSwitcher: Bool {
        sidebar.isAvailable && window?.isKeyWindow == true && window?.attachedSheet == nil &&
            !commandPaletteIsShowing && !sidebar.showsAgentOverview && !sidebar.isSessionSwitcherActive
    }

    @IBAction func showSessionSwitcher(_ sender: Any?) {
        guard canShowSessionSwitcher else { return }
        sidebar.sessionSwitcher = sidebar.sessionSearch(in: .shared)
    }

    @IBAction func toggleTerminalSidebar(_ sender: Any?) {
        updateSidebars(visible: !sidebar.isVisible, mode: sidebar.mode)
    }

    @IBAction func showLightSidebar(_ sender: Any?) {
        updateSidebars(visible: true, mode: .light)
    }

    @IBAction func showProjectWorkspace(_ sender: Any?) {
        updateSidebars(visible: true, mode: .workspace)
    }

    /// The window receiving Merge All Windows owns the resulting sidebar,
    /// even when AppKit has already selected one of the incoming tabs.
    func syncMergedSidebars() {
        updateSidebars(visible: sidebar.isVisible, mode: sidebar.mode)
    }

    private func updateSidebars(visible: Bool, mode: TerminalSidebarMode) {
        guard let window, sidebar.isAvailable else { return }
        for tab in window.tabGroup?.windows ?? [window] {
            guard let model = (tab.windowController as? TerminalController)?.sidebar, model.isAvailable else { continue }
            model.setMode(mode)
            model.setVisible(visible)
        }
    }
}
