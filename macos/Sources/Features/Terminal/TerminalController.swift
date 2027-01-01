import Foundation
import Cocoa
import SwiftUI
import Combine
import GhosttyKit

/// A classic, tabbed terminal experience.
class TerminalController: BaseTerminalController, TabGroupCloseCoordinator.Controller {
    override var windowNibName: NSNib.Name? {
        let defaultValue = "Terminal"

        guard let appDelegate = NSApp.delegate as? AppDelegate else { return defaultValue }
        let config = appDelegate.ghostty.config

        // If we have no window decorations, there's no reason to do anything but
        // the default titlebar (because there will be no titlebar).
        if !config.windowDecorations {
            return defaultValue
        }

        let nib = switch config.macosTitlebarStyle {
        case .native: "Terminal"
        case .hidden: "TerminalHiddenTitlebar"
        case .transparent: "TerminalTransparentTitlebar"
        case .tabs:
#if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                "TerminalTabsTitlebarTahoe"
            } else {
                "TerminalTabsTitlebarVentura"
            }
#else
            "TerminalTabsTitlebarVentura"
#endif
        }

        return nib
    }

    /// The initial window presentation is deferred by one runloop turn in a few places so
    /// AppKit can settle tab/window state first. Close actions must cancel it to avoid
    /// re-showing a tab/window that was already closed.
    private var pendingInitialPresentation: DispatchWorkItem?

    /// The configuration derived from the Ghostty config so we don't need to rely on references.
    private(set) var derivedConfig: DerivedConfig

    /// The notification cancellable for focused surface property changes.
    private var surfaceAppearanceCancellables: Set<AnyCancellable> = []

    let sidebar = TerminalSidebarModel()
    var restoreTabID = UUID()
    var restoreGroupID = UUID() {
        didSet {
            if oldValue != restoreGroupID, isWindowLoaded { window?.invalidateRestorableState() }
        }
    }
    var restoreClosed = false
    private var usesWorkspaceArchive: Bool {
        WorkspaceRestore.enabled && (sidebar.mode == .workspace || WorkspaceRestore.shared?.manages(restoreGroupID) == true)
    }
    // NSWindow.windowController is weak. Until the hosting view takes
    // ownership, keep the controller alive for sidebar navigation and saves.
    private final class DeferredTab: NSView {
        var owner: TerminalController?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            owner?.mountRestoredContent()
        }
    }
    var backgroundPresentation: (browsing: Bool, target: UUID?, fullscreen: FullscreenMode?)?
    private var retainedWindowControls = false
    private(set) var deferredContent: Bool
    private let startsAsNewTab: Bool

    // Until the first responder is confirmed, closing this tab returns the
    // surface to its Little Terminal. Undo must not retain a second owner.
    var isReceivingLittleTerminal = false

    init(_ ghostty: Ghostty.App,
         withBaseConfig base: Ghostty.SurfaceConfiguration? = nil,
         withSurfaceTree tree: SplitTree<Ghostty.SurfaceView>? = nil,
         parent: NSWindow? = nil,
         deferRestoredContent: Bool = false
    ) {
        deferredContent = deferRestoredContent
        // Setup our initial derived config based on the current app config
        self.derivedConfig = DerivedConfig(ghostty.config)

        // Setting the initial surface tree in super.init can load the window
        // and mount the sidebar before this initializer returns.
        startsAsNewTab = parent != nil && tree == nil
        if let parentController = parent?.windowController as? TerminalController {
            sidebar.inheritLayout(from: parentController.sidebar)
        }
        super.init(ghostty, baseConfig: base, surfaceTree: tree)

        // Setup our notifications for behaviors
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(onToggleFullscreen),
            name: Ghostty.Notification.ghosttyToggleFullscreen,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onMoveTab),
            name: .ghosttyMoveTab,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onGotoTab),
            name: Ghostty.Notification.ghosttyGotoTab,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onCloseTab),
            name: .ghosttyCloseTab,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onCloseOtherTabs),
            name: .ghosttyCloseOtherTabs,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onCloseTabsOnTheRight),
            name: .ghosttyCloseTabsOnTheRight,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onResetWindowSize),
            name: .ghosttyResetWindowSize,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(ghosttyConfigDidChange(_:)),
            name: .ghosttyConfigDidChange,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(onCloseWindow),
            name: .ghosttyCloseWindow,
            object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported for this view")
    }

    deinit {
        // Remove all of our notificationcenter subscriptions
        let center = NotificationCenter.default
        center.removeObserver(self)
    }

    private func cancelPendingInitialPresentation() {
        pendingInitialPresentation?.cancel()
        pendingInitialPresentation = nil
    }

    private func scheduleInitialPresentation(_ block: @escaping () -> Void) {
        cancelPendingInitialPresentation()

        var scheduledWorkItem: DispatchWorkItem?
        scheduledWorkItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            defer { self.pendingInitialPresentation = nil }
            guard pendingInitialPresentation?.isCancelled == false else { return }
            block()
        }

        let workItem = scheduledWorkItem!
        pendingInitialPresentation = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    // MARK: Base Controller Overrides

    override func surfaceTreeDidChange(from: SplitTree<Ghostty.SurfaceView>, to: SplitTree<Ghostty.SurfaceView>) {
        super.surfaceTreeDidChange(from: from, to: to)
        if let preview = sidebar.gitPreview, !to.contains(where: { $0.id == preview.source }) {
            closeGitPreview()
        }

        syncRestoration()
        WorkspaceRestore.shared?.changed(immediate: from.map(\.id) != to.map(\.id))
        // Whenever our surface tree changes in any way (new split, close split, etc.)
        // we want to invalidate our state.
        invalidateRestorableState()
        if !deferredContent || !from.isEmpty { sidebar.workspaceTreeDidChange() }

        // A detached Agent or pending resume can still be retained by undo.
        if trackedSurfaces(from) != trackedSurfaces(to) {
            WorkspaceConversationRegistry.shared.changed()
        }

        // Update our zoom state
        if let window = window as? TerminalWindow {
            window.surfaceIsZoomed = to.isZoomed
        }

        // If our surface tree is now nil then we close our window.
        if to.isEmpty {
            self.window?.close()
        }
    }

    override func replaceSurfaceTree(
        _ newTree: SplitTree<Ghostty.SurfaceView>,
        moveFocusTo newView: Ghostty.SurfaceView? = nil,
        moveFocusFrom oldView: Ghostty.SurfaceView? = nil,
        undoAction: String? = nil
    ) {
        // We have a special case if our tree is empty to close our tab immediately.
        // This makes it so that undo is handled properly.
        if newTree.isEmpty {
            closeTabImmediately()
            return
        }

        super.replaceSurfaceTree(
            newTree,
            moveFocusTo: newView,
            moveFocusFrom: oldView,
            undoAction: undoAction)
    }

    // MARK: Terminal Creation

    /// Returns all the available terminal controllers present in the app currently.
    static var all: [TerminalController] {
        return NSApplication.shared.windows.compactMap {
            $0.windowController as? TerminalController
        }
    }

    // Keep track of the last point that our window was launched at so that new
    // windows "cascade" over each other and don't just launch directly on top
    // of each other.
    private static var lastCascadePoint = NSPoint(x: 0, y: 0)

    private static func applyCascade(to window: NSWindow, hasFixedPos: Bool) {
        if hasFixedPos { return }

        if all.count > 1 {
            lastCascadePoint = window.cascadeTopLeft(from: lastCascadePoint)
        } else {
            // We assume the window frame is already correct at this point,
            // so we pass .zero to let cascade use the current frame position.
            lastCascadePoint = window.cascadeTopLeft(from: .zero)
        }
    }

    // The preferred parent terminal controller.
    static var preferredParent: TerminalController? {
        all.first {
            $0.window?.isMainWindow ?? false
        } ?? lastMain ?? all.last
    }

    // The last controller to be main. We use this when paired with "preferredParent"
    // to find the preferred window to attach new tabs, perform actions, etc. We
    // always prefer the main window but if there isn't any (because we're triggered
    // by something like an App Intent) then we prefer the most previous main.
    static private(set) weak var lastMain: TerminalController?

    /// The "new window" action.
    static func newWindow(
        _ ghostty: Ghostty.App,
        withBaseConfig baseConfig: Ghostty.SurfaceConfiguration? = nil,
        withParent explicitParent: NSWindow? = nil,
        activate: Bool = true
    ) -> TerminalController {
        let c = TerminalController.init(ghostty, withBaseConfig: baseConfig)

        // Get our parent. Our parent is the one explicitly given to us,
        // otherwise the focused terminal, otherwise an arbitrary one.
        let parent: NSWindow? = explicitParent ?? preferredParent?.window
        if let parentController = parent?.windowController as? TerminalController {
            c.isBackgroundOpaque = parentController.isBackgroundOpaque
        }

        // Entering fullscreen may switch spaces even without NSApp.activate.
        if !activate {
            c.showInBackground()
            return c
        }

        if let parent, parent.styleMask.contains(.fullScreen) {
            // If our previous window was fullscreen then we want our new window to
            // be fullscreen. This behavior actually doesn't match the native tabbing
            // behavior of macOS apps where new windows create tabs when in native
            // fullscreen but this is how we've always done it. This matches iTerm2
            // behavior.
            c.toggleFullscreen(mode: .native)
        } else if let fullscreenMode = ghostty.config.windowFullscreen {
            switch fullscreenMode {
            case .native:
                // Native has to be done immediately so that our stylemask contains
                // fullscreen for the logic later in this method.
                c.toggleFullscreen(mode: .native)

            case .nonNative, .nonNativeVisibleMenu, .nonNativePaddedNotch:
                // If we're non-native then we have to do it on a later loop
                // so that the content view is setup.
                DispatchQueue.main.async {
                    c.toggleFullscreen(mode: fullscreenMode)
                }
            }
        }

        c.scheduleInitialPresentation {
            // We're dispatching this async because in some cases AppKit will tab this window,
            // although we have a check in `windowDidLoad` and it works in most cases, but not for AppIntent
            //
            // That weird tabbing behavior only happens in the following cases at the point of writing.
            // - Creating a window via the Shortcuts app for now.
            // - Creating a window via `New Ghostty Window Here` service.
            c.showWindowSafely(self)

            // Only cascade if we aren't fullscreen.
            if let window = c.window {
                if !window.styleMask.contains(.fullScreen) {
                    let hasFixedPos = c.derivedConfig.windowPositionX != nil && c.derivedConfig.windowPositionY != nil
                    // We're dispatching this async because otherwise the lastCascadePoint doesn't
                    // take effect after positioning in `showWindow`. Our best theory is there is
                    // some next-event-loop-tick logic that Cocoa is doing that we need to be after.
                    DispatchQueue.main.async {
                        Self.applyCascade(to: window, hasFixedPos: hasFixedPos)
                    }
                }
            }

            // All new_window actions force our app to be active, so that the new
            // window is focused and visible.
            NSApp.activate(ignoringOtherApps: true)
        }

        // Setup our undo
        if let undoManager = c.undoManager {
            undoManager.setActionName(key: "New Window")
            undoManager.registerUndo(
                withTarget: c,
                expiresAfter: c.undoExpiration
            ) { target in
                // Close the window when undoing
                undoManager.disableUndoRegistration {
                    target.closeWindow(nil)
                }

                // Register redo action
                undoManager.registerUndo(
                    withTarget: ghostty,
                    expiresAfter: target.undoExpiration
                ) { ghostty in
                    _ = TerminalController.newWindow(
                        ghostty,
                        withBaseConfig: baseConfig,
                        withParent: explicitParent)
                }
            }
        }

        return c
    }

    /// Create a new window with an existing split tree.
    /// The window will be sized to match the tree's current view bounds if available.
    /// - Parameters:
    ///   - ghostty: The Ghostty app instance.
    ///   - tree: The split tree to use for the new window.
    ///   - position: Optional screen position (top-left corner) for the new window.
    ///               If nil, the window will cascade from the last cascade point.
    static func newWindow(
        _ ghostty: Ghostty.App,
        tree: SplitTree<Ghostty.SurfaceView>,
        position: NSPoint? = nil,
        confirmUndo: Bool = true,
        inheritBackgroundOpacity: Bool? = nil
    ) -> TerminalController {
        // Calculate the target frame based on the tree's view bounds
        // before moving into the new window
        let treeSize: CGSize? = tree.root?.viewBounds()

        let c = TerminalController.init(ghostty, withSurfaceTree: tree)
        if let inheritBackgroundOpacity {
            c.isBackgroundOpaque = inheritBackgroundOpacity
        }

        // Showing window in current event loop works so far with dragging surface into
        // a new window, but remember to defer the cascade when you move it inside
        // `scheduleInitialPresentation` to solve other issues in the future.
        c.showWindowSafely(self)
        c.scheduleInitialPresentation {
            if let window = c.window {
                // If we have a tree size, resize the window's content to match
                if let treeSize, treeSize.width > 0, treeSize.height > 0 {
                    window.setContentSize(treeSize)
                    window.constrainToScreen()
                }

                if !window.styleMask.contains(.fullScreen) {
                    if let position {
                        window.setFrameTopLeftPoint(position)
                        window.constrainToScreen()
                    } else {
                        let hasFixedPos = c.derivedConfig.windowPositionX != nil && c.derivedConfig.windowPositionY != nil
                        Self.applyCascade(to: window, hasFixedPos: hasFixedPos)
                    }
                }
            }
        }

        // Setup our undo
        if let undoManager = c.undoManager {
            undoManager.setActionName(key: "New Window")
            undoManager.registerUndo(
                withTarget: c,
                expiresAfter: c.undoExpiration
            ) { target in
                undoManager.disableUndoRegistration {
                    if confirmUndo {
                        target.closeWindow(nil)
                    } else {
                        target.closeWindowImmediately()
                    }
                }

                undoManager.registerUndo(
                    withTarget: ghostty,
                    expiresAfter: target.undoExpiration
                ) { ghostty in
                    _ = TerminalController.newWindow(
                        ghostty,
                        tree: tree,
                        inheritBackgroundOpacity: inheritBackgroundOpacity
                    )
                }
            }
        }

        return c
    }

    static func newTab(
        _ ghostty: Ghostty.App,
        from parent: NSWindow? = nil,
        withBaseConfig baseConfig: Ghostty.SurfaceConfiguration? = nil,
        projectID: UUID? = nil,
        activate: Bool = true
    ) -> TerminalController? {
        var config = baseConfig ?? Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = projectID

        // Making sure that we're dealing with a TerminalController. If not,
        // then we just create a new window.
        guard let parent,
              let parentController = parent.windowController as? TerminalController else {
            return newWindow(ghostty, withBaseConfig: config, withParent: parent, activate: activate)
        }

        // If our parent is in non-native fullscreen, then new tabs do not work.
        // See: https://github.com/mitchellh/ghostty/issues/392
        if let fullscreenStyle = parentController.fullscreenStyle,
           fullscreenStyle.isFullscreen && !fullscreenStyle.supportsTabs {
            guard activate else { return nil }
            LocalizedAlert(
                message: localized("Cannot Create New Tab"),
                detail: localized("New tabs are unsupported while in non-native fullscreen. Exit fullscreen and try again.")
            ).beginSheetModal(for: parent)
            return nil
        }

        // Create a new window and add it to the parent
        let controller = TerminalController.init(ghostty, withBaseConfig: config, parent: parent)
        controller.isBackgroundOpaque = parentController.isBackgroundOpaque
        guard let window = controller.window else { return controller }

        // If the parent is miniaturized, then macOS exhibits really strange behaviors
        // so we have to bring it back out.
        if activate && parent.isMiniaturized { parent.deminiaturize(self) }

        // If our parent tab group already has this window, macOS added it and
        // we need to remove it so we can set the correct order in the next line.
        // If we don't do this, macOS gets really confused and the tabbedWindows
        // state becomes incorrect.
        //
        // At the time of writing this code, the only known case this happens
        // is when the "+" button is clicked in the tab bar.
        if let tg = parent.tabGroup,
           tg.windows.firstIndex(of: window) != nil {
            tg.removeWindow(window)
        }

        // If we don't allow tabs then we create a new window instead.
        if window.tabbingMode != .disallowed {
            let selected = parent.tabGroup?.selectedWindow ?? parent
            let tabCreated: Bool
            // Add the window to the tab group and show it.
            switch ghostty.config.windowNewTabPosition {
            case "end":
                // If we already have a tab group and we want the new tab to open at the end,
                // then we use the last window in the tab group as the parent.
                if let last = parent.tabGroup?.windows.last {
                    tabCreated = last.addTabbedWindowSafely(window, ordered: .above)
                } else {
                    fallthrough
                }

            case "current": fallthrough
            default:
                tabCreated = parent.addTabbedWindowSafely(window, ordered: .above)
            }
            if tabCreated && (activate || parent.tabGroup?.windows.contains(window) == true) {
                // We set the selectedWindow early here because we want the next window
                // to become first responder as quickly as possible. Usually this is
                // set while `-[NSWindowController showWindow:]` is called, but we're
                // dispatching it to resolve other issues.
                parent.tabGroup?.selectedWindow = activate ? window : selected
                if !activate {
                    parentController.relabelTabs()
                    WorkspaceRestore.shared?.changed(immediate: true)
                    return controller
                }
            }
        }

        if !activate {
            controller.showInBackground()
            return controller
        }

        // showWindow makes regular windows key and ordered front. AppKit can
        // throw while selecting a tab if its fullscreen stack is inconsistent,
        // so this must cross the Objective-C exception bridge.
        // We don't need to dispatch this because `tabbingMode = .disallowed`
        // for HiddenTitlebarTerminalWindow.
        controller.showWindowSafely(self)
        // AppKit can fall back to a standalone window without selecting a tab.
        if controller.sidebar.isAvailable, controller.sidebar.mode == .workspace {
            controller.sidebar.refresh()
        }

        // Windows with `macos-titlebar-style = hidden` create new windows when the
        // new tab binding is pressed, we should cascade those windows as well.

        // We're dispatching this async because otherwise the lastCascadePoint doesn't
        // take effect after position in `showWindow`. Our best theory is there is some
        // next-event-loop-tick logic that Cocoa is doing that we need to be after.
        controller.scheduleInitialPresentation {
            // Only cascade if we aren't fullscreen and are alone in the tab group.
            if !window.styleMask.contains(.fullScreen) &&
                window.tabGroup?.windows.count ?? 1 == 1 {
                let hasFixedPos = controller.derivedConfig.windowPositionX != nil && controller.derivedConfig.windowPositionY != nil
                Self.applyCascade(to: window, hasFixedPos: hasFixedPos)
            }

            // We also activate our app so that it becomes front. This may be
            // necessary for the dock menu.
            NSApp.activate(ignoringOtherApps: true)
        }

        // It takes an event loop cycle until the macOS tabGroup state becomes
        // consistent which causes our tab labeling to be off when the "+" button
        // is used in the tab bar. This fixes that. If we can find a more robust
        // solution we should do that.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            controller.relabelTabs()
        }

        // Setup our undo
        if let undoManager = parentController.undoManager {
            undoManager.setActionName(key: "New Tab")
            undoManager.registerUndo(
                withTarget: controller,
                expiresAfter: controller.undoExpiration
            ) { target in
                // Close the tab when undoing
                undoManager.disableUndoRegistration {
                    target.closeTab(nil)
                }

                // Register redo action
                undoManager.registerUndo(
                    withTarget: ghostty,
                    expiresAfter: target.undoExpiration
                ) { ghostty in
                    _ = TerminalController.newTab(
                        ghostty,
                        from: parent,
                        withBaseConfig: baseConfig,
                        projectID: projectID)
                }
            }
        }

        return controller
    }

    // MARK: - Methods

    @objc private func ghosttyConfigDidChange(_ notification: Notification) {
        // Get our managed configuration object out
        guard let config = notification.userInfo?[
            Notification.Name.GhosttyConfigChangeKey
        ] as? Ghostty.Config else { return }

        // If this is an app-level config update then we update some things.
        if notification.object == nil {
            // Update our derived config
            self.derivedConfig = DerivedConfig(config)
            syncRestoration()

            // If we have no surfaces in our window (is that possible?) then we update
            // our window appearance based on the root config. If we have surfaces, we
            // don't call this because focused surface changes will trigger appearance updates.
            if surfaceTree.isEmpty {
                syncAppearance(.init(config))
            }

            return
        }
        /// Surface-level config will be updated in
        /// ``Ghostty/Ghostty/SurfaceView/derivedConfig`` then
        /// ``TerminalController/focusedSurfaceDidChange(to:)``
    }

    /// Preserve ordinary shells in mixed layouts. A command-only window would
    /// restore as unrelated empty shells because commands are never archived.
    func syncRestoration() {
        guard isWindowLoaded, let window else { return }
        if deferredContent && backgroundPresentation == nil {
            // Reading tabGroup before insertion creates a separate AppKit
            // group (and forces layout) for each background window.
            window.isRestorable = false
        } else if backgroundPresentation != nil || usesWorkspaceArchive {
            window.isRestorable = derivedConfig.saveWindowState && !surfaceTree.isEmpty &&
                (window.tabGroup?.selectedWindow ?? window) === window
        } else {
            window.isRestorable = derivedConfig.saveWindowState && surfaceTree.contains { !$0.hasCustomCommand }
        }
    }

    /// Refresh every sidebar, but update shortcuts just once per native group.
    /// AppKit can send input source notifications on each focus change.
    static func relabelAllTabs() {
        var refreshed = Set<ObjectIdentifier>()
        for controller in all {
            if let group = controller.window?.tabGroup, !refreshed.insert(ObjectIdentifier(group)).inserted {
                controller.sidebar.refresh()
            } else {
                controller.relabelTabs()
            }
        }
    }

    /// Update the accessory view of each tab according to the keyboard
    /// shortcut that activates it (if any). This is called when the key window
    /// changes, when a window is closed, and when tabs are reordered
    /// with the mouse.
    func relabelTabs() {
        sidebar.refresh()

        if let windows = window?.tabbedWindows as? [TerminalWindow] {
            for (tab, window) in zip(1..., windows) {
                // We need to clear any windows beyond this because they have had
                // a keyEquivalent set previously.
                guard tab <= 9 else {
                    window.keyEquivalent = ""
                    continue
                }

                if let equiv = ghostty.config.keyboardShortcut(for: "goto_tab:\(tab)") {
                    window.keyEquivalent = "\(equiv)"
                } else {
                    window.keyEquivalent = ""
                }
            }
        }
    }

    private func fixTabBar() {
        // We do this to make sure that the tab bar will always re-composite. If we don't,
        // then the it will "drag" pieces of the background with it when a transparent
        // window is moved around.
        //
        // There might be a better way to make the tab bar "un-lazy", but I can't find it.
        if let window, !window.isOpaque, window.tabGroup?.isTabBarVisible == true {
            window.isOpaque = true
            window.isOpaque = false
        }
    }

    override func fullscreenDidChange() {
        // Non-native fullscreen restores the saved accessories before this callback.
        // Apply any theme or sidebar changes made while the titlebar was absent.
        sidebar.syncWorkspaceToolbar()
        (window as? TerminalWindow)?.syncSidebarTabBar()
        super.fullscreenDidChange()
    }

    override func syncAppearance() {
        // When our focus changes, we update our window appearance based on the
        // currently focused surface.
        guard let focusedSurface else { return }
        syncAppearance(focusedSurface.derivedConfig)
    }

    private func syncAppearance(_ surfaceConfig: Ghostty.SurfaceView.DerivedConfig) {
        // Let our window handle its own appearance
        guard !deferredContent, let window = window as? TerminalWindow else { return }

        // Sync our zoom state for splits
        window.surfaceIsZoomed = surfaceTree.isZoomed

        // Set the font for the window and tab titles.
        if let titleFontName = surfaceConfig.windowTitleFontFamily {
            window.titlebarFont = NSFont(name: titleFontName, size: NSFont.systemFontSize)
        } else {
            window.titlebarFont = nil
        }

        // Call this last in case it uses any of the properties above.
        window.syncAppearance(surfaceConfig)
        sidebar.syncColors(config: ghostty.config, backgroundColor: window.preferredBackgroundColor)
        terminalViewContainer?.ghosttyConfigDidChange(ghostty.config, preferredBackgroundColor: window.preferredBackgroundColor)
    }

    /// Adjusts the given frame for the configured window position.
    func adjustForWindowPosition(frame: NSRect, on screen: NSScreen) -> NSRect {
        guard let x = derivedConfig.windowPositionX else { return frame }
        guard let y = derivedConfig.windowPositionY else { return frame }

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

        // Return our new origin
        var result = frame
        result.origin = safeOrigin
        return result
    }

    /// This is called anytime a node in the surface tree is being removed.
    override func closeSurface(
        _ node: SplitTree<Ghostty.SurfaceView>.Node,
        withConfirmation: Bool = true
    ) {
        // If this isn't the root then we're dealing with a split closure.
        if surfaceTree.root != node {
            super.closeSurface(node, withConfirmation: withConfirmation)
            return
        }

        // More than 1 window means we have tabs and we're closing a tab
        if window?.tabGroup?.windows.count ?? 0 > 1 {
            if withConfirmation {
                closeTab(nil)
            } else {
                closeTabImmediately()
            }
            return
        }

        // 1 window, closing the window
        if withConfirmation {
            closeWindow(nil)
        } else {
            closeWindowImmediately()
        }
    }

    func closeTabImmediately(registerRedo: Bool = true) {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup,
                tabGroup.windows.count > 1 else {
            closeWindowImmediately()
            return
        }

        cancelPendingInitialPresentation()

        // Undo
        if let undoManager, let undoState {
            // Register undo action to restore the tab
            undoManager.setActionName(key: "Close Tab")
            undoManager.registerUndo(
                withTarget: ghostty,
                expiresAfter: undoExpiration
            ) { ghostty in
                let newController = TerminalController(ghostty, with: undoState)

                if registerRedo {
                    // Undoing a detach can replace this controller before redo.
                    // Only close a tab that still owns the entire restored tree.
                    undoManager.registerUndo(
                        withTarget: ghostty,
                        expiresAfter: newController.undoExpiration
                    ) { [tree = undoState.surfaceTree] _ in
                        (TerminalController.liveOwner(of: tree) as? TerminalController)?.closeTabImmediately()
                    }
                }
            }
        }

        window.close()
    }

    private func closeOtherTabsImmediately() {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup else { return }
        guard tabGroup.windows.count > 1 else { return }

        // Start an undo grouping
        if let undoManager {
            undoManager.beginUndoGrouping()
        }
        defer {
            undoManager?.endUndoGrouping()
        }

        // Iterate through all tabs except the current one.
        for window in tabGroup.windows where window != self.window {
            // We ignore any non-terminal tabs. They don't currently exist and we can't
            // properly undo them anyways so I'd rather ignore them and get a bug report
            // later if and when we introduce non-terminal tabs.
            if let controller = window.windowController as? TerminalController {
                // We must not register a redo, because it messes with our own redo
                // that we register later.
                controller.closeTabImmediately(registerRedo: false)
            }
        }

        if let undoManager {
            undoManager.setActionName(key: "Close Other Tabs")

            // We need to register an undo that refocuses this window. Otherwise, the
            // undo operation above for each tab will steal focus.
            undoManager.registerUndo(
                withTarget: self,
                expiresAfter: undoExpiration
            ) { target in
                DispatchQueue.main.async {
                    target.window?.makeKeyAndOrderFront(nil)
                }

                // Register redo action
                undoManager.registerUndo(
                    withTarget: target,
                    expiresAfter: target.undoExpiration
                ) { target in
                    target.closeOtherTabsImmediately()
                }
            }
        }
    }

    private func closeTabsOnTheRightImmediately() {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup else { return }
        guard let currentIndex = tabGroup.windows.firstIndex(of: window) else { return }

        let tabsToClose = tabGroup.windows.enumerated().filter { $0.offset > currentIndex }
        guard !tabsToClose.isEmpty else { return }

        undoManager?.beginUndoGrouping()
        defer {
            undoManager?.endUndoGrouping()
        }

        for (_, candidate) in tabsToClose {
            if let controller = candidate.windowController as? TerminalController {
                controller.closeTabImmediately(registerRedo: false)
            }
        }

        if let undoManager {
            undoManager.setActionName(key: "Close Tabs to the Right")

            undoManager.registerUndo(
                withTarget: self,
                expiresAfter: undoExpiration
            ) { target in
                DispatchQueue.main.async {
                    target.window?.makeKeyAndOrderFront(nil)
                }

                undoManager.registerUndo(
                    withTarget: target,
                    expiresAfter: target.undoExpiration
                ) { target in
                    target.closeTabsOnTheRightImmediately()
                }
            }
        }
    }

    /// Closes the current window (including any other tabs) immediately and without
    /// confirmation. This will setup proper undo state so the action can be undone.
    func closeWindowImmediately() {
        guard let window = window else { return }

        cancelPendingInitialPresentation()

        registerUndoForCloseWindow()

        if let tabGroup = window.tabGroup, tabGroup.windows.count > 1 {
            tabGroup.windows.forEach { window in
                // Clear out the surfacetree to ensure there is no undo state.
                // This prevents unnecessary undos registered since AppKit may
                // process them on later ticks so we can't just disable undo registration.
                if let controller = window.windowController as? TerminalController {
                    controller.cancelPendingInitialPresentation()
                    controller.surfaceTree = .init()
                }

                window.close()
            }
        } else {
            window.close()
        }
    }

    /// Registers undo for closing window(s), handling both single windows and tab groups.
    private func registerUndoForCloseWindow() {
        guard let undoManager, undoManager.isUndoRegistrationEnabled else { return }
        guard let window else { return }

        // If we don't have a tab group or we don't have multiple tabs, then
        // do a normal single window close.
        guard let tabGroup = window.tabGroup,
              tabGroup.windows.count > 1 else {
            // No tabs, just save this window's state
            if let undoState {
                // Register undo action to restore the window
                undoManager.setActionName(key: "Close Window")
                undoManager.registerUndo(
                    withTarget: ghostty,
                    expiresAfter: undoExpiration) { ghostty in
                        // Restore the undo state
                        let newController = TerminalController(ghostty, with: undoState)

                        // Register redo action
                        undoManager.registerUndo(
                            withTarget: newController,
                            expiresAfter: newController.undoExpiration) { target in
                                target.closeWindowImmediately()
                            }
                    }
            }

            return
        }

        // Multiple windows in tab group - collect all undo states in sorted order
        // by tab ordering. Also track which window was key.
        let undoStates = tabGroup.windows
            .compactMap { tabWindow -> UndoState? in
                guard let controller = tabWindow.windowController as? TerminalController,
                      var undoState = controller.undoState else { return nil }
                // Clear the tab group reference since it is unneeded. It should be
                // garbage collected but we want to be extra sure we don't try to
                // restore into it because we're going to recreate it.
                undoState.tabGroup = nil
                return undoState
            }
            .sorted { (lhs, rhs) in
                switch (lhs.tabIndex, rhs.tabIndex) {
                case let (l?, r?): return l < r
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return true
                }
            }

        // Find the index of the key window in our sorted states. This is a bit verbose
        // but we only need this for this style of undo so we don't want to add it to
        // UndoState.
        let keyWindowIndex: Int?
        // A background window has a selected tab even when none of its tabs is key.
        if let keyWindow = tabGroup.windows.first(where: { $0.isKeyWindow }) ?? tabGroup.selectedWindow,
            let keyController = keyWindow.windowController as? TerminalController,
            let keyUndoState = keyController.undoState {
            keyWindowIndex = undoStates.firstIndex {
                $0.tabIndex == keyUndoState.tabIndex }
        } else {
            keyWindowIndex = nil
        }

        // Register undo action to restore all windows
        guard !undoStates.isEmpty else { return }

        undoManager.setActionName(key: "Close Window")
        undoManager.registerUndo(
            withTarget: ghostty,
            expiresAfter: undoExpiration
        ) { ghostty in
            // Restore all windows in the tab group
            let controllers = undoStates.map { undoState in
                TerminalController(ghostty, with: undoState)
            }

            // The first controller becomes the parent window for all tabs.
            // If we don't have a first controller (shouldn't be possible?)
            // then we can't restore tabs.
            guard let firstController = controllers.first else { return }

            // The undo initializer has already shown each window and restored its frame.
            Self.restoreTabOrder(controllers.compactMap(\.window))

            // Make the appropriate window key. If we had a key window, restore it.
            // Otherwise, make the last window key.
            if let keyWindowIndex, keyWindowIndex < controllers.count {
                controllers[keyWindowIndex].window?.makeKeyAndOrderFront(nil)
            } else {
                controllers.last?.window?.makeKeyAndOrderFront(nil)
            }
            controllers.forEach { $0.sidebar.refresh() }

            // Register redo action on the first controller
            undoManager.registerUndo(
                withTarget: firstController,
                expiresAfter: firstController.undoExpiration
            ) { target in
                target.closeWindowImmediately()
            }
        }
    }

    static func restoreTabOrder(_ windows: [NSWindow]) {
        guard let first = windows.first else { return }
        // AppKit inserts each tab immediately after the first. Add the tail
        // in reverse so the final order matches the original tab group.
        for window in windows.dropFirst().reversed() {
            first.addTabbedWindowSafely(window, ordered: .above)
        }
    }

    /// Close all windows, asking for confirmation if necessary.
    static func closeAllWindows() {
        // The window we use for confirmations. Try to find the first window that
        // needs quit confirmation. This lets us attach the confirmation to something
        // that is running.
        guard let confirmWindow = all
            .first(where: { $0.surfaceTree.contains(where: { $0.needsConfirmQuit }) })?
            .surfaceTree.first(where: { $0.needsConfirmQuit })?
            .window
        else {
            closeAllWindowsImmediately()
            return
        }

        let sheet = LocalizedAlert(
            message: localized("Close All Windows?"),
            detail: localized("All terminal sessions will be terminated."),
            buttons: ["Close All Windows", "Cancel"]
        )
        sheet.beginSheetModal(for: confirmWindow, completionHandler: { response in
            if response == .alertFirstButtonReturn {
                // This is important so that we avoid losing focus when Stage
                // Manager is used (#8336)
                sheet.alert.window.orderOut(nil)
                closeAllWindowsImmediately()
            }
        })
    }

    static private func closeAllWindowsImmediately() {
        let undoManager = (NSApp.delegate as? AppDelegate)?.undoManager
        undoManager?.beginUndoGrouping()
        all.forEach { $0.closeWindowImmediately() }
        undoManager?.setActionName(key: "Close All Windows")
        undoManager?.endUndoGrouping()
    }

    // MARK: Undo/Redo

    /// The state that we require to recreate a TerminalController from an undo.
    struct UndoState {
        let frame: NSRect
        let surfaceTree: SplitTree<Ghostty.SurfaceView>
        let focusedSurface: UUID?
        let tabIndex: Int?
        weak var tabGroup: NSWindowTabGroup?
        let tabColor: TerminalTabColor
        let sidebarVisible: Bool
        let sidebarMode: TerminalSidebarMode
        let lightTabPosition: TerminalTabPosition

        @MainActor
        func restoreSidebar(_ sidebar: TerminalSidebarModel) {
            // A surviving group may have changed its layout since the tab closed.
            let window = tabGroup?.selectedWindow ?? tabGroup?.windows.first
            if let controller = window?.windowController as? TerminalController {
                sidebar.inheritLayout(from: controller.sidebar)
            } else {
                sidebar.applyLayout(mode: sidebarMode, visible: sidebarVisible, lightTabPosition: lightTabPosition)
            }
        }
    }

    private func trackedSurfaces(_ tree: SplitTree<Ghostty.SurfaceView>) -> Set<ObjectIdentifier> {
        Set(tree.compactMap { surface in
            guard surface.workspaceAgent != nil || surface.pendingWorkspaceLaunch?.workspaceResumeID != nil else {
                return nil
            }
            return ObjectIdentifier(surface)
        })
    }

    convenience init(_ ghostty: Ghostty.App, with undoState: UndoState) {
        self.init(ghostty, withSurfaceTree: undoState.surfaceTree)

        undoState.restoreSidebar(sidebar)

        // Show the window and restore its frame
        showWindow(nil)
        if !trackedSurfaces(surfaceTree).isEmpty { WorkspaceConversationRegistry.shared.changed() }
        if let window {
            window.setFrame(undoState.frame, display: true)
            if let terminalWindow = window as? TerminalWindow {
                terminalWindow.tabColor = undoState.tabColor
            }

            // If we have a tab group and index, restore the tab to its original position
            if let tabGroup = undoState.tabGroup,
               let tabIndex = undoState.tabIndex {
                if tabIndex < tabGroup.windows.count {
                    // Find the window that is currently at that index
                    let currentWindow = tabGroup.windows[tabIndex]
                    currentWindow.addTabbedWindowSafely(window, ordered: .below)
                } else {
                    tabGroup.windows.last?.addTabbedWindowSafely(window, ordered: .above)
                }

                // Make it the key window
                window.makeKeyAndOrderFront(nil)
                sidebar.refresh()
            }

            // Restore focus to the previously focused surface
            if let focusedUUID = undoState.focusedSurface,
               let focusTarget = surfaceTree.first(where: { $0.id == focusedUUID }) {
                DispatchQueue.main.async {
                    Ghostty.moveFocus(to: focusTarget, from: nil)
                }
            } else if let focusedSurface = surfaceTree.first {
                // No prior focused surface or we can't find it, let's focus
                // the first.
                self.focusedSurface = focusedSurface
                DispatchQueue.main.async {
                    Ghostty.moveFocus(to: focusedSurface, from: nil)
                }
            }
        }
    }

    /// The current undo state for this controller
    var undoState: UndoState? {
        guard !isReceivingLittleTerminal, let window else { return nil }
        guard !surfaceTree.isEmpty else { return nil }
        return .init(
            frame: window.frame,
            surfaceTree: surfaceTree,
            focusedSurface: focusedSurface?.id,
            tabIndex: window.tabGroup?.windows.firstIndex(of: window),
            tabGroup: window.tabGroup,
            tabColor: (window as? TerminalWindow)?.tabColor ?? .none,
            sidebarVisible: sidebar.isVisible,
            sidebarMode: sidebar.mode,
            lightTabPosition: sidebar.lightTabPosition)
    }

    // MARK: - NSWindowController

    override func loadWindow() {
        guard deferredContent, ghostty.config.windowDecorations else {
            super.loadWindow()
            return
        }
        let style = ghostty.config.macosTitlebarStyle
        guard style == .native || style == .transparent else {
            super.loadWindow()
            return
        }
        let tab = TerminalWindow.makeDeferredTab(transparent: style == .transparent)
        tab.delegate = self
        window = tab
        tab.configureTerminalWindow()
    }

    override func windowWillLoad() {
        // We do NOT want to cascade because we handle this manually from the manager.
        shouldCascadeWindows = false
    }

    override func windowDidLoad() {
        super.windowDidLoad()
        guard let window else { return }

        // I copy this because we may change the source in the future but also because
        // I regularly audit our codebase for "ghostty.config" access because generally
        // you shouldn't use it. Its safe in this case because for a new window we should
        // use whatever the latest app-level config is.
        let config = ghostty.config

        window.restorationClass = TerminalWindowRestoration.self
        window.identifier = .init(String(describing: TerminalWindowRestoration.self))
        syncRestoration()

        // If we have only a single surface (no splits) and there is a default size then
        // we should resize to that default size.
        if case let .leaf(view) = surfaceTree.root {
            // If this is our first surface then our focused surface will be nil
            // so we force the focused surface to the leaf.
            focusedSurface = view
        }

        if let terminalWindow = window as? TerminalWindow {
            sidebar.attach(to: terminalWindow, config: config, joiningTabGroup: startsAsNewTab || deferredContent)
            if sidebar.isAvailable && !deferredContent {
                terminalWindow.installWorkspaceContext(sidebar)
            }
        }

        if deferredContent {
            installDeferredContent(in: window)
        } else {
            installTerminalContent(in: window)
        }

        // If we have a default size, we want to apply it.
        if let defaultSize {
            defaultSize.apply(to: window)

            if case .contentIntrinsicSize = defaultSize {
                if let screen = window.screen ?? NSScreen.main {
                    let frame = self.adjustForWindowPosition(frame: window.frame, on: screen)
                    window.setFrameOrigin(frame.origin)
                }
            }
        }

        // In various situations, macOS automatically tabs new windows. Ghostty handles
        // its own tabbing so we DONT want this behavior. This detects this scenario and undoes
        // it.
        //
        // Example scenarios where this happens:
        //   - When the system user tabbing preference is "always"
        //   - When the "+" button in the tab bar is clicked
        //
        // We don't run this logic in fullscreen because in fullscreen this will end up
        // removing the window and putting it into its own dedicated fullscreen, which is not
        // the expected or desired behavior of anyone I've found.
        //
        // We also only run this when the system tabbing preference is "always",
        // which is the only scenario AppKit will have auto-tabbed a fresh window
        // at this point: the tab bar "+" button goes through newWindowForTab
        // which we route through our own tab logic. This check matters because
        // accessing `window.tabGroup` materializes the window's tab group
        // machinery, which takes ~15-20ms and is otherwise not needed during
        // window creation.
        if NSWindow.userTabbingPreference == .always,
           !window.styleMask.contains(.fullScreen) {
            // If we have more than 1 window in our tab group we know we're a new window.
            // Since Ghostty manages tabbing manually this will never be more than one
            // at this point in the AppKit lifecycle (we add to the group after this).
            if let tabGroup = window.tabGroup, tabGroup.windows.count > 1 {
                window.tabGroup?.removeWindow(window)
            }
        }

        // Apply any additional appearance-related properties to the new window. We
        // apply this based on the root config but change it later based on surface
        // config (see focused surface change callback).
        syncAppearance(.init(config))
    }

    private func installDeferredContent(in window: NSWindow) {
        let placeholder = DeferredTab(frame: window.contentView?.frame ?? .zero)
        placeholder.owner = self
        window.contentView = placeholder
    }

    func evictUnstartedRestoredContent() {
        guard !deferredContent, !restoreClosed, sidebar.mode == .workspace, sidebar.canvas == nil,
              let window, !window.isKeyWindow, window.contentView is TerminalViewContainer,
              !surfaceTree.isEmpty, surfaceTree.allSatisfy({ $0.surface == nil && !$0.isCheckingWorkspace }),
              let selected = window.tabGroup?.selectedWindow, selected !== window
        else { return }

        sidebar.discardCachedRows()
        closeGitPreview(restoreFocus: false)
        retainedWindowControls = true
        deferredContent = true
        installDeferredContent(in: window)
        syncRestoration()
    }

    override func windowDidChangeOcclusionState(_ notification: Notification) {
        super.windowDidChangeOcclusionState(notification)
        mountVisibleBackgroundContent()
    }

    func mountVisibleBackgroundContent() {
        guard backgroundPresentation != nil else { return }
        // Ordering a group can temporarily expose other windows. Check again
        // after AppKit has placed the front window, including on other screens.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.mountBackgroundContent(ifExposed: window.occlusionState)
        }
    }

    func mountBackgroundContent(ifExposed visibility: NSWindow.OcclusionState) {
        guard backgroundPresentation != nil, let window, visibility.contains(.visible),
              window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window else { return }
        mountRestoredContent()
    }

    // AppKit needs every native tab in order immediately. Only a selected
    // tab needs a hosting view, sidebar and split renderers.
    func mountRestoredContent() {
        // AppKit selects each remaining tab in turn during teardown.
        guard deferredContent, !restoreClosed, WorkspaceRestore.shared?.frozen != true, let window else { return }
        let presentation = backgroundPresentation
        let originalFrame = window.frame
        backgroundPresentation = nil
        deferredContent = false
        (window as? TerminalWindow)?.installWindowButtons()
        syncRestoration()
        if !retainedWindowControls, let terminalWindow = window as? TerminalWindow {
            terminalWindow.installTitlebarAccessories()
            if sidebar.isAvailable {
                sidebar.installControls(in: terminalWindow)
                terminalWindow.installWorkspaceContext(sidebar)
            }
        }
        if presentation != nil {
            if window.frame != originalFrame { window.setFrame(originalFrame, display: false) }
            sidebar.showWindowTabs()
        }
        window.initialFirstResponder = focusedSurface
        installTerminalContent(in: window)
        if presentation?.browsing == true {
            sidebar.openCanvas()
            if let target = presentation?.target { sidebar.canvas?.selection = [target] }
        } else if let focus = focusedSurface, focus.window === window, window.isKeyWindow,
                  !workspaceFocus.isSelecting, sidebar.canvas == nil {
            if window.firstResponder === window { window.makeFirstResponder(focus) }
            if window.firstResponder === focus { WorkspaceRestore.shared?.activateSelection() }
        } else if presentation != nil, let focus = focusedSurface {
            TerminalWindowRestoration.restoreFocus(to: focus, inWindow: window)
        }
        syncAppearance(focusedSurface?.derivedConfig ?? .init(ghostty.config))
        if let mode = presentation?.fullscreen, mode != .native {
            DispatchQueue.main.async { [weak self] in self?.toggleFullscreen(mode: mode) }
        }
    }

    private func installTerminalContent(in window: NSWindow) {
        // Keep the split tree in a stable sibling when the sidebar is toggled.
        let container = TerminalViewContainer {
            WorkspaceServicesPresenter(model: sidebar, terminal: TerminalView(ghostty: ghostty, viewModel: self, delegate: self))
            .modifier(TimelinePresenter(model: sidebar))
            .modifier(TerminalWindowBackground(ghostty: ghostty, sidebar: sidebar))
            .modifier(WorkspaceOverviewBackdrop(model: sidebar))
            .modifier(WorkspaceToolPresenter(model: sidebar))
            .modifier(WorkspaceSessionSwitcherPresenter(model: sidebar))
        }

        // Set the initial content size on the container so that
        // intrinsicContentSize returns the correct value immediately,
        // without waiting for @FocusedValue to propagate through the
        // SwiftUI focus chain.
        container.sidebar = sidebar
        container.initialContentSize = focusedSurface?.initialSize

        window.contentView = container
    }

    /// Setup correct window frame before showing the window
    override func showWindow(_ sender: Any?) {
        guard let terminalWindow = window as? TerminalWindow else { return }
        positionWindow(terminalWindow)
        super.showWindow(sender)
        syncAppearance()
    }

    private func showInBackground() {
        guard let window = window as? TerminalWindow else { return }
        positionWindow(window)
        window.orderFront(nil)
        syncAppearance()
        if sidebar.isAvailable, sidebar.mode == .workspace { sidebar.refresh() }
        let fixed = derivedConfig.windowPositionX != nil && derivedConfig.windowPositionY != nil
        Self.applyCascade(to: window, hasFixedPos: fixed)
        WorkspaceRestore.shared?.changed(immediate: true)
    }

    private func positionWindow(_ terminalWindow: TerminalWindow) {
        // Set the initial window position. This must happen after the window
        // is fully set up (content view, toolbar, default size) so that
        // decorations added by subclass awakeFromNib (e.g. toolbar for tabs
        // style) don't change the frame after the position is restored.
        let originChanged = terminalWindow.setInitialWindowPosition(
            x: derivedConfig.windowPositionX,
            y: derivedConfig.windowPositionY,
        )
        let restored = LastWindowPosition.shared.restore(
            terminalWindow,
            origin: !originChanged,
            size: defaultSize == nil,
        )

        // If nothing is changed for the frame,
        // we should center the window
        if !originChanged, !restored {
            // This doesn't work in `windowDidLoad` somehow
            terminalWindow.center()
        }
    }

    // Shows the "+" button in the tab bar, responds to that click.
    override func newWindowForTab(_ sender: Any?) {
        newTab(sender)
    }

    // MARK: NSWindowDelegate

    // TabGroupCloseCoordinator.Controller
    lazy private(set) var tabGroupCloseCoordinator = TabGroupCloseCoordinator()

    override func windowShouldClose(_ sender: NSWindow) -> Bool {
        tabGroupCloseCoordinator.windowShouldClose(sender) { [weak self] scope in
            guard let self else { return }
            switch scope {
            case .tab: closeTab(nil)
            case .window:
                guard self.window?.isFirstWindowInTabGroup ?? false else { return }
                closeWindow(nil)
            }
        }

        // We will always explicitly close the window using the above
        return false
    }

    override func windowDidResignKey(_ notification: Notification) {
        sidebar.timeline?.close(restore: false)
        super.windowDidResignKey(notification)
    }

    override func windowWillClose(_ notification: Notification) {
        restoreClosed = true
        (window?.contentView as? DeferredTab)?.owner = nil
        WorkspaceRestore.shared?.changed(immediate: true)
        sidebar.timeline?.close(restore: false)
        sidebar.closeCanvas(restoreFocus: false)
        if sidebar.mode == .workspace { WorkspaceServices.shared.detach(sidebar) }
        closeGitPreview(restoreFocus: false)
        WorkspacePendingCenter.shared.willClose(self)
        super.windowWillClose(notification)
        if !trackedSurfaces(surfaceTree).isEmpty {
            // A whole window closes without replacing its surface tree.
            DispatchQueue.main.async { WorkspaceConversationRegistry.shared.changed() }
        }
        cancelPendingInitialPresentation()
        self.relabelTabs()

        // If we remove a window, we reset the cascade point to the key window so that
        // the next window cascade's from that one.
        if let focusedWindow = NSApplication.shared.keyWindow {
            // If we are NOT the focused window, then we are a tabbed window. If we
            // are closing a tabbed window, we want to set the cascade point to be
            // the next cascade point from this window.
            if focusedWindow != window {
                // The cascadeTopLeft call below should NOT move the window. Starting with
                // macOS 15, we found that specifically when used with the new window snapping
                // features of macOS 15, this WOULD move the frame. So we keep track of the
                // old frame and restore it if necessary. Issue:
                // https://github.com/ghostty-org/ghostty/issues/2565
                let oldFrame = focusedWindow.frame

                Self.lastCascadePoint = focusedWindow.cascadeTopLeft(from: .zero)

                if focusedWindow.frame != oldFrame {
                    focusedWindow.setFrame(oldFrame, display: true)
                }

                return
            }

            // If we are the focused window, then we set the last cascade point to
            // our own frame so that it shows up in the same spot.
            let frame = focusedWindow.frame
            Self.lastCascadePoint = NSPoint(x: frame.minX, y: frame.maxY)
        }
    }

    override func windowDidBecomeKey(_ notification: Notification) {
        mountRestoredContent()
        super.windowDidBecomeKey(notification)
        if let restore = WorkspaceRestore.shared {
            restoreClosed = false
            restore.changed(immediate: true)
            if let focus = focusedSurface, window?.firstResponder === focus {
                restore.activateSelection()
            } else {
                DispatchQueue.main.async { restore.activateSelection() }
            }
        }
        WorkspacePendingCenter.shared.becameKey(self)
        sidebar.recordWorkspaceFocus(window?.firstResponder as? Ghostty.SurfaceView ?? focusedSurface)
        self.relabelTabs()
        // Changing window opacity during deminiaturization can expose the
        // window background before the terminal is composited.
        window?.tabBarView?.needsDisplay = true
    }

    override func windowDidMove(_ notification: Notification) {
        super.windowDidMove(notification)
        guard !deferredContent else { return }
        WorkspaceRestore.shared?.changed()
        self.fixTabBar()

        // Whenever we move save our last position for the next start.
        LastWindowPosition.shared.save(window)
    }

    override func windowDidResize(_ notification: Notification) {
        super.windowDidResize(notification)
        guard !deferredContent else { return }
        WorkspaceRestore.shared?.changed()

        // Whenever we resize save our last position and size for the next start.
        LastWindowPosition.shared.save(window)

        if let window = self.window as? TerminalWindow {
            sidebar.updateWindowWidth(window.frame.width)
            // Expand the title frame to new width.
            // This is needed because when the new window size becomes bigger,
            // window's title will be clipped again.
            window.syncWindowTitleAppearance()
        }
    }

    func windowDidBecomeMain(_ notification: Notification) {
        mountRestoredContent()
        // Key windows already refresh as part of relabelTabs.
        if window?.isKeyWindow != true { sidebar.refresh() }

        // Whenever we get focused, use that as our last window position for
        // restart. This differs from Terminal.app but matches iTerm2 behavior
        // and I think its sensible.
        LastWindowPosition.shared.save(window)

        // Remember our last main
        Self.lastMain = self
    }

    // Called when the window will be encoded. We handle the data encoding here in the
    // window controller.
    func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {
        if usesWorkspaceArchive {
            guard (window.tabGroup?.selectedWindow ?? window) === window else { return }
            state.encode(restoreGroupID.uuidString as NSString, forKey: WorkspaceRestore.referenceKey)
            state.encode(restoreTabID.uuidString as NSString, forKey: "workspaceTab")
            state.encode(1, forKey: "workspaceFormat")
            state.encode(TerminalSidebarMode.workspace.rawValue as NSString, forKey: "workspaceMode")
            state.encode(WorkspaceRestore.shared?.writer.committedGeneration ?? 0, forKey: "workspaceGeneration")
            return
        }
        let data = TerminalRestorableState(from: self)
        data.encode(with: state)
    }

    // MARK: First Responder

    @IBAction func newWindow(_ sender: Any?) {
        if let surface = focusedSurface?.surface {
            ghostty.newWindow(surface: surface)
        } else if focusedSurface?.pendingWorkspaceLaunch?.restoration != nil {
            _ = Self.newWindow(ghostty, withParent: window)
        }
    }

    @IBAction func newTab(_ sender: Any?) {
        if let surface = focusedSurface?.surface {
            ghostty.newTab(surface: surface)
        } else if focusedSurface?.pendingWorkspaceLaunch?.restoration != nil {
            _ = Self.newTab(ghostty, from: window)
        }
    }

    @IBAction func closeTab(_ sender: Any?) {
        guard let window = window else { return }
        guard window.tabGroup?.windows.count ?? 0 > 1 else {
            closeWindow(sender)
            return
        }

        guard surfaceTree.contains(where: { $0.needsConfirmQuit }) else {
            closeTabImmediately()
            return
        }

        confirmClose(
            messageText: "Close Tab?",
            informativeText: "The terminal still has a running process. If you close the tab the process will be killed."
        ) {
            self.closeTabImmediately()
        }
    }

    @IBAction func closeOtherTabs(_ sender: Any?) {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup else { return }

        // If we only have one window then we have no other tabs to close
        guard tabGroup.windows.count > 1 else { return }

        // Check if we have to confirm close.
        guard tabGroup.windows.contains(where: { window in
            // Ignore ourself
            if window == self.window { return false }

            // Ignore non-terminals
            guard let controller = window.windowController as? TerminalController else {
                return false
            }

            // Check if any surfaces require confirmation
            return controller.surfaceTree.contains(where: { $0.needsConfirmQuit })
        }) else {
            self.closeOtherTabsImmediately()
            return
        }

        confirmClose(
            messageText: "Close Other Tabs?",
            informativeText: "At least one other tab still has a running process. If you close the tab the process will be killed."
        ) {
            self.closeOtherTabsImmediately()
        }
    }

    @IBAction func closeTabsOnTheRight(_ sender: Any?) {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup else { return }
        guard let currentIndex = tabGroup.windows.firstIndex(of: window) else { return }

        let tabsToClose = tabGroup.windows.enumerated().filter { $0.offset > currentIndex }
        guard !tabsToClose.isEmpty else { return }

        let needsConfirm = tabsToClose.contains { (_, candidate) in
            guard let controller = candidate.windowController as? TerminalController else {
                return false
            }

            return controller.surfaceTree.contains(where: { $0.needsConfirmQuit })
        }

        if !needsConfirm {
            self.closeTabsOnTheRightImmediately()
            return
        }

        confirmClose(
            messageText: "Close Tabs on the Right?",
            informativeText: "At least one tab to the right still has a running process. If you close the tab the process will be killed."
        ) {
            self.closeTabsOnTheRightImmediately()
        }
    }

    @IBAction func returnToDefaultSize(_ sender: Any?) {
        guard let window, let defaultSize else { return }
        defaultSize.apply(to: window)
    }

    /// Resize the window so that the given surface is the given size, keeping
    /// any zero dimension as is. This is only done if the surface is the only
    /// terminal in the window, since otherwise it would resize other terminals
    /// (including other tabs, which share the window frame).
    func resizeWindow(_ surfaceView: Ghostty.SurfaceView, to size: NSSize) -> Bool {
        guard let window,
              let screen = window.screen ?? NSScreen.main,
              case .leaf(let view) = surfaceTree.root, view == surfaceView,
              !surfaceView.inspectorVisible,
              (window.tabGroup?.windows.count ?? 1) == 1,
              !(fullscreenStyle?.isFullscreen ?? false) else { return false }

        // Resize the window by the change in surface size so the titlebar and
        // any other views are accounted for.
        let dw = size.width > 0 ? size.width - surfaceView.frame.width : 0
        let dh = size.height > 0 ? size.height - surfaceView.frame.height : 0

        // Clamp to the screen first so the terminal is only resized once, and
        // keep the top-left corner in place (the origin is the bottom-left).
        let visible = screen.visibleFrame
        var frame = window.frame
        frame.size.width = min(frame.width + dw, visible.width)
        frame.size.height = min(frame.height + dh, visible.height)
        frame.origin.y = window.frame.maxY - frame.height
        window.setFrame(frame, display: true)
        window.constrainToScreen()
        return true
    }

    private static func closeDetail(_ windows: [NSWindow]) -> String.LocalizationValue {
        for window in windows {
            if let owner = window.windowController as? TerminalController,
               owner.surfaceTree.contains(where: { $0.workspacePersistent != nil }) {
                return "Regular sessions will close. Persistent sessions will disconnect and keep running."
            }
        }
        return "All terminal sessions in this window will be terminated."
    }

    @IBAction override func closeWindow(_ sender: Any?) {
        guard let window = window else { return }

        // We need to check all the windows in our tab group for confirmation
        // if we're closing the window. If we don't have a tabgroup for any
        // reason we check ourselves.
        let windows: [NSWindow] = window.tabGroup?.windows ?? [window]
        let confirmControllers = windows
            .compactMap({ $0.windowController as? TerminalController })
            .filter({ $0.surfaceTree.contains(where: { $0.needsConfirmQuit }) })
        guard
            !confirmControllers.isEmpty
        else {
            closeWindowImmediately()
            return
        }
        if confirmControllers.count == 1 {
            // We call confirmClose on the proper controller so the alert is
            // attached to the window that needs confirmation.
            confirmControllers[0].confirmClose(
                messageText: "Close Window?",
                informativeText: Self.closeDetail(windows),
            ) {
                self.closeWindowImmediately()
            }
            return
        }

        Task {
            let alert = NSAlert.reviewWindowsAlert(
                messageText: "You have \(confirmControllers.count) windows with running processes. Do you want to review these windows before closing?",
                terminateNowButtonTitle: "Close"
            )
            switch await alert.beginSheetModal(for: window) {
            case .alertFirstButtonReturn:
                await reviewWindows(confirmControllers, window: window)
            case .alertSecondButtonReturn:
                closeWindowImmediately()
            default:
                break
            }
        }
    }

    private func reviewWindows(_ controllers: [TerminalController], window: NSWindow) async {
        for controller in controllers {
            let response = await controller.confirmCloseAsync(
                messageText: "Close Window?",
                informativeText: Self.closeDetail([window]),
            )

            if [.OK, .alertFirstButtonReturn].contains(response) {
                // Close this tab
                controller.closeTabImmediately()
                continue
            } else {
                // Cancel the review
                return
            }
        }
    }

    @IBAction func toggleGhosttyFullScreen(_ sender: Any?) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.toggleFullscreen(surface: surface)
    }

    @IBAction func toggleTerminalInspector(_ sender: Any?) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.toggleTerminalInspector(surface: surface)
    }

    // MARK: - TerminalViewDelegate

    override func focusedSurfaceDidChange(to: Ghostty.SurfaceView?) {
        if let restore = WorkspaceRestore.shared {
            restore.changed()
            DispatchQueue.main.async { restore.activateSelection() }
        }
        let selectionChanged = focusedSurface !== to
        bindFocusedSurface(to)
        sidebar.recordWorkspaceFocus(to, selectionChanged: selectionChanged)
        WorkspacePendingNavigation.shared.focusChanged(in: self, to: to)
    }

    /// Rebind title, directory and appearance while moving panes. Only a real
    /// focus event should mark replies read or update workspace recency.
    override func bindFocusedSurface(_ surface: Ghostty.SurfaceView?) {
        if surface !== focusedSurface { sidebar.timeline?.close(restore: false) }
        super.bindFocusedSurface(surface)

        // We always cancel our event listener
        surfaceAppearanceCancellables.removeAll()

        // When our focus changes, we update our window appearance based on the
        // currently focused surface.
        guard let focusedSurface else {
            sidebar.current.location = nil
            return
        }
        syncAppearance(focusedSurface.derivedConfig)

        // Bind both views to the same surface, including focus transfers during split moves.
        focusedSurface.$pwd
            .combineLatest(focusedSurface.$pendingWorkspaceLaunch, focusedSurface.$error)
            .map { [id = focusedSurface.id] path, pending, error -> WorkspaceSessionLocation? in
                // A failed launch can still have a configured pwd even though it has no PTY.
                guard error == nil else { return nil }
                return WorkspaceSessionLocation(id: id, path: path, pending: pending != nil)
            }
            .removeDuplicates()
            .sink { [weak self] in self?.sidebar.current.location = $0 }
            .store(in: &surfaceAppearanceCancellables)
        focusedSurface.$derivedConfig
            .dropFirst()
            .sink { [weak self, weak focusedSurface] _ in self?.syncAppearanceOnPropertyChange(focusedSurface) }
            .store(in: &surfaceAppearanceCancellables)
        focusedSurface.$backgroundColor
            .dropFirst()
            .sink { [weak self, weak focusedSurface] _ in self?.syncAppearanceOnPropertyChange(focusedSurface) }
            .store(in: &surfaceAppearanceCancellables)
    }

    private func syncAppearanceOnPropertyChange(_ surface: Ghostty.SurfaceView?) {
        guard let surface else { return }
        DispatchQueue.main.async { [weak self, weak surface] in
            guard let surface else { return }
            guard let self else { return }
            guard self.focusedSurface == surface else { return }
            self.syncAppearance(surface.derivedConfig)
        }
    }

    // MARK: - Notifications

    @objc private func onMoveTab(notification: SwiftUI.Notification) {
        guard let target = ownedSurface(for: notification) else { return }
        guard target == self.focusedSurface else { return }
        guard let window = self.window else { return }

        // Get the move action
        guard let action = notification.userInfo?[Notification.Name.GhosttyMoveTabKey] as? Ghostty.Action.MoveTab else { return }
        guard action.amount != 0 else { return }

        // Determine our current selected index
        guard let windowController = window.windowController else { return }
        guard let tabGroup = windowController.window?.tabGroup else { return }
        guard let selectedWindow = tabGroup.selectedWindow else { return }
        let tabbedWindows = tabGroup.windows
        guard tabbedWindows.count > 0 else { return }
        guard let selectedIndex = tabbedWindows.firstIndex(where: { $0 == selectedWindow }) else { return }

        // Determine the final index we want to insert our tab
        let finalIndex: Int
        if action.amount < 0 {
            finalIndex = selectedIndex - min(selectedIndex, -action.amount)
        } else {
            let remaining: Int = tabbedWindows.count - 1 - selectedIndex
            finalIndex = selectedIndex + min(remaining, action.amount)
        }

        // If our index is the same we do nothing
        guard finalIndex != selectedIndex else { return }

        // Get our target window
        let targetWindow = tabbedWindows[finalIndex]

        // Moving tabs on macOS 26 RC causes very nasty visual glitches in the titlebar tabs.
        // I believe this is due to messed up constraints for our hacky tab bar. I'd like to
        // find a better workaround. For now, this improves things dramatically.
        //
        // Reproduction: titlebar tabs, create two tabs, "move tab left"
        if #available(macOS 26, *) {
            if window is TitlebarTabsTahoeTerminalWindow {
                // Move the tabs we pass over to the other side of our tab
                // instead of moving our tab: removing the selected tab makes
                // AppKit briefly show a neighbor.
                if action.amount < 0 {
                    for passed in tabbedWindows[finalIndex..<selectedIndex].reversed() {
                        tabGroup.removeWindow(passed)
                        selectedWindow.addTabbedWindowSafely(passed, ordered: .above)
                    }
                } else {
                    for passed in tabbedWindows[(selectedIndex + 1)...finalIndex] {
                        tabGroup.removeWindow(passed)
                        selectedWindow.addTabbedWindowSafely(passed, ordered: .below)
                    }
                }

                return
            }
        }

        // Begin a group of window operations to minimize visual updates
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0

        // Remove and re-add the window in the correct position
        tabGroup.removeWindow(selectedWindow)
        targetWindow.addTabbedWindowSafely(selectedWindow, ordered: action.amount < 0 ? .below : .above)

        // Ensure our window remains selected
        selectedWindow.makeKey()

        NSAnimationContext.endGrouping()
    }

    @objc private func onGotoTab(notification: SwiftUI.Notification) {
        guard let target = ownedSurface(for: notification) else { return }
        guard target == self.focusedSurface else { return }
        guard let window = self.window else { return }

        // Get the tab index from the notification
        guard let tabEnumAny = notification.userInfo?[Ghostty.Notification.GotoTabKey] else { return }
        guard let tabEnum = tabEnumAny as? ghostty_action_goto_tab_e else { return }
        let tabIndex: Int32 = tabEnum.rawValue

        guard let windowController = window.windowController else { return }
        guard let tabGroup = windowController.window?.tabGroup else { return }
        let tabbedWindows = tabGroup.windows

        // This will be the index we want to actual go to
        let finalIndex: Int

        // An index that is invalid is used to signal some special values.
        if tabIndex <= 0 {
            guard let selectedWindow = tabGroup.selectedWindow else { return }
            guard let selectedIndex = tabbedWindows.firstIndex(where: { $0 == selectedWindow }) else { return }

            if tabIndex == GHOSTTY_GOTO_TAB_PREVIOUS.rawValue {
                if selectedIndex == 0 {
                    finalIndex = tabbedWindows.count - 1
                } else {
                    finalIndex = selectedIndex - 1
                }
            } else if tabIndex == GHOSTTY_GOTO_TAB_NEXT.rawValue {
                if selectedIndex == tabbedWindows.count - 1 {
                    finalIndex = 0
                } else {
                    finalIndex = selectedIndex + 1
                }
            } else if tabIndex == GHOSTTY_GOTO_TAB_LAST.rawValue {
                finalIndex = tabbedWindows.count - 1
            } else {
                return
            }
        } else {
            // The configured value is 1-indexed.
            guard tabIndex >= 1 else { return }

            // If our index is outside our boundary then we use the max
            finalIndex = min(Int(tabIndex - 1), tabbedWindows.count - 1)
        }

        guard finalIndex >= 0 else { return }
        let targetWindow = tabbedWindows[finalIndex]
        targetWindow.makeKeyAndOrderFront(nil)
    }

    @objc private func onCloseTab(notification: SwiftUI.Notification) {
        guard ownedSurface(for: notification) != nil else { return }
        closeTab(self)
    }

    @objc private func onCloseOtherTabs(notification: SwiftUI.Notification) {
        guard ownedSurface(for: notification) != nil else { return }
        closeOtherTabs(self)
    }

    @objc private func onCloseTabsOnTheRight(notification: SwiftUI.Notification) {
        guard ownedSurface(for: notification) != nil else { return }
        closeTabsOnTheRight(self)
    }

    @objc private func onCloseWindow(notification: SwiftUI.Notification) {
        guard ownedSurface(for: notification) != nil else { return }
        closeWindow(self)
    }

    @objc private func onResetWindowSize(notification: SwiftUI.Notification) {
        guard ownedSurface(for: notification) != nil else { return }
        returnToDefaultSize(nil)
    }

    @objc private func onToggleFullscreen(notification: SwiftUI.Notification) {
        guard let target = ownedSurface(for: notification) else { return }
        guard target == self.focusedSurface else { return }

        // Get the fullscreen mode we want to toggle
        let fullscreenMode: FullscreenMode
        if let any = notification.userInfo?[Ghostty.Notification.FullscreenModeKey],
           let mode = any as? FullscreenMode {
            fullscreenMode = mode
        } else {
            Ghostty.logger.warning("no fullscreen mode specified or invalid mode, doing nothing")
            return
        }

        toggleFullscreen(mode: fullscreenMode)
    }

    struct DerivedConfig {
        let backgroundColor: Color
        let saveWindowState: Bool
        let macosWindowButtons: Ghostty.MacOSWindowButtons
        let macosTitlebarStyle: Ghostty.Config.MacOSTitlebarStyle
        let maximize: Bool
        let windowPositionX: Int16?
        let windowPositionY: Int16?

        init() {
            self.backgroundColor = Color(NSColor.windowBackgroundColor)
            self.saveWindowState = true
            self.macosWindowButtons = .visible
            self.macosTitlebarStyle = .default
            self.maximize = false
            self.windowPositionX = nil
            self.windowPositionY = nil
        }

        init(_ config: Ghostty.Config) {
            self.backgroundColor = config.backgroundColor
            self.saveWindowState = config.windowSaveState != "never"
            self.macosWindowButtons = config.macosWindowButtons
            self.macosTitlebarStyle = config.macosTitlebarStyle
            self.maximize = config.maximize
            self.windowPositionX = config.windowPositionX
            self.windowPositionY = config.windowPositionY
        }
    }
}

