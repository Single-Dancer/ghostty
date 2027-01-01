import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI

enum TerminalSidebarMode: String, Codable, CaseIterable {
    case light
    case workspace

    fileprivate var widthKey: String { "TerminalSidebarWidth.\(rawValue)" }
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
    private var titleCovers = Set<ObjectIdentifier>()

    // Several native tabs can be showing a protected page in the same group.
    // Closing one page must not remove another page's title protection.
    func setOverviewTitleCovered(_ covered: Bool, by owner: TerminalSidebarTab) {
        if covered { titleCovers.insert(owner.id) } else { titleCovers.remove(owner.id) }
        window?.terminalController?.hidesOverviewTitle = !titleCovers.isEmpty
    }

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
    static let minimumContentWidth: CGFloat = 160
    static let inset: CGFloat = 6
    private static let minimumWidth = minimumContentWidth + 2 * inset
    private static let minimumTerminalWidth: CGFloat = 280
    let current = TerminalSidebarTab()
    @Published var timeline: CommandTimeline?
    @Published var toolRequest: WorkspaceToolRequest?
    @Published var newSessionRequest: WorkspaceSessionRequest?
    @Published var groupRequest: WorkspaceGroupRequest?
    @Published var historyProject: WorkspaceProject?
    @Published var gitPreview: WorkspaceGitPreview? {
        didSet {
            if gitPreview != nil { timeline?.close(restore: false) }
            if usesGlass, (oldValue == nil) != (gitPreview == nil) { container?.syncSidebarLayout() }
        }
    }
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
    @Published var canvas: WorkspaceCanvas?
    @Published var canvasInput: UUID?
    var savedCanvas: WorkspaceCanvasLayout? {
        didSet { WorkspaceRestore.shared?.changed() }
    }
    @Published var showsServices = false {
        didSet {
            guard oldValue != showsServices else { return }
            if showsServices {
                timeline?.close(restore: false)
                current.window?.terminalController?.commandPaletteIsShowing = false
            }
            if !isVisible { refresh() }
        }
    }
    lazy var servicePage = WorkspaceServicePage()
    weak var serviceReturnTarget: Ghostty.SurfaceView?
    @Published var showsAgentOverview = false {
        didSet {
            if !isVisible && oldValue != showsAgentOverview { refresh() }
        }
    }
    var overviewStart = WorkspaceOverview.Section.sessions
    var pendingDispatch: WorkspaceDispatch?
    var overviewReview: WorkspaceReviewRequest?
    weak var overviewTarget: Ghostty.SurfaceView?
    weak var previousSession: Ghostty.SurfaceView?
    // Let SwiftUI reuse the last workspace’s rows when switching back and forth.
    // Drop the logical tabs immediately so inactive windows cannot route actions.
    // On re-entry showWindowTabs always publishes the current group before display.
    private static weak var previousWorkspace: TerminalSidebarModel?
    private(set) var workspaceReactivation: UInt64 = 0
    private(set) var tabs: [TerminalSidebarTab] = [] {
        willSet {
            if Self.previousWorkspace === self {
                // Keep the list mounted, but let the title and footer detach
                // their Git watcher and resource sampler on this tab.
                current.objectWillChange.send()
            } else {
                objectWillChange.send()
            }
        }
    }

    private static func discardPreviousWorkspace() {
        let previous = previousWorkspace
        previousWorkspace = nil
        previous?.objectWillChange.send()
    }

    func discardCachedRows() {
        if Self.previousWorkspace === self { Self.discardPreviousWorkspace() }
    }

    func discardInactiveRows(in group: NSWindowTabGroup?) {
        guard let group, Self.previousWorkspace?.current.window?.tabGroup === group else { return }
        Self.discardPreviousWorkspace()
    }

