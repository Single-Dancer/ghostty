import AppKit
import Combine
import SwiftUI
import GhosttyKit

/// Both regular windows and the Little Terminal can return focus mid-press.
@MainActor
protocol TerminalShortcutWindow: NSWindow {
    var consumedShortcutKeys: Set<UInt16> { get set }
}

extension TerminalShortcutWindow {
    func consumeShortcutPress(_ event: NSEvent) {
        consumedShortcutKeys.insert(event.keyCode)
    }

    // Command releases arrive through SurfaceView's monitor instead of sendEvent.
    func consumeShortcutKeyContinuation(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown || event.type == .keyUp,
              consumedShortcutKeys.contains(event.keyCode) else { return false }
        if event.type == .keyDown && event.isARepeat { return true }
        // A fresh press supersedes a lost key-up, even if modifiers changed.
        consumedShortcutKeys.remove(event.keyCode)
        return event.type == .keyUp
    }

    func consumeTerminalShortcut(_ event: NSEvent) -> Bool {
        if consumeShortcutKeyContinuation(event) { return true }
        // Plain Escape can bypass key equivalents while the query field is waiting for focus.
        guard event.type == .keyDown, !event.isARepeat,
              event.keyCode == Ghostty.Input.Key.escape.keyCode,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
              let controller = windowController as? BaseTerminalController, controller.commandPaletteIsShowing,
              attachedSheet == nil, (controller as? TerminalController)?.sidebar.showsDisplayOptions != true,
              (firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }

        consumeShortcutPress(event)
        controller.commandPaletteIsShowing = false
        // toggleCommandPalette manually resigns the surface. A fast dismissal can
        // precede both the responder change and SwiftUI's presentation callback.
        if let surface = controller.focusedSurface, firstResponder === surface {
            controller.syncFocusToSurfaceTree()
        }
        return true
    }
}

/// The base class for all standalone, "normal" terminal windows. This sets the basic
/// style and configuration of the window based on the app configuration.
class TerminalWindow: NSWindow, TerminalShortcutWindow {
    /// Posted when a terminal window awakes from nib.
    static let terminalDidAwake = Notification.Name("TerminalWindowDidAwake")

    /// Posted when a terminal window will close
    static let terminalWillCloseNotification = Notification.Name("TerminalWindowWillClose")

    /// Posted before AppKit orders a background tab to the front.
    static let willSelectTab = Notification.Name("TerminalWindowWillSelectTab")
    private(set) var isSelectingTab = false

    /// This is the key in UserDefaults to use for the default `level` value. This is
    /// used by the manual float on top menu item feature.
    static let defaultLevelKey: String = "TerminalDefaultLevel"

    /// The view model for SwiftUI views
    private var viewModel = ViewModel()

    /// Reset split zoom button in titlebar
    private lazy var resetZoomAccessory = NSTitlebarAccessoryViewController()

    /// Update notification UI in titlebar
    private(set) lazy var updateAccessory = NSTitlebarAccessoryViewController()

    private let tabAccessory = TerminalTabAccessory()

    /// The configuration derived from the Ghostty config so we don't need to rely on references.
    private(set) var derivedConfig: DerivedConfig = .init()

    /// Sets up our tab context menu
    private var tabMenuObserver: NSObjectProtocol?

    private var consumingDisplayOptionsEscape = false
    var consumedShortcutKeys: Set<UInt16> = []

    /// Handles inline tab title editing for this host window.
    private(set) lazy var tabTitleEditor = TabTitleEditor(
        hostWindow: self,
        delegate: self
    )

    /// Whether this window supports the update accessory. If this is false, then views within this
    /// window should determine how to show update notifications.
    var supportsUpdateAccessory: Bool {
        // Native window supports it.
        true
    }

    /// Glass effect view for liquid glass background when transparency is enabled
    private var glassEffectView: NSView?
    var workspaceControls: WorkspaceGlassToolbar?
    var titlebarTransparencyBeforeGlass: Bool?

    /// Gets the terminal controller from the window controller.
    var terminalController: TerminalController? {
        windowController as? TerminalController
    }

    /// The color assigned to this window's tab. Setting this updates the tab color indicator
    /// and marks the window's restorable state as dirty.
    var tabColor: TerminalTabColor = .none {
        didSet {
            guard tabColor != oldValue else { return }
            tabAccessory.color = tabColor.displayColor
            invalidateRestorableState()
            WorkspaceRestore.shared?.changed()
        }
    }

    // MARK: NSWindow Overrides

    override var toolbar: NSToolbar? {
        didSet {
            DispatchQueue.main.async {
                // When we have a toolbar, our SwiftUI view needs to know for layout
                self.viewModel.hasToolbar = self.toolbar != nil
            }
        }
    }

    private var needsWindowButtons = false

    // Match the native and transparent terminal nibs, except for the three
    // window buttons. AppKit builds a separate view hierarchy for each of
    // them even when the window only exists as a background tab.
    static func makeDeferredTab(transparent: Bool) -> TerminalWindow {
        let rect = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = transparent
            ? TransparentTitlebarTerminalWindow(contentRect: rect, styleMask: .titled, backing: .buffered, defer: true)
            : TerminalWindow(contentRect: rect, styleMask: .titled, backing: .buffered, defer: true)
        window.needsWindowButtons = true
        window.isReleasedWhenClosed = false
        window.autorecalculatesKeyViewLoop = false
        window.title = "👻 Ghostty"
        return window
    }

    func installWindowButtons() {
        guard needsWindowButtons else { return }
        needsWindowButtons = false
        styleMask.formUnion([.closable, .miniaturizable, .resizable])
        if let delegate = NSApp.delegate as? AppDelegate, delegate.ghostty.config.macosWindowButtons == .hidden {
            hideWindowButtons()
        }
    }