// MARK: NSMenuItemValidation

extension TerminalController {
    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if sidebar.gitPreview != nil, item.action != #selector(showLightSidebar),
           item.action != #selector(showProjectWorkspace) { return false }
        if item.action == #selector(newWindow(_:)) { return true }
        // The terminal and its command palette stay mounted under Local Tasks.
        // Only allow commands that act on the visible page or its navigation.
        if item.action == #selector(toggleWorkspaceCanvas(_:)) {
            item.title = sidebar.canvasTitle
            return sidebar.isAvailable && sidebar.mode == .workspace && window?.attachedSheet == nil
        }
        if sidebar.coversTerminal && item.action != #selector(showSessionSwitcher) {
            switch item.action {
            case #selector(BaseTerminalController.close(_:)), #selector(toggleTerminalSidebar),
                 #selector(showLightSidebar), #selector(showProjectWorkspace):
                break
            default: return false
            }
        }
        switch item.action {
        case #selector(showGitChanges):
            return canShowGitChanges

        case #selector(toggleTerminalSidebar):
            item.title = sidebar.isVisible ? localized("Hide Sidebar") : localized("Show Sidebar")
            return sidebar.isAvailable

        case #selector(showSessionSwitcher):
            return canShowSessionSwitcher

        case #selector(showLightSidebar), #selector(showProjectWorkspace):
            let mode: TerminalSidebarMode = item.action == #selector(showLightSidebar) ? .light : .workspace
            item.state = sidebar.mode == mode ? .on : .off
            return sidebar.isAvailable

        case #selector(tidyTerminals):
            return canTidyTerminals

        case #selector(closeTabsOnTheRight):
            guard let window, let tabGroup = window.tabGroup else { return false }
            guard let currentIndex = tabGroup.windows.firstIndex(of: window) else { return false }
            return tabGroup.windows.indices.contains { $0 > currentIndex }

        case #selector(returnToDefaultSize):
            guard let window else { return false }

            // Native fullscreen windows can't revert to default size.
            if window.styleMask.contains(.fullScreen) {
                return false
            }

            // If we're fullscreen at all then we can't change size
            if fullscreenStyle?.isFullscreen ?? false {
                return false
            }

            // If our window is already the default size or we don't have a
            // default size, then disable.
            return defaultSize?.isChanged(for: window) ?? false

        default:
            return super.validateMenuItem(item)
        }
    }
}