    // Persistence and new tabs always see the group's latest preference.
    // Inactive native tabs normally apply it to their views just before selection.
    private(set) var isVisible = true
    @Published private(set) var isPresented = true
    private(set) var animatesWorkspaceEntrance = true
    private var collapsedHere = false
    @Published private(set) var mode: TerminalSidebarMode = .light
    private static let modeKey = "TerminalSidebarMode"
    private var hasExplicitMode = false
    private static let lightTabPositionKey = "TerminalLightTabPosition"
    private var tabDefaults: UserDefaults?
    private var preferredPosition: TerminalTabPosition = .left
    private var explicitPosition: TerminalTabPosition?
    var lightTabPosition: TerminalTabPosition { explicitPosition ?? preferredPosition }
    @Published private(set) var background = Color.clear
    @Published private var configuredForeground = Color.primary
    @Published private(set) var theme: TerminalInterfaceTheme = .classic
    @Published private(set) var showsGlassToolbar = false
    @Published var pendingFitsInTitlebar = false
    // Only the titlebar tracks every point of an unconstrained window resize.
    final class WindowSize: ObservableObject {
        @Published fileprivate(set) var width: CGFloat = 0
    }
    let windowSize = WindowSize()
    var windowWidth: CGFloat { windowSize.width }
    private var hasInheritedWidths = false
    @Published private var preferredWidths: [TerminalSidebarMode: CGFloat] = [:] {
        didSet {
            guard preferredWidths[mode] != oldValue[mode] else { return }
            container?.syncSidebarLayout()
            container?.invalidateIntrinsicContentSize()
        }
    }
    private var themeObservation: AnyCancellable?
    @Published private(set) var sessionSwitcherShortcut: String?
    private(set) var isAvailable = false
    private weak var observedGroup: NSWindowTabGroup?
    private var windowsObservation: NSKeyValueObservation?
    private var selectionObservation: NSKeyValueObservation?

    var usesGlass: Bool { theme == .liquidGlass && isAvailable && isPresented }
    var foreground: Color { usesGlass ? .primary : configuredForeground }

    private static func defaultWidth(for mode: TerminalSidebarMode) -> CGFloat {
        (mode == .light ? minimumContentWidth : 224) + 2 * inset
    }

    /// Include the classic gutter so theme changes preserve the terminal's column count.
    var preferredLayoutWidth: CGFloat {
        guard isPresented else { return 0 }
        return preferredWidths[mode] ?? Self.defaultWidth(for: mode)
    }

    var layoutWidth: CGFloat { isPresented ? constrainedWidth(preferredLayoutWidth) : 0 }
    var needsFullWidthPage: Bool { windowWidth - layoutWidth < 310 }

    /// Align the glass and titlebar with the Git file list without resizing the terminal behind it.
    var glassColumnWidth: CGFloat {
        guard usesGlass else { return 0 }
        return gitPreview == nil ? layoutWidth : constrainedWidth(WorkspaceGitPreviewLayout.splitFilesWidth)
    }

    var contentWidth: CGFloat { usesGlass ? layoutWidth : max(0, layoutWidth - 2 * Self.inset) }

    var workspaceRowInset: CGFloat { usesGlass && contentWidth >= 200 ? 14 : 7 }

    private func constrainedWidth(_ width: CGFloat) -> CGFloat {
        let available = windowWidth > 0 ? windowWidth - Self.minimumTerminalWidth : width
        return max(Self.minimumWidth, min(width, available))
    }

    @discardableResult
    func resize(to width: CGFloat) -> Bool {
        guard isVisible, width.isFinite else { return false }
        let adjusted = constrainedWidth(width.rounded())
        guard adjusted != layoutWidth else { return false }
        preferredWidths[mode] = adjusted
        return true
    }

    /// Commit once at the end of a drag so inactive tabs don't reflow on every mouse event.
    func saveWidth() {
        guard let width = preferredWidths[mode] else { return }
        if width == Self.defaultWidth(for: mode) {
            tabDefaults?.removeObject(forKey: mode.widthKey)
        } else {
            tabDefaults?.set(Double(width), forKey: mode.widthKey)
        }
        for tab in windowTabs where tab !== current {
            tab.window?.terminalController?.sidebar.preferredWidths[mode] = width
        }
    }

    func resetWidth() {
        preferredWidths[mode] = Self.defaultWidth(for: mode)
        saveWidth()
    }

    private var container: TerminalViewContainer? { current.window?.contentView as? TerminalViewContainer }

