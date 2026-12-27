import AppKit
import Combine
import GhosttyKit
import SwiftUI

enum TerminalSidebarMode: String, Codable {
    case light
    case workspace
}

enum TerminalTabPosition: String {
    case left
    case top

    var title: String { self == .left ? localized("left") : localized("top") }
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
    @Published var toolRequest: WorkspaceToolRequest?
    @Published var newSessionRequest: WorkspaceSessionRequest?
    @Published var groupRequest: WorkspaceGroupRequest?
    @Published var historyProject: WorkspaceProject?
    @Published var gitPreview: WorkspaceGitPreview?
    @Published var sessionSwitcher: WorkspaceSessionSearch? {
        willSet {
            // SwiftUI clears the item before AppKit detaches the sheet and
            // restores the source's first responder, including on cancellation.
            if sessionSwitcher != nil && newValue == nil { isDismissingSessionSwitcher = true }
        }
    }
    var isDismissingSessionSwitcher = false
    var isSessionSwitcherActive: Bool { sessionSwitcher != nil || isDismissingSessionSwitcher }
    @Published var showsDisplayOptions = false
    @Published var showsAgentOverview = false
    var overviewStart = WorkspaceOverview.Section.sessions
    var pendingDispatch: WorkspaceDispatch?
    var overviewReview: WorkspaceReviewRequest?
    weak var overviewTarget: Ghostty.SurfaceView?
    weak var previousSession: Ghostty.SurfaceView?
    @Published private(set) var tabs: [TerminalSidebarTab] = []
    @Published private(set) var isVisible = true
    @Published private(set) var mode: TerminalSidebarMode = .light
    private static let lightTabPositionKey = "TerminalLightTabPosition"
    private var tabDefaults: UserDefaults?
    private var rememberedPosition: TerminalTabPosition?
    var lightTabPosition: TerminalTabPosition { rememberedPosition ?? .left }
    @Published private(set) var background = Color.clear
    @Published private var configuredForeground = Color.primary
    @Published private(set) var theme: TerminalInterfaceTheme = .classic
    @Published private(set) var showsGlassToolbar = false
    @Published private(set) var windowWidth: CGFloat = 0
    private var themeObservation: AnyCancellable?
    @Published private(set) var sessionSwitcherShortcut: String?
    private(set) var isAvailable = false
    private weak var observedGroup: NSWindowTabGroup?
    private var windowsObservation: NSKeyValueObservation?
    private var selectionObservation: NSKeyValueObservation?

    var usesGlass: Bool { theme == .liquidGlass && isAvailable && isVisible }
    var foreground: Color { usesGlass ? .primary : configuredForeground }

    var contentWidth: CGFloat {
        let width = mode == .light ? Self.width : 224
        guard usesGlass else { return width }
        // Use the existing gutter for glass so switching themes preserves terminal columns.
        let fullWidth = width + 2 * Self.inset
        guard windowWidth > 0 else { return fullWidth }
        return min(fullWidth, max(Self.width + 2 * Self.inset, windowWidth - 280))
    }

    var layoutWidth: CGFloat { isVisible ? contentWidth + (usesGlass ? 0 : 2 * Self.inset) : 0 }

    private var container: TerminalViewContainer? { current.window?.contentView as? TerminalViewContainer }

    func updateWindowWidth(_ width: CGFloat) {
        guard usesGlass, windowWidth != width else { return }
        let previous = layoutWidth
        windowWidth = width
        if previous != layoutWidth { container?.syncSidebarLayout() }
    }

    func syncWorkspaceToolbar() {
        guard let window = current.window, isAvailable else { return }
        updateWindowWidth(window.frame.width)
        let shown = window.syncWorkspaceToolbar(self)
        if showsGlassToolbar != shown { showsGlassToolbar = shown }
    }

    private func syncInterfaceTheme() {
        guard let window = current.window, isAvailable else { return }
        syncWorkspaceToolbar()
        container?.syncSidebarLayout()
        window.contentView?.invalidateIntrinsicContentSize()
        window.terminalController?.syncAppearance()
    }

    func inheritLayout(from source: TerminalSidebarModel) {
        applyLayout(mode: source.mode, visible: source.isVisible, lightTabPosition: source.lightTabPosition)
    }

    /// Light mode derives the position from visibility, including for older saved windows.
    /// A workspace can hide its sidebar independently of its remembered light layout.
    func applyLayout(mode: TerminalSidebarMode, visible: Bool, lightTabPosition: TerminalTabPosition?) {
        if mode == .workspace, let lightTabPosition, rememberedPosition != lightTabPosition {
            rememberedPosition = lightTabPosition
            // When merging identical workspaces neither setter will invalidate the saved state.
            if self.mode == mode && isVisible == visible { current.window?.invalidateRestorableState() }
        }
        setMode(mode)
        setVisible(visible)
    }

    func setMode(_ mode: TerminalSidebarMode) {
        guard self.mode != mode else { return }
        if mode == .light { current.window?.terminalController?.closeGitPreview() }
        self.mode = mode
        if usesGlass { container?.syncSidebarLayout() }
        current.window?.contentView?.invalidateIntrinsicContentSize()
        current.window?.invalidateRestorableState()
    }