    override func awakeFromNib() {
        configureTerminalWindow()
    }

    func configureTerminalWindow() {
        NotificationCenter.default.post(name: Self.terminalDidAwake, object: self)

        // This is fragile, but there doesn't seem to be an official API for customizing
        // native tab bar menus.
        tabMenuObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name(rawValue: "NSMenuWillOpenNotification"),
            object: nil,
            queue: .main
        ) { [weak self] n in
            guard let self, let menu = n.object as? NSMenu else { return }
            self.configureTabContextMenuIfNeeded(menu)
        }

        // This is required so that window restoration properly creates our tabs
        // again. I'm not sure why this is required. If you don't do this, then
        // tabs restore as separate windows.
        tabbingMode = .preferred
        DispatchQueue.main.async {
            self.tabbingMode = .automatic
        }

        // All new windows are based on the app config at the time of creation.
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return }
        let config = appDelegate.ghostty.config

        // Setup our initial config
        derivedConfig = .init(config)

        // If there is a hardcoded title in the configuration, we set that
        // immediately. Future `set_title` apprt actions will override this
        // if necessary but this ensures our window loads with the proper
        // title immediately rather than on another event loop tick (see #5934)
        if let title = derivedConfig.title {
            self.title = title
        }

        // If window decorations are disabled, remove our title
        if !config.windowDecorations { styleMask.remove(.titled) }

        // NOTE: setInitialWindowPosition is NOT called here because subclass
        // awakeFromNib may add decorations (e.g. toolbar for tabs style) that
        // change the frame. It is called from TerminalController.windowDidLoad
        // after the window is fully set up.

        // If our traffic buttons should be hidden, then hide them
        if config.macosWindowButtons == .hidden {
            hideWindowButtons()
        }

        if terminalController?.deferredContent != true {
            installTitlebarAccessories()
        }

        // Setup the accessory view for tabs that shows our keyboard shortcuts,
        // zoomed state, etc. Note I tried to use SwiftUI here but ran into issues
        // where buttons were not clickable on macOS 15.
        tab.accessoryView = tabAccessory

        // Get our saved level
        level = UserDefaults.ghostty.value(forKey: Self.defaultLevelKey) as? NSWindow.Level ?? .normal
    }

    func installTitlebarAccessories() {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return }
        // Create our reset zoom titlebar accessory. We have to have a title
        // to do this or AppKit triggers an assertion.
        if styleMask.contains(.titled) {
            resetZoomAccessory.layoutAttribute = .right
            resetZoomAccessory.view = NSHostingView(rootView: ResetZoomAccessoryView(
                viewModel: viewModel,
                action: { [weak self] in
                    guard let self else { return }
                    self.terminalController?.splitZoom(self)
                }).interfaceLanguage())
            if !titlebarAccessoryViewControllers.contains(where: isTabBar) {
                addTitlebarAccessoryViewController(resetZoomAccessory)
            }
            resetZoomAccessory.view.translatesAutoresizingMaskIntoConstraints = false

            // Create update notification accessory
            if supportsUpdateAccessory {
                updateAccessory.layoutAttribute = .right
                updateAccessory.view = NonDraggableHostingView(rootView: UpdateAccessoryView(
                    viewModel: viewModel,
                    model: appDelegate.updateViewModel
                ).interfaceLanguage())
                addTitlebarAccessoryViewController(updateAccessory)
                updateAccessory.view.translatesAutoresizingMaskIntoConstraints = false
            }
        }
    }

    // Both of these must be true for windows without decorations to be able to
    // still become key/main and receive events.
    override var canBecomeKey: Bool { return true }
    override var canBecomeMain: Bool { return true }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // AppKit stops updating tab commands once their titles differ from
        // the launch language. Keep its validation, then use this window's state.
        let enabled = super.validateMenuItem(menuItem)
        InterfaceLanguageMenu.shared.updateTabToggle(menuItem, for: self)
        return enabled
    }

    // A pending tab or split focus restoration must not route keystrokes into
    // the covered terminal while the user is reviewing a file.
    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if let surface = responder as? Ghostty.SurfaceView, let owner = terminalController {
            let sidebar = owner.sidebar
            if sidebar.gitPreview != nil || sidebar.showsServices { return false }
            if let canvas = sidebar.canvas, canvas.inline?.surface !== surface { return false }
            if sidebar.canvasInput != nil, !owner.workspaceFocus.accepts(surface.id) { return false }
        }
        // SwiftUI can remove the focused field or diff when changing panes.
        // Keep the preview's shortcuts available while the next pane loads.
        if responder == nil || responder === self,
           let host = terminalController?.terminalViewContainer?.focusedGitPreviewHost, firstResponder !== host {
            return super.makeFirstResponder(host)
        }
        let previous = firstResponder as? Ghostty.SurfaceView
        let accepted = super.makeFirstResponder(responder)
        // A native click can reverse a sidebar selection before SwiftUI sees
        // either change. Menu actions need the accepted split immediately.
        if accepted, let previous, let surface = responder as? Ghostty.SurfaceView,
           previous !== surface, firstResponder === surface,
           let controller = terminalController, controller.focusedSurface === previous,
           !controller.workspaceFocus.isSelecting, !controller.commandPaletteIsShowing, attachedSheet == nil,
           tabGroup?.selectedWindow == nil || tabGroup?.selectedWindow === self,
           previous.window === self, surface.window === self,
           !previous.isHiddenOrHasHiddenAncestor, !surface.isHiddenOrHasHiddenAncestor,
           controller.surfaceTree.contains(previous), controller.surfaceTree.contains(surface) {
            controller.focusedSurfaceDidChange(to: surface)
        }
        if accepted, responder is WorkspaceDiffDocument,
           let review = terminalController?.sidebar.gitPreview, review.focus != .code {
            review.focus = .code
        }
        return accepted
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if consumeTerminalShortcut(event) { return true }
        if consumeServicesClose(event) || openCanvasSelection(event) { return true }
        if terminalController?.handlePreviewShortcut(event) == true {
            consumeShortcutPress(event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if consumeDisplayOptionsEscape(event) || consumeTerminalShortcut(event) || consumeServicesClose(event) { return }
        if openCanvasSelection(event) || handleTimelineKey(event) { return }
        if event.type == .keyDown, terminalController?.sidebar.showsServices == true, attachedSheet == nil,
           event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
           event.keyCode == Ghostty.Input.Key.escape.keyCode, terminalController?.sidebar.showsDisplayOptions == false,
           (firstResponder as? NSTextInputClient)?.hasMarkedText() != true {
            consumeShortcutPress(event)
            terminalController?.sidebar.closeServices()
            return
        }
        if event.type == .keyDown, terminalController?.handlePreviewKey(event) == true {
            if event.keyCode == Ghostty.Input.Key.escape.keyCode { consumeShortcutPress(event) }
            return
        }
        if tabTitleEditor.handleMouseDown(event) {
            return
        }

        if tabTitleEditor.handleRightMouseDown(event) {
            return
        }

        super.sendEvent(event)
    }

    // Native tabs have separate responder chains. Switching tabs while a
    // shortcut is held must not deliver its repeats or release to another PTY.
    func consumeCanvasShortcut(_ event: NSEvent) {
        consumeShortcutPress(event)
        for case let tab as TerminalWindow in tabGroup?.windows ?? [] where tab !== self {
            tab.consumeShortcutPress(event)
        }
    }

    private func openCanvasSelection(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 36, attachedSheet == nil,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .control],
              let canvas = terminalController?.sidebar.canvas, let target = canvas.selected,
              firstResponder === canvas.inputView || firstResponder === canvas.inline?.surface,
              !target.hasMarkedText(), target.surfaceModel?.keyIsBinding(event.ghosttyKeyEvent(GHOSTTY_ACTION_PRESS)) == nil
        else { return false }
        consumeCanvasShortcut(event)
        if !event.isARepeat { canvas.openFullTerminal() }
        return true
    }

    private func consumeServicesClose(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, attachedSheet == nil,
              let sidebar = terminalController?.sidebar, sidebar.showsServices, !sidebar.showsDisplayOptions,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "w" else { return false }
        consumeShortcutPress(event)
        if !event.isARepeat { sidebar.closeServices() }
        return true
    }

    // The terminal can remain first responder behind a titlebar popover. Kitty
    // clients see key releases, so consume the entire press that dismissed it.
    func consumeDisplayOptionsEscape(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown || event.type == .keyUp,
              event.keyCode == Ghostty.Input.Key.escape.keyCode else { return false }
        if event.type == .keyUp {
            defer { consumingDisplayOptionsEscape = false }
            return consumingDisplayOptionsEscape
        }
        if event.isARepeat { return consumingDisplayOptionsEscape }

        // A fresh press is independent even if AppKit lost the previous key-up.
        consumingDisplayOptionsEscape = false
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
              let sidebar = terminalController?.sidebar, sidebar.showsDisplayOptions else { return false }
        consumingDisplayOptionsEscape = true
        sidebar.showsDisplayOptions = false
        return true
    }

    override func close() {
        tabTitleEditor.finishEditing(commit: true)
        // AppKit can detach the closing tab before windowWillClose. Capture
        // membership now, but let AppKit decide which surviving tab to show.
        let survivors = terminalController?.sidebar.canvasReturnTabs ?? []
        NotificationCenter.default.post(name: Self.terminalWillCloseNotification, object: self)
        super.close()
        guard let selected = survivors.first(where: { $0.tabGroup?.selectedWindow === $0 }) ??
                (survivors.count == 1 ? survivors.first : nil), selected.contentView != nil else { return }
        selected.terminalController?.sidebar.openCanvas()
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        guard let selected = tabGroup?.selectedWindow, selected !== self, !isSelectingTab else {
            super.makeKeyAndOrderFront(sender)
            return
        }

        // AppKit may resize and display a restored tab before sending key,
        // main and occlusion notifications. Prepare only the incoming window.
        isSelectingTab = true
        defer { isSelectingTab = false }
        // Let AppKit adopt the outgoing tab's current size during selection.
        installWindowButtons()
        terminalController?.sidebar.showWindowTabs()
        NotificationCenter.default.post(name: Self.willSelectTab, object: self)
        super.makeKeyAndOrderFront(sender)
    }

    override func becomeKey() {
        super.becomeKey()
        resetZoomTabButton.contentTintColor = .controlAccentColor
    }

    override func resignKey() {
        super.resignKey()
        consumingDisplayOptionsEscape = false
        resetZoomTabButton.contentTintColor = .secondaryLabelColor
        tabTitleEditor.finishEditing(commit: true)
    }

    override func becomeMain() {
        super.becomeMain()

        // Its possible we miss the accessory titlebar call so we check again
        // whenever the window becomes main. Both of these are idempotent.
        if tabBarView != nil {
            tabBarDidAppear()
        } else {
            tabBarDidDisappear()
        }
        viewModel.isMainWindow = true
        if titlebarTransparencyBeforeGlass == false { syncWorkspaceTabTitle() }
    }

    override func resignMain() {
        super.resignMain()
        viewModel.isMainWindow = false
        if titlebarTransparencyBeforeGlass == false { syncWorkspaceTabTitle() }
    }

    @discardableResult
    func beginInlineTabTitleEdit(for targetWindow: NSWindow) -> Bool {
        guard terminalController?.sidebar.isVisible != true else { return false }
        return tabTitleEditor.beginEditing(for: targetWindow)
    }

    @objc private func renameTabFromContextMenu(_ sender: NSMenuItem) {
        let targetWindow = sender.representedObject as? NSWindow ?? self
        if beginInlineTabTitleEdit(for: targetWindow) {
            return
        }

        guard let targetController = targetWindow.windowController as? BaseTerminalController else { return }
        targetController.promptTabTitle()
    }

    override func mergeAllWindows(_ sender: Any?) {
        super.mergeAllWindows(sender)
        terminalController?.syncMergedSidebars()

        // AppKit can add more tabs on the next run loop (issue #1902). Re-read
        // the current settings only if the receiver is still in that group.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak group = tabGroup] in
            guard let self else { return }
            if let group, tabGroup === group { terminalController?.syncMergedSidebars() }
            terminalController?.relabelTabs()
        }
    }

    override func addTitlebarAccessoryViewController(_ childViewController: NSTitlebarAccessoryViewController) {
        super.addTitlebarAccessoryViewController(childViewController)

        // Tab bar is attached as a titlebar accessory view controller (layout bottom). We
        // can detect when it is shown or hidden by overriding add/remove and searching for
        // it. This has been verified to work on macOS 12 to 26
        if isTabBar(childViewController) {
            childViewController.identifier = Self.tabBarIdentifier
            tabBarDidAppear()
        }
    }

    override func removeTitlebarAccessoryViewController(at index: Int) {
        if let childViewController = titlebarAccessoryViewControllers[safe: index], isTabBar(childViewController) {
            tabBarDidDisappear()
        }

        super.removeTitlebarAccessoryViewController(at: index)
    }

    // MARK: Tab Bar

    /// This identifier is attached to the tab bar view controller when we detect it being
    /// added.
    static let tabBarIdentifier: NSUserInterfaceItemIdentifier = .init("_ghosttyTabBar")

    func isTabBar(_ childViewController: NSTitlebarAccessoryViewController) -> Bool {
        if childViewController.identifier == nil {
            // The good case
            if childViewController.view.contains(className: "NSTabBar") {
                return true
            }

            // When a new window is attached to an existing tab group, AppKit adds
            // an empty NSView as an accessory view and adds the tab bar later. If
            // we're at the bottom and are a single NSView we assume its a tab bar.
            if childViewController.layoutAttribute == .bottom &&
                childViewController.view.className == "NSView" &&
                childViewController.view.subviews.isEmpty {
                return true
            }

            return false
        }

        // View controllers should be tagged with this as soon as possible to
        // increase our accuracy. We do this manually.
        return childViewController.identifier == Self.tabBarIdentifier
    }

    func syncSidebarTabBar() {
        guard styleMask.contains(.titled), let sidebar = terminalController?.sidebar, sidebar.isAvailable else { return }
        // Native tab context menus target even the unselected windows.
        if WorkspaceRestore.enabled, !sidebar.isVisible {
            for case let tab as TerminalWindow in tabbedWindows ?? [] {
                tab.installWindowButtons()
            }
        }
        for accessory in titlebarAccessoryViewControllers where isTabBar(accessory) {
            accessory.isHidden = sidebar.isVisible
        }
    }

    private func tabBarDidAppear() {
        syncSidebarTabBar()

        // Remove our reset zoom accessory. For some reason having a SwiftUI
        // titlebar accessory causes our content view scaling to be wrong.
        // Removing it fixes it, we just need to remember to add it again later.
        if let idx = titlebarAccessoryViewControllers.firstIndex(of: resetZoomAccessory) {
            removeTitlebarAccessoryViewController(at: idx)
        }

        // We don't need to do this with the update accessory. I don't know why but
        // everything works fine.
    }

    private func tabBarDidDisappear() {
        if styleMask.contains(.titled), resetZoomAccessory.isViewLoaded {
            if titlebarAccessoryViewControllers.firstIndex(of: resetZoomAccessory) == nil {
                addTitlebarAccessoryViewController(resetZoomAccessory)
            }
        }
    }

    // MARK: Tab Key Equivalents

    private var shortcutWasKey = false
    var keyEquivalent: String? {
        didSet {
            // Most siblings keep both their shortcut and color during a tab switch.
            guard oldValue != keyEquivalent || shortcutWasKey != isKeyWindow else { return }
            shortcutWasKey = isKeyWindow
            // A focus change can affect the color without changing the width.
            defer {
                if oldValue != keyEquivalent { tabAccessory.updateSize() }
            }
            guard let keyEquivalent else {
                tabAccessory.label.attributedStringValue = NSAttributedString()
                return
            }

            tabAccessory.label.attributedStringValue = NSAttributedString(
                string: "\(keyEquivalent) ",
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                    .foregroundColor: isKeyWindow ? NSColor.labelColor : NSColor.secondaryLabelColor,
                ])
        }
    }

    // MARK: Surface Zoom

    /// Set to true if a surface is currently zoomed to show the reset zoom button.
    var surfaceIsZoomed: Bool = false {
        didSet {
            tabAccessory.resetButton = surfaceIsZoomed ? resetZoomTabButton : nil

            DispatchQueue.main.async {
                self.viewModel.isSurfaceZoomed = self.surfaceIsZoomed
            }
        }
    }

    private lazy var resetZoomTabButton: NSButton = generateResetZoomButton()
    private var languageObservation: AnyCancellable?

    private func generateResetZoomButton() -> NSButton {
        let button = NSButton()
        button.target = terminalController
        button.action = #selector(TerminalController.splitZoom(_:))
        button.bezelStyle = .accessoryBarAction
        button.showsBorderOnlyWhileMouseInside = true
        button.controlSize = .small
        button.imagePosition = .imageOnly
        button.allowsExpansionToolTips = true
        languageObservation = InterfaceLanguageStore.shared.observe { [weak button] in
            button?.toolTip = localized("Reset Zoom")
        }
        button.contentTintColor = isMainWindow ? .controlAccentColor : .secondaryLabelColor
        button.state = .on
        button.image = NSImage(named: "ResetZoom")
        return button
    }

    // MARK: Title Text

    override var title: String {
        didSet {
            // Whenever we change the window title we must also update our
            // tab title if we're using custom fonts.
            tab.attributedTitle = attributedTitle
            guard title != oldValue else { return }

            terminalController?.sidebar.current.title = title
            syncWindowTitleAppearance()
        }
    }

    // Used to set the titlebar font.
    var titlebarFont: NSFont? {
        didSet {
            let font = titlebarFont ?? NSFont.titleBarFont(ofSize: NSFont.systemFontSize)
            tab.attributedTitle = attributedTitle

            // We need to call this every time the font is set,
            // after entering or exiting fullscreen, or other cases,
            // AppKit will reset the font.
            syncWindowTitleAppearance(font: font)
        }
    }

    // Find the array of NSTextField responsible for displaying the titlebar's title.
    // In fullscreen mode, there'll be two of them.
    private var titlebarTextFields: [NSTextField] {
        guard let titlebar = titlebarContainer?.firstDescendant(withClassName: "NSTitlebarView") else { return [] }
        // In a regular window the title is a direct child. Walking through
        // every native tab and its accessories on each frame change is costly.
        if styleMask.contains(.fullScreen) {
            return titlebar.descendants(withClassName: "NSTextField")
                .filter { $0.superview?.className == "NSTitlebarView" }
                .compactMap { $0 as? NSTextField }
        }
        return titlebar.subviews.compactMap { view in
            view.className == "NSTextField" ? view as? NSTextField : nil
        }
    }

    weak var workspaceContextView: NSView?
    weak var displayOptionsView: NSView?

    private var workspaceTitleAccessories: [NSView] {
        [workspaceContextView, displayOptionsView].compactMap { $0 }
    }

    // Track frame changes of both the title and the workspace accessory.
    private var titlebarTextFieldFrameCancellables = Set<AnyCancellable>()

    func syncWorkspaceTabTitle() {
        guard self is TransparentTitlebarTerminalWindow, titlebarFont == nil else { return }
        let styled = attributedTitle
        if tab.attributedTitle != styled { tab.attributedTitle = styled }
    }

    // Return a styled representation of our title property.
    var attributedTitle: NSAttributedString? {
        guard let titlebarFont else {
            // Preserve the native selected title. On a transparent titlebar
            // AppKit renders inactive tabs dimmer than on the original material.
            guard !isMainWindow, titlebarTransparencyBeforeGlass == false, self is TransparentTitlebarTerminalWindow,
                  terminalController?.sidebar.mode == .workspace else { return nil }
            return NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.windowFrameTextColor])
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: titlebarFont,
            .foregroundColor: isKeyWindow ? NSColor.labelColor : NSColor.secondaryLabelColor,
        ]
        return NSAttributedString(string: title, attributes: attributes)
    }

    var titlebarContainer: NSView? {
        // If we aren't fullscreen then the titlebar container is part of our window.
        if !styleMask.contains(.fullScreen) {
            return contentView?.firstViewFromRoot(withClassName: "NSTitlebarContainerView")
        }

        // If we are fullscreen, the titlebar container view is part of a separate
        // "fullscreen window", we need to find the window and then get the view.
        for window in NSApplication.shared.windows {
            // This is the private window class that contains the toolbar
            guard window.className == "NSToolbarFullScreenWindow" else { continue }

            // The parent will match our window. This is used to filter the correct
            // fullscreen window if we have multiple.
            guard window.parent == self else { continue }

            return window.contentView?.firstViewFromRoot(withClassName: "NSTitlebarContainerView")
        }

        return nil
    }

    // MARK: Positioning And Styling

    /// Update titlebarTextField's size and font
    func syncWindowTitleAppearance(font: NSFont? = nil) {
        if let font {
            titlebarTextFields.forEach { $0.font = font }
        }

        titlebarTextFieldFrameCancellables.removeAll()

        // AppKit moves the container (not the hosting view) when the context
        // or a neighboring accessory such as the zoom button changes size.
        for container in workspaceTitleAccessories.compactMap(\.superview) {
            container.postsFrameChangedNotifications = true
            NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: container)
                .sink { [weak self] _ in self?.syncWindowTitleAppearance() }
                .store(in: &titlebarTextFieldFrameCancellables)
        }

        // macOS 15 doesn't seem to need to adjust the frame.
        //
        // When using custom font, we always expand the frame to
        // show the text properly.
        //
        // AppKit will relayout the frame when the font changes, that's
        // why we need this hack in the first place.
        guard needsCustomTitleSize || workspaceTitleAccessories.contains(where: { $0.frame.width > 0 }) else {
            return
        }

        let fields = titlebarTextFields
        fields.forEach { field in
            setWindowTitleFrameSize(field)
        }

        // We need to observe changes to make the frame correct in some cases:
        //
        // 1. Entering fullscreen mode.
        //    > Updating the frame when it's hidden doesn't seem to work.
        // 2. Exiting fullscreen mode.
        // 3. Resizing the window.
        // 3. Maybe more...

        fields.forEach { field in
            field.postsFrameChangedNotifications = true
            NotificationCenter.default
                .publisher(for: NSView.frameDidChangeNotification, object: field)
                .compactMap { $0.object as? NSTextField }
                .sink { [weak self] in
                    self?.setWindowTitleFrameSize($0)
                }
                .store(in: &titlebarTextFieldFrameCancellables)
        }
    }

    private var needsCustomTitleSize: Bool {
        if #available(macOS 26.0, *) { return titlebarFont != nil }
        return false
    }

    private func setWindowTitleFrameSize(_ textfield: NSTextField) {
        guard let superview = textfield.superview else { return }

        var properSize = textfield.frame.size
        if needsCustomTitleSize {
            // Leave room for the window controls and vertically center fixed-width fonts.
            let fittingSize = textfield.sizeThatFits(superview.bounds.insetBy(dx: 92/2 + 6, dy: 0).size)
            properSize = CGSize(width: fittingSize.width, height: fittingSize.height * 1.1)
        }
        for accessory in workspaceTitleAccessories where accessory.window === superview.window && accessory.frame.width > 0 {
            let edge = accessory.convert(accessory.bounds, to: superview).minX
            properSize.width = min(properSize.width, max(0, edge - textfield.frame.minX - 10))
        }

        guard textfield.frame.size != properSize else { return }
        textfield.frame.size = properSize
    }

    /// This is called by the controller when there is a need to reset the window appearance.
    func syncAppearance(_ surfaceConfig: Ghostty.SurfaceView.DerivedConfig) {
        // If our window is not visible, then we do nothing. Some things such as blurring
        // have no effect if the window is not visible. Ultimately, we'll have this called
        // at some point when a surface becomes focused.
        guard isVisible else { return }
        defer { updateColorSchemeForSurfaceTree() }

        // Basic properties
        appearance = surfaceConfig.windowAppearance
        hasShadow = surfaceConfig.macosWindowShadow

        // Window transparency only takes effect if our window is not native fullscreen.
        // In native fullscreen we disable transparency/opacity because the background
        // becomes gray and widgets show through.
        //
        // Also check if the user has overridden transparency to be fully opaque.
        let forceOpaque = terminalController?.isBackgroundOpaque ?? false
        if !styleMask.contains(.fullScreen) &&
            !forceOpaque &&
            (surfaceConfig.backgroundOpacity < 1 || surfaceConfig.backgroundBlur.isGlassStyle ||
             terminalController?.sidebar.usesGlass == true) {
            isOpaque = false

            // This is weird, but we don't use ".clear" because this creates a look that
            // matches Terminal.app much more closer. This lets users transition from
            // Terminal.app more easily.
            backgroundColor = .white.withAlphaComponent(0.001)

            // We don't need to set blur when using glass
            if !surfaceConfig.backgroundBlur.isGlassStyle, let appDelegate = NSApp.delegate as? AppDelegate {
                ghostty_set_window_background_blur(
                    appDelegate.ghostty.app,
                    Unmanaged.passUnretained(self).toOpaque())
            }
        } else {
            isOpaque = true

            let backgroundColor = preferredBackgroundColor ?? NSColor(surfaceConfig.backgroundColor)
            self.backgroundColor = backgroundColor.withAlphaComponent(1)
        }
    }

    /// The preferred window background color. The current window background color may not be set
    /// to this, since this is dynamic based on the state of the surface tree.
    ///
    /// This background color will include alpha transparency if set. If the caller doesn't want that,
    /// change the alpha channel again manually.
    var preferredBackgroundColor: NSColor? {
        if let terminalController, !terminalController.surfaceTree.isEmpty {
            let surface: Ghostty.SurfaceView?

            // If our focused surface borders the top then we prefer its background color
            if let focusedSurface = terminalController.focusedSurface,
               let treeRoot = terminalController.surfaceTree.root,
               let focusedNode = treeRoot.node(view: focusedSurface),
               treeRoot.spatial().doesBorder(side: .up, from: focusedNode) {
                surface = focusedSurface
            } else {
                // If it doesn't border the top, we use the top-left leaf
                surface = terminalController.surfaceTree.root?.leftmostLeaf()
            }

            if let surface {
                let backgroundColor = surface.backgroundColor ?? surface.derivedConfig.backgroundColor
                let alpha = surface.derivedConfig.backgroundOpacity.clamped(to: 0.001...1)
                return NSColor(backgroundColor).withAlphaComponent(alpha)
            }
        }

        let alpha = derivedConfig.backgroundOpacity.clamped(to: 0.001...1)
        return derivedConfig.backgroundColor.withAlphaComponent(alpha)
    }

    func updateColorSchemeForSurfaceTree() {
        terminalController?.updateColorSchemeForSurfaceTree()
    }

    func setInitialWindowPosition(x: Int16?, y: Int16?) -> Bool {
        // If we don't have an X/Y then we try to use the previously saved window pos.
        guard let x = x, let y = y else {
            return false
        }

        // Prefer the screen our window is being placed on otherwise our primary screen.
        guard let screen = screen ?? NSScreen.screens.first else {
            return false
        }

        // Convert top-left coordinates to bottom-left origin using our utility extension
        let origin = screen.origin(
            fromTopLeftOffsetX: CGFloat(x),
            offsetY: CGFloat(y),
            windowSize: frame.size)

        // Clamp the origin to ensure the window stays fully visible on screen
        var safeOrigin = origin
        let vf = screen.visibleFrame
        safeOrigin.x = min(max(safeOrigin.x, vf.minX), vf.maxX - frame.width)
        safeOrigin.y = min(max(safeOrigin.y, vf.minY), vf.maxY - frame.height)

        setFrameOrigin(safeOrigin)
        return true
    }

    private func hideWindowButtons() {
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    deinit {
        if let observer = tabMenuObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: Config

    struct DerivedConfig {
        let title: String?
        let backgroundBlur: Ghostty.Config.BackgroundBlur
        let backgroundColor: NSColor
        let backgroundOpacity: Double
        let macosWindowButtons: Ghostty.MacOSWindowButtons
        let macosTitlebarStyle: Ghostty.Config.MacOSTitlebarStyle
        let windowCornerRadius: CGFloat

        init() {
            self.title = nil
            self.backgroundColor = NSColor.windowBackgroundColor
            self.backgroundOpacity = 1
            self.macosWindowButtons = .visible
            self.backgroundBlur = .disabled
            self.macosTitlebarStyle = .default
            self.windowCornerRadius = 16
        }

        init(_ config: Ghostty.Config) {
            self.title = config.title
            self.backgroundColor = NSColor(config.backgroundColor)
            self.backgroundOpacity = config.backgroundOpacity
            self.macosWindowButtons = config.macosWindowButtons
            self.backgroundBlur = config.backgroundBlur
            self.macosTitlebarStyle = config.macosTitlebarStyle

            // Set corner radius based on macos-titlebar-style
            // Native, transparent, and hidden styles use 16pt radius
            // Tabs style uses 20pt radius
            switch config.macosTitlebarStyle {
            case .tabs:
                self.windowCornerRadius = 20
            default:
                self.windowCornerRadius = 16
            }
        }
    }
}

// MARK: SwiftUI View

extension TerminalWindow {
    class ViewModel: ObservableObject {
        @Published var isSurfaceZoomed: Bool = false
        @Published var hasToolbar: Bool = false
        @Published var isMainWindow: Bool = true

        /// Calculates the top padding based on toolbar visibility and macOS version
        fileprivate var accessoryTopPadding: CGFloat {
            if #available(macOS 26.0, *) {
                return hasToolbar ? 10 : 5
            } else {
                return hasToolbar ? 9 : 4
            }
        }
    }

    struct ResetZoomAccessoryView: View {
        @ObservedObject var viewModel: ViewModel
        let action: () -> Void

        var body: some View {
            if viewModel.isSurfaceZoomed {
                VStack {
                    Button(action: action) {
                        Image("ResetZoom")
                            .foregroundColor(viewModel.isMainWindow ? .accentColor : .secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.feedback)
                    .help("Reset Split Zoom")
                    Spacer()
                }
                // With a toolbar, the window title is taller, so we need more padding
                // to properly align.
                .padding(.top, viewModel.accessoryTopPadding)
                // We always need space at the end of the titlebar
                .padding(.trailing, 10)
            }
        }
    }

    /// A pill-shaped button that displays update status and provides access to update actions.
    struct UpdateAccessoryView: View {
        @ObservedObject var viewModel: ViewModel
        @ObservedObject var model: UpdateViewModel

        var body: some View {
            // We use the same top/trailing padding so that it hugs the same.
            UpdatePill(model: model, allowsCompactLabel: true)
                .padding(.top, viewModel.accessoryTopPadding)
                .padding(.trailing, viewModel.accessoryTopPadding)
        }
    }

}

/// AppKit moves the whole tab strip between windows. Size each accessory
/// directly so moving it doesn't rebuild a stack of constraints per tab.
private final class TerminalTabAccessory: NSView {
    private let dot: CGFloat = 6
    private let spacing: CGFloat = 4
    private let buttonSize: CGFloat = 20
    let label = NSTextField(labelWithAttributedString: NSAttributedString())
    var color: NSColor? {
        didSet { needsDisplay = true }
    }

    // The inline title editor temporarily hides controls. Only a zoom
    // change should add or remove the space reserved for the button.
    var resetButton: NSButton? {
        didSet {
            guard resetButton !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let resetButton { addSubview(resetButton) }
            updateSize()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        setContentCompressionResistancePriority(.windowSizeStayPut, for: .horizontal)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic tab accessory") }

    func updateSize() {
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private var buttonWidth: CGFloat { resetButton == nil ? 0 : spacing + buttonSize }

    override var intrinsicContentSize: NSSize {
        let text = label.intrinsicContentSize
        return NSSize(width: dot + spacing + text.width + buttonWidth,
                      height: max(text.height, resetButton == nil ? dot : buttonSize))
    }

    override func layout() {
        super.layout()
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let height = label.intrinsicContentSize.height
        let rect = NSRect(x: rtl ? buttonWidth : dot + spacing, y: bounds.midY - height / 2,
                          width: max(0, bounds.width - dot - spacing - buttonWidth), height: height)
        // NSTextField draws outside its alignment rect on both sides.
        label.frame = label.frame(forAlignmentRect: rect)
        resetButton?.frame = NSRect(x: rtl ? 0 : bounds.maxX - buttonSize, y: bounds.midY - buttonSize / 2,
                                    width: buttonSize, height: buttonSize)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let color else { return }
        color.setFill()
        let x = userInterfaceLayoutDirection == .rightToLeft ? bounds.maxX - dot : 0
        NSBezierPath(ovalIn: NSRect(x: x, y: bounds.midY - dot / 2, width: dot, height: dot)).fill()
    }
}

// MARK: - Tab Context Menu

extension TerminalWindow {
    private static let closeTabsOnRightMenuItemIdentifier = NSUserInterfaceItemIdentifier("com.mitchellh.ghostty.closeTabsOnTheRightMenuItem")
    private static let changeTitleMenuItemIdentifier = NSUserInterfaceItemIdentifier("com.mitchellh.ghostty.changeTitleMenuItem")
    private static let tabColorSeparatorIdentifier = NSUserInterfaceItemIdentifier("com.mitchellh.ghostty.tabColorSeparator")

    private static let tabColorPaletteIdentifier = NSUserInterfaceItemIdentifier("com.mitchellh.ghostty.tabColorPalette")

    func configureTabContextMenuIfNeeded(_ menu: NSMenu) {
        guard isTabContextMenu(menu) else { return }
        InterfaceLanguageMenu.shared.localizeTabContextMenu(menu, for: self)

        // Get the target from an existing menu item. The native tab context menu items
        // target the specific window/controller that was right-clicked, not the focused one.
        // We need to use that same target so validation and action use the correct tab.
        let targetController = menu.items
            .first { $0.action == NSSelectorFromString("performClose:") }
            .flatMap { $0.target as? NSWindow }
            .flatMap { $0.windowController as? TerminalController }

        // Close tabs to the right
        let item = NSMenuItem(title: localized("Close Tabs to the Right"), action: #selector(TerminalController.closeTabsOnTheRight(_:)), keyEquivalent: "")
        item.identifier = Self.closeTabsOnRightMenuItemIdentifier
        item.target = targetController
        item.setImageIfDesired(systemSymbolName: "xmark")
        if menu.insertItem(item, after: NSSelectorFromString("performCloseOtherTabs:")) == nil,
           menu.insertItem(item, after: NSSelectorFromString("performClose:")) == nil {
            menu.addItem(item)
        }

        // Other close items should have the xmark to match Safari on macOS 26
        for menuItem in menu.items {
            if menuItem.action == NSSelectorFromString("performClose:") ||
                menuItem.action == NSSelectorFromString("performCloseOtherTabs:") {
                menuItem.setImageIfDesired(systemSymbolName: "xmark")
            }
        }

        appendTabModifierSection(to: menu, target: targetController)
    }

    private func isTabContextMenu(_ menu: NSMenu) -> Bool {
        guard NSApp.keyWindow === self else { return false }

        // These selectors must all exist for it to be a tab context menu.
        let requiredSelectors: Set<String> = [
            "performClose:",
            "performCloseOtherTabs:",
            "moveTabToNewWindow:",
            "toggleTabOverview:"
        ]

        let selectorNames = Set(menu.items.compactMap { $0.action }.map { NSStringFromSelector($0) })
        return requiredSelectors.isSubset(of: selectorNames)
    }

    private func appendTabModifierSection(to menu: NSMenu, target: TerminalController?) {
        menu.removeItems(withIdentifiers: [
            Self.tabColorSeparatorIdentifier,
            Self.changeTitleMenuItemIdentifier,
            Self.tabColorPaletteIdentifier
        ])

        let separator = NSMenuItem.separator()
        separator.identifier = Self.tabColorSeparatorIdentifier
        menu.addItem(separator)

        // Rename Tab...
        let changeTitleItem = NSMenuItem(title: localized("Rename Tab..."), action: #selector(TerminalWindow.renameTabFromContextMenu(_:)), keyEquivalent: "")
        changeTitleItem.identifier = Self.changeTitleMenuItemIdentifier
        changeTitleItem.target = self
        changeTitleItem.representedObject = target?.window
        changeTitleItem.setImageIfDesired(systemSymbolName: "pencil.line")
        menu.addItem(changeTitleItem)

        let paletteItem = NSMenuItem()
        paletteItem.identifier = Self.tabColorPaletteIdentifier
        paletteItem.view = makeTabColorPaletteView(
            selectedColor: (target?.window as? TerminalWindow)?.tabColor ?? .none
        ) { [weak target] color in
            (target?.window as? TerminalWindow)?.tabColor = color
        }
        menu.addItem(paletteItem)
    }
}

private func makeTabColorPaletteView(
    selectedColor: TerminalTabColor,
    selectionHandler: @escaping (TerminalTabColor) -> Void
) -> NSView {
    let hostingView = NSHostingView(rootView: TabColorMenuView(
        selectedColor: selectedColor,
        onSelect: selectionHandler
    ).interfaceLanguage())
    hostingView.frame.size = hostingView.intrinsicContentSize
    return hostingView
}

// MARK: - Inline Tab Title Editing

extension TerminalWindow: TabTitleEditorDelegate {
    func tabTitleEditor(
        _ editor: TabTitleEditor,
        canRenameTabFor targetWindow: NSWindow
    ) -> Bool {
        targetWindow.windowController is BaseTerminalController
    }

    func tabTitleEditor(
        _ editor: TabTitleEditor,
        titleFor targetWindow: NSWindow
    ) -> String {
        guard let targetController = targetWindow.windowController as? BaseTerminalController else {
            return targetWindow.title
        }

        return targetController.titleOverride ?? targetWindow.title
    }

    func tabTitleEditor(
        _ editor: TabTitleEditor,
        didCommitTitle editedTitle: String,
        for targetWindow: NSWindow
    ) {
        guard let targetController = targetWindow.windowController as? BaseTerminalController else { return }
        targetController.titleOverride = editedTitle.isEmpty ? nil : editedTitle
    }

    func tabTitleEditor(
        _ editor: TabTitleEditor,
        performFallbackRenameFor targetWindow: NSWindow
    ) {
        guard let targetController = targetWindow.windowController as? BaseTerminalController else { return }
        targetController.promptTabTitle()
    }

    func tabTitleEditor(_ editor: TabTitleEditor, didFinishEditing targetWindow: NSWindow) {
        if let host = terminalController?.terminalViewContainer?.gitPreviewHost {
            makeFirstResponder(host)
            return
        }
        // After inline editing, the first responder is the window itself.
        // Restore focus to the terminal surface so keyboard input works.
        guard let controller = windowController as? BaseTerminalController,
              let focusedSurface = controller.focusedSurface
        else { return }
        makeFirstResponder(focusedSurface)
    }
}