    func updateWindowWidth(_ width: CGFloat) {
        guard windowWidth != width else { return }
        let previousGlass = glassColumnWidth
        let previousLayout = layoutWidth
        let wasFullWidth = needsFullWidthPage
        windowSize.width = width
        if previousLayout != layoutWidth || previousGlass != glassColumnWidth ||
            (canvas != nil && wasFullWidth != needsFullWidthPage) || showsServices || toolRequest != nil || timeline != nil {
            objectWillChange.send()
        }
        if previousGlass != glassColumnWidth { container?.syncSidebarLayout() }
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
        // A restored tab applies appearance once after installing its hosting view.
        if window.contentView is TerminalViewContainer { window.terminalController?.syncAppearance() }
    }

    func inheritLayout(from source: TerminalSidebarModel) {
        let enteringWorkspace = mode == .light && source.mode == .workspace
        hasInheritedWidths = !source.preferredWidths.isEmpty
        if preferredWidths != source.preferredWidths { preferredWidths = source.preferredWidths }
        applyLayout(mode: source.mode, visible: source.isVisible, lightTabPosition: source.lightTabPosition)
        // A native tab selection can bypass makeKeyAndOrderFront. Replace the
        // compact column with the workspace in the same layout pass. Subsequent
        // visibility toggles within the workspace still wait for selection.
        if enteringWorkspace { syncVisibility() }
        if current.window == nil || enteringWorkspace, mode == .workspace, isPresented {
            animatesWorkspaceEntrance = false
        }
    }

    /// Light mode derives the position from visibility, including for older saved windows.
    /// A workspace can hide its sidebar independently of its remembered light layout.
    func applyLayout(mode: TerminalSidebarMode, visible: Bool, lightTabPosition: TerminalTabPosition?) {
        if mode == .workspace, let lightTabPosition, explicitPosition != lightTabPosition {
            explicitPosition = lightTabPosition
            // When merging identical workspaces neither setter will invalidate the saved state.
            if self.mode == mode && isVisible == visible { current.window?.invalidateRestorableState() }
        }
        setMode(mode)
        setVisible(visible)
    }

    func setMode(_ mode: TerminalSidebarMode) {
        // Restored tabs can explicitly select light mode before the window loads.
        hasExplicitMode = true
        guard self.mode != mode else { return }
        timeline?.close(restore: false)
        if mode == .light {
            if let owner = current.window?.terminalController {
                for pane in owner.surfaceTree { pane.stopObservingRestoreDirectory() }
            }
            if Self.previousWorkspace === self { Self.discardPreviousWorkspace() }
            closeCanvas()
            canvasInput = nil
            closeServices()
            WorkspaceServices.shared.detach(self)
            current.window?.terminalController?.closeGitPreview()
        }
        animatesWorkspaceEntrance = true
        collapsedHere = false
        self.mode = mode
        WorkspaceRestore.shared?.changed(immediate: true)
        if mode == .workspace { WorkspaceServices.shared.attach(self) }
        // Switching between top tabs and a collapsed workspace changes the
        // titlebar material without changing sidebar visibility.
        if !isPresented && theme == .liquidGlass {
            syncWorkspaceToolbar()
        } else if usesGlass {
            current.window?.syncWorkspaceTabTitle()
        }
        WorkspacePendingCenter.shared.scheduleRefresh()
        if usesGlass { container?.syncSidebarLayout() }
        current.window?.contentView?.invalidateIntrinsicContentSize()
        current.window?.invalidateRestorableState()
    }

    func attach(
        to window: TerminalWindow,
        config: Ghostty.Config,
        themeStore: TerminalThemeStore? = nil,
        defaults: UserDefaults = .ghostty,
        joiningTabGroup: Bool = false
    ) {
        current.window = window
        current.title = window.title
        syncSessionSwitcherShortcut(config)
        // An explicit titlebar-tabs style owns its own tab strip. Borderless
        // windows and the hidden-titlebar style don't support native tabs.
        isAvailable = config.windowDecorations && window.styleMask.contains(.titled) && window.tabbingMode != .disallowed &&
            (config.macosTitlebarStyle == .transparent || config.macosTitlebarStyle == .native)
        loadPreferences(from: defaults)
        if mode == .workspace {
            WorkspacePendingCenter.shared.scheduleRefresh()
            WorkspaceServices.shared.attach(self)
        }
        // A new workspace tab gets its real list at selection. Building a
        // temporary one-session workspace here forces a second SwiftUI layout.
        tabs = joiningTabGroup && isAvailable && mode == .workspace ? [] : [current]
        guard isAvailable else { return }
        updateWindowWidth(window.frame.width)
        if window.terminalController?.deferredContent != true {
            installControls(in: window, store: themeStore ?? .shared)
        }
    }