    func attach(
        to window: TerminalWindow,
        config: Ghostty.Config,
        themeStore: TerminalThemeStore? = nil,
        defaults: UserDefaults = .ghostty
    ) {
        current.window = window
        current.title = window.title
        syncSessionSwitcherShortcut(config)
        // An explicit titlebar-tabs style owns its own tab strip. Borderless
        // windows and the hidden-titlebar style don't support native tabs.
        isAvailable = config.windowDecorations && window.styleMask.contains(.titled) && window.tabbingMode != .disallowed &&
            (config.macosTitlebarStyle == .transparent || config.macosTitlebarStyle == .native)
        // A restored window or a new tab can already have an explicit layout.
        // Only a fresh window should start from the last user preference.
        tabDefaults = defaults
        if rememberedPosition == nil {
            rememberedPosition = defaults.string(forKey: Self.lightTabPositionKey).flatMap(TerminalTabPosition.init(rawValue:))
        }
        isVisible = isAvailable && (mode == .light ? lightTabPosition == .left : isVisible)
        tabs = [current]
        guard isAvailable else { return }
        let store = themeStore ?? .shared
        // Install first so the button stays at the same edge even when a saved
        // glass preference adds its titlebar controls immediately on subscription.
        window.installDisplayOptions(self, store: store)
        themeObservation = store.$selection.sink { [weak self] selection in
            guard let self, self.theme != selection else { return }
            self.theme = selection
            self.syncInterfaceTheme()
        }
    }

    func syncSessionSwitcherShortcut(_ config: Ghostty.Config) {
        let shortcut = config.keyboardShortcut(for: TerminalController.sessionSwitcherAction)?.description
        if sessionSwitcherShortcut != shortcut { sessionSwitcherShortcut = shortcut }
    }

    func syncColors(config: Ghostty.Config, backgroundColor: NSColor?) {
        guard isAvailable, let handle = config.config else { return }
        let newBackground = backgroundColor.map(Color.init(nsColor:)) ?? config.backgroundColor
        if background != newBackground {
            background = newBackground
            if usesGlass { current.window?.contentView?.needsLayout = true }
        }
        var color = ghostty_config_color_s()
        let key = "foreground"
        guard ghostty_config_get(handle, &color, key, UInt(key.utf8.count)) else { return }
        let newForeground = Color(
            red: Double(color.r) / 255,
            green: Double(color.g) / 255,
            blue: Double(color.b) / 255
        )
        if configuredForeground != newForeground { configuredForeground = newForeground }
    }

    func saveLightTabPosition(_ position: TerminalTabPosition) {
        tabDefaults?.set(position.rawValue, forKey: Self.lightTabPositionKey)
    }

    func setVisible(_ visible: Bool) {
        // New tabs inherit their parent's setting before their nib is loaded.
        guard current.window == nil || isAvailable else { return }
        if mode == .light { rememberedPosition = visible ? .left : .top }
        guard isVisible != visible else { return }
        isVisible = visible
        guard let window = current.window else { return }
        if theme == .liquidGlass { syncInterfaceTheme() }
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
        menu.insertItem(withTitle: "Compact Mode", action: #selector(showLightSidebar(_:)), keyEquivalent: "", at: 1)
        menu.insertItem(withTitle: "Project Workspace", action: #selector(showProjectWorkspace(_:)), keyEquivalent: "", at: 2)
        let switcher = menu.insertItem(withTitle: "Quick Switch Session…", action: #selector(showSessionSwitcher(_:)), keyEquivalent: "", at: 3)
        menu.items.prefix(4).forEach(InterfaceLanguageMenu.shared.register)
        menu.insertItem(.separator(), at: 4)
        return switcher
    }

    var canShowSessionSwitcher: Bool {
        sidebar.isAvailable && window?.isKeyWindow == true && window?.attachedSheet == nil &&
            !commandPaletteIsShowing && !sidebar.showsAgentOverview && sidebar.toolRequest == nil && !sidebar.isSessionSwitcherActive &&
            sidebar.gitPreview == nil
    }

    @IBAction func showSessionSwitcher(_ sender: Any?) {
        guard canShowSessionSwitcher else { return }
        sidebar.sessionSwitcher = sidebar.sessionSearch(in: .shared)
    }

    @IBAction func toggleTerminalSidebar(_ sender: Any?) {
        if sidebar.mode == .light {
            setLightTabPosition(sidebar.isVisible ? .top : .left)
            return
        }
        updateSidebars(visible: !sidebar.isVisible, mode: sidebar.mode)
    }

    func setLightTabPosition(_ position: TerminalTabPosition) {
        guard sidebar.isAvailable, sidebar.mode == .light else { return }
        sidebar.saveLightTabPosition(position)
        updateSidebars(visible: position == .left, mode: .light)
    }

    @IBAction func showLightSidebar(_ sender: Any?) {
        updateSidebars(visible: sidebar.lightTabPosition == .left, mode: .light)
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
        sidebar.setMode(mode)
        sidebar.setVisible(visible)
        for tab in window.tabGroup?.windows ?? [] where tab !== window {
            guard let model = (tab.windowController as? TerminalController)?.sidebar, model.isAvailable else { continue }
            model.inheritLayout(from: sidebar)
        }
    }
}