// MARK: Default Size

extension TerminalController {
    /// The possible default sizes for a terminal. The size can't purely be known as a
    /// window frame because if we set `window-width/height` then it is based
    /// on content size.
    enum DefaultSize {
        /// A frame, set with `window.setFrame`
        case frame(NSRect)

        /// A content size, set with `window.setContentSize`
        case contentIntrinsicSize

        func isChanged(for window: NSWindow) -> Bool {
            switch self {
            case .frame(let rect):
                return window.frame != rect
            case .contentIntrinsicSize:
                guard let view = window.contentView else {
                    return false
                }

                return view.frame.size != view.intrinsicContentSize
            }
        }

        func apply(to window: NSWindow) {
            switch self {
            case .frame(let rect):
                window.setFrame(rect, display: true)
            case .contentIntrinsicSize:
                guard let size = window.contentView?.intrinsicContentSize else {
                    return
                }

                window.setContentSize(size)
                window.constrainToScreen()
            }
        }
    }

    private var defaultSize: DefaultSize? {
        if derivedConfig.maximize, let screen = window?.screen ?? NSScreen.main {
            // Maximize takes priority, we take up the full screen we're on.
            return .frame(screen.visibleFrame)
        } else if focusedSurface?.initialSize != nil {
            // Initial size as requested by the configuration (e.g. `window-width`)
            // takes next priority.
            return .contentIntrinsicSize
        } else {
            return nil
        }
    }
}