    func installControls(in window: TerminalWindow, store: TerminalThemeStore = .shared) {
        // Install first so the button stays at the same edge even when a saved
        // glass preference adds its titlebar controls immediately on subscription.
        window.installDisplayOptions(self, store: store)
        window.installTimelineClock(self)
        themeObservation = store.$selection.sink { [weak self] selection in
            guard let self else { return }
            if self.theme != selection {
                self.theme = selection
                self.syncInterfaceTheme()
            } else if selection == .liquidGlass {
                // A reattached model can retain its theme, but the new window
                // still needs its own compact toolbar before positioning popovers.
                self.syncWorkspaceToolbar()
            }
        }
    }

    func loadPreferences(from defaults: UserDefaults) {
        // Only a live tab group supplies widths. Restored windows still use
        // the store's widths even when they specify a mode and tab position.
        let switchingStores = tabDefaults != nil && tabDefaults !== defaults
        tabDefaults = defaults
        if preferredWidths.isEmpty || (switchingStores && !hasInheritedWidths) {
            for mode in TerminalSidebarMode.allCases {
                let width = CGFloat(defaults.double(forKey: mode.widthKey))
                preferredWidths[mode] = width.isFinite && width >= Self.minimumWidth ? width : Self.defaultWidth(for: mode)
            }
        }
        preferredPosition = defaults.string(forKey: Self.lightTabPositionKey).flatMap(TerminalTabPosition.init(rawValue:)) ?? .left
        if isAvailable, !hasExplicitMode {
            mode = defaults.string(forKey: Self.modeKey).flatMap(TerminalSidebarMode.init(rawValue:)) ?? .light
        }
        switch mode {
        case .light:
            isVisible = isAvailable && lightTabPosition == .left
        case .workspace:
            isVisible = isAvailable && (!hasExplicitMode || isVisible)
        }
        isPresented = isVisible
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

    fileprivate func saveMode() {
        tabDefaults?.set(mode.rawValue, forKey: Self.modeKey)
    }

    func saveLightTabPosition(_ position: TerminalTabPosition) {
        tabDefaults?.set(position.rawValue, forKey: Self.lightTabPositionKey)
    }

    func setVisible(_ visible: Bool) {
        // New tabs inherit their parent's setting before their nib is loaded.
        guard current.window == nil || isAvailable else { return }
        if mode == .light { explicitPosition = visible ? .left : .top }
        guard isVisible != visible || isPresented != visible else { return }
        isVisible = visible
        if mode == .workspace, let window = current.window,
           let selected = window.tabGroup?.selectedWindow, selected !== window,
           !showsAgentOverview, !showsServices, gitPreview == nil {
            // If A hid the sidebar and B reopened it, restore A's column now.
            // Tabs merely visited while hidden must not all resize with B.
            if visible && collapsedHere {
                syncVisibility()
            } else {
                window.invalidateRestorableState()
            }
            return
        }
        syncVisibility(animated: true)
        refresh()
    }

    private func syncVisibility(animated: Bool = false) {
        guard isPresented != isVisible else { return }
        // A different tab already played the entrance. Restoring its layout
        // during selection must not animate the same click a second time.
        animatesWorkspaceEntrance = animated
        // Only evict the previous workspace when its own column disappears.
        // A toggle on another tab may never change this window's layout.
        if !isVisible, Self.previousWorkspace === self { Self.discardPreviousWorkspace() }
        isPresented = isVisible
        guard let window = current.window else { return }
        collapsedHere = mode == .workspace && !isVisible && animated
        if theme == .liquidGlass { syncInterfaceTheme() }
        window.syncSidebarTabBar()
        window.contentView?.invalidateIntrinsicContentSize()
        window.invalidateRestorableState()
    }

    var windowTabs: [TerminalSidebarTab] {
        let items = current.window?.tabGroup?.windows.compactMap {
            ($0.windowController as? TerminalController)?.sidebar.current
        } ?? []
        return items.isEmpty ? [current] : items
    }

    func refresh() {
        guard let window = current.window, window.terminalController?.backgroundPresentation == nil else { return }
        let group = window.tabGroup
        if let selected = group?.selectedWindow, selected !== window {
            closeCanvas(restoreFocus: false)
        } else {
            if window.isVisible { window.terminalController?.mountRestoredContent() }
            if !window.isSelectingTab { prepareCanvasForTabSelection() }
            if !isVisible { syncVisibility() }
        }
        if observedGroup !== group {
            observedGroup = group
            // AppKit can still be moving a tab while KVO is firing. Rebind
            // on the next turn, after the window has joined its new group.
            windowsObservation = group?.observe(\.windows) { [weak self] _, _ in
                DispatchQueue.main.async {
                    guard let self, let window = self.current.window else { return }
                    if Self.previousWorkspace === self { Self.discardPreviousWorkspace() }
                    WorkspaceRestore.shared?.changed(immediate: true)
                    // Native reorders affect shortcuts even with a hidden sidebar.
                    // Only the selected controller needs to relabel the group.
                    if window.tabGroup?.selectedWindow === window, let controller = window.terminalController {
                        controller.relabelTabs()
                    } else {
                        self.refresh()
                    }
                }
            }
            selectionObservation = group?.observe(\.selectedWindow) { [weak self] _, _ in
                DispatchQueue.main.async {
                    self?.refresh()
                    WorkspaceRestore.shared?.changed()
                }
            }
        }

        guard isVisible, group?.selectedWindow == nil || group?.selectedWindow === window else {
            if !tabs.isEmpty {
                if mode == .workspace, isVisible, !showsServices, !showsAgentOverview,
                   gitPreview == nil, group?.selectedWindow != nil {
                    Self.discardPreviousWorkspace()
                    Self.previousWorkspace = self
                }
                tabs = []
            } else if showsAgentOverview || coversTerminal {
                // The hidden sidebar has no published rows to invalidate the sheet.
                objectWillChange.send()
            }
            return
        }
        if !window.isSelectingTab { showWindowTabs() }
    }

    func showWindowTabs() {
        if let window = current.window, window.isSelectingTab {
            prepareCanvasForTabSelection()
            // The original tab can join a group without becoming key. Bind
            // its membership observer once AppKit finishes selecting it.
            if observedGroup !== window.tabGroup {
                DispatchQueue.main.async { [weak self] in self?.refresh() }
            }
        }
        syncVisibility()
        guard isVisible else { return }
        if Self.previousWorkspace === self {
            Self.previousWorkspace = nil
            workspaceReactivation &+= 1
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
            keyEquivalent: "s"
        )
        item.setImageIfDesired(systemSymbolName: "sidebar.left")
        menu.insertItem(item, at: 0)
        menu.insertItem(withTitle: "Compact Mode", action: #selector(showLightSidebar(_:)), keyEquivalent: "", at: 1)
        menu.insertItem(withTitle: "Project Workspace", action: #selector(showProjectWorkspace(_:)), keyEquivalent: "", at: 2)
        let switcher = menu.insertItem(withTitle: "Quick Switch Session…", action: #selector(showSessionSwitcher(_:)), keyEquivalent: "", at: 3)
        menu.insertItem(withTitle: "Session Canvas", action: #selector(toggleWorkspaceCanvas(_:)), keyEquivalent: "", at: 4)
        menu.items.prefix(5).forEach(InterfaceLanguageMenu.shared.register)
        menu.insertItem(.separator(), at: 5)
        return switcher
    }

    // A configured binding owns this key even when its action has no menu item.
    static func syncSidebarShortcut(_ config: Ghostty.Config, in menu: NSMenu?) {
        guard let item = menu?.items.first(where: { $0.action == #selector(toggleTerminalSidebar(_:)) }),
              let handle = config.config else { return }
        if let canvas = menu?.items.first(where: { $0.action == #selector(toggleWorkspaceCanvas(_:)) }),
           let shortcut = WorkspacePendingShortcut(key: "b", modifiers: [.command, .shift]) {
            canvas.keyEquivalent = ""
            canvas.keyEquivalentModifierMask = []
            if !shortcut.conflicts(in: config), NSApp.mainMenu.map({ !shortcut.conflicts(in: $0) }) ?? true {
                canvas.keyEquivalent = String(shortcut.key)
                canvas.keyEquivalentModifierMask = shortcut.modifiers
            }
        }
        let physicalKey = Ghostty.Input.Key.allCases.first { key in
            guard let code = key.keyCode else { return false }
            return KeyboardLayout.character(for: code, modifiers: .command) == "s"
        }
        let shortcut = Ghostty.Input.KeyEvent(
            key: physicalKey ?? .s, text: "s", mods: .super, unshiftedCodepoint: Unicode.Scalar("s").value
        )
        let conflict = shortcut.withCValue { ghostty_config_key_is_binding(handle, $0) }
        item.keyEquivalent = conflict ? "" : "s"
        item.keyEquivalentModifierMask = conflict ? [] : .command
    }

    var canShowSessionSwitcher: Bool {
        sidebar.isAvailable && window?.isKeyWindow == true && window?.attachedSheet == nil &&
            !commandPaletteIsShowing && !sidebar.showsAgentOverview && sidebar.toolRequest == nil && !sidebar.isSessionSwitcherActive &&
            sidebar.gitPreview == nil && !sidebar.showsServices &&
            (sidebar.canvas == nil || !WorkspaceServices.shared.protected)
    }

    @IBAction func showSessionSwitcher(_ sender: Any?) {
        if sidebar.canvas != nil { WorkspaceServices.shared.updateProtection() }
        guard canShowSessionSwitcher else { return }
        sidebar.sessionSwitcher = sidebar.sessionSearch(in: .shared)
    }

    @IBAction func toggleTerminalSidebar(_ sender: Any?) {
        guard sidebar.isAvailable else { return }
        if sender is NSMenuItem, let event = NSApp.currentEvent,
           event.type == .keyDown, event.modifierFlags.contains(.command) {
            guard !event.isARepeat else { return }
            (window as? TerminalWindow)?.consumeShortcutPress(event)
        }
        if sidebar.mode == .light {
            setLightTabPosition(sidebar.isVisible ? .top : .left)
            return
        }
        updateSidebars(visible: !sidebar.isVisible, mode: sidebar.mode)

        // Finish the reveal before the next tab activation can inherit both
        // terminal layouts. Let this action return before committing the frame.
        if sidebar.isVisible, let window, window.isKeyWindow, window.tabGroup != nil {
            DispatchQueue.main.async { [weak window, weak sidebar] in
                guard let window, window.isKeyWindow, sidebar?.mode == .workspace,
                      sidebar?.isPresented == true, window.contentView?.needsLayout == true else { return }
                CATransaction.flush()
            }
        }
    }

    func setLightTabPosition(_ position: TerminalTabPosition) {
        guard sidebar.isAvailable, sidebar.mode == .light else { return }
        sidebar.saveLightTabPosition(position)
        updateSidebars(visible: position == .left, mode: .light)
    }

    @IBAction func showLightSidebar(_ sender: Any?) {
        updateSidebars(visible: sidebar.lightTabPosition == .left, mode: .light, rememberMode: true)
    }

    @IBAction func showProjectWorkspace(_ sender: Any?) {
        updateSidebars(visible: true, mode: .workspace, rememberMode: true)
    }

    /// The window receiving Merge All Windows owns the resulting sidebar,
    /// even when AppKit has already selected one of the incoming tabs.
    func syncMergedSidebars() {
        updateSidebars(visible: sidebar.isVisible, mode: sidebar.mode)
    }

    private func updateSidebars(visible: Bool, mode: TerminalSidebarMode, rememberMode: Bool = false) {
        guard let window, sidebar.isAvailable else { return }
        sidebar.setMode(mode)
        if rememberMode { sidebar.saveMode() }
        sidebar.setVisible(visible)
        for tab in window.tabGroup?.windows ?? [] where tab !== window {
            guard let model = (tab.windowController as? TerminalController)?.sidebar, model.isAvailable else { continue }
            model.inheritLayout(from: sidebar)
        }
    }
}
