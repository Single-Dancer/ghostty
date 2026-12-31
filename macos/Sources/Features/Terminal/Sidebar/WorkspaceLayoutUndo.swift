import AppKit

/// One reversible transfer between native tabs. Closing a tab removes all
/// undo actions targeting its controller, so only the app owns this action.
@MainActor
struct WorkspaceLayoutTransfer {
    typealias Surface = Ghostty.SurfaceView
    typealias Tree = SplitTree<Surface>

    @MainActor
    private struct Tab {
        let tree: Tree
        let focus: Surface?
        // Unlike ordinary tabs, an empty Little Terminal is hidden and can
        // acquire a new shell while the old transfer is still undoable.
        weak var emptyOwner: LittleTerminalController?

        var owner: BaseTerminalController? {
            if tree.isEmpty {
                guard let emptyOwner, emptyOwner.surfaceTree.isEmpty else { return nil }
                return emptyOwner
            }
            return BaseTerminalController.liveOwner(of: tree)
        }

        func install(in owner: BaseTerminalController) {
            owner.surfaceTree = tree
            owner.bindFocusedSurface(focus)
        }
    }

    private let source: Tab
    private let remaining: Tab?
    private let destination: Tab?
    private let result: Tab
    private let previous: Surface
    private let foreground: Surface
    private let sameGroup: Bool
    private let name: String

    static func perform(
        moving surface: Surface,
        from origin: BaseTerminalController,
        to target: BaseTerminalController?,
        result: Tree,
        foreground: Surface
    ) -> Bool {
        // An asynchronous drop can outlive validation or change destinations.
        // Little Terminal only owns a single shell and can never receive a split.
        guard !(target is LittleTerminalController) else { return false }
        let tree = origin.surfaceTree
        guard let node = tree.root?.node(view: surface), target != nil || tree.isSplit else { return false }
        let removed = tree.removing(node)
        let remaining: Tab?
        if removed.isEmpty {
            remaining = (origin as? LittleTerminalController).map {
                Tab(tree: removed, focus: nil, emptyOwner: $0)
            }
        } else {
            let next = origin.focusedSurface.flatMap { removed.contains($0) ? $0 : nil }
                ?? tree.focusTarget(for: tree.first === surface ? .next : .previous, from: node)
            remaining = Tab(tree: removed, focus: next)
        }
        let group = origin.window?.tabGroup
        return Self(
            source: Tab(tree: tree, focus: origin.focusedSurface ?? tree.first),
            remaining: remaining,
            destination: target.map { Tab(tree: $0.surfaceTree, focus: foreground) },
            result: Tab(tree: result, focus: surface),
            previous: foreground,
            foreground: surface,
            sameGroup: target == nil || (group != nil && group === target?.window?.tabGroup),
            name: target == nil ? "Move to Separate Tab" : "Move Split"
        ).apply()
    }

    private func apply(restoring state: TerminalController.UndoState? = nil) -> Bool {
        // Check both owners before modifying either tree. A stale operation
        // must never overwrite a new split or remove a pane from just one tab.
        guard let origin = source.owner, let parent = origin.window else { return false }
        let target = destination?.owner
        if destination != nil {
            guard let target, target !== origin else { return false }
            if sameGroup {
                guard let group = parent.tabGroup, group === target.window?.tabGroup else { return false }
            }
        } else if sameGroup {
            guard let tab = origin as? TerminalController, remaining != nil, parent.tabbingMode != .disallowed else {
                return false
            }
            if let style = tab.fullscreenStyle, style.isFullscreen && !style.supportsTabs { return false }
        } else {
            guard remaining != nil, state != nil else { return false }
        }

        let undoManager = origin.undoManager
        let closed = remaining == nil ? (origin as? TerminalController)?.undoState : nil
        if let remaining {
            remaining.install(in: origin)
        } else if let target {
            // Closing the selected tab lets AppKit activate an arbitrary
            // neighbour. Select the actual destination before closing it.
            if result.tree.contains(foreground) {
                target.workspaceFocus.select(foreground.id) {
                    target.window?.makeKeyAndOrderFront(nil)
                } focus: { .finished }
            } else {
                select(foreground, in: target)
            }
            origin.surfaceTree = .init()
        }

        if let target {
            result.install(in: target)
        } else if !sameGroup, let state {
            // A native cross-window drop must restore its original window or
            // surviving tab group, never create a tab in the receiving window.
            _ = TerminalController(origin.ghostty, with: state)
        } else if !createTab(in: origin, parent: parent, restoring: state) {
            source.install(in: origin)
            select(previous, in: origin)
            return false
        }
        select(foreground, in: target ?? origin)

        let inverse = Self(
            source: result,
            remaining: destination,
            destination: remaining,
            result: source,
            previous: foreground,
            foreground: previous,
            sameGroup: sameGroup,
            name: name
        )
        undoManager?.registerUndo(withTarget: origin.ghostty, expiresAfter: origin.undoExpiration) { _ in
            _ = inverse.apply(restoring: closed)
        }
        undoManager?.setActionName(key: name)
        return true
    }

    private func select(_ surface: Surface, in anchor: BaseTerminalController) {
        guard let owner = BaseTerminalController.controller(owning: surface),
              owner.window?.contentView != nil else { return }
        if sameGroup, owner !== anchor {
            guard let group = anchor.window?.tabGroup, group === owner.window?.tabGroup else { return }
        }
        if let tab = owner as? TerminalController {
            tab.sidebar.selectSession(surface)
        } else {
            owner.focusSurface(surface)
        }
    }

    private func createTab(
        in controller: BaseTerminalController,
        parent: NSWindow,
        restoring state: TerminalController.UndoState?
    ) -> Bool {
        guard let origin = controller as? TerminalController else { return false }
        let tab = TerminalController(origin.ghostty, withSurfaceTree: result.tree)
        tab.isBackgroundOpaque = origin.isBackgroundOpaque
        tab.sidebar.inheritLayout(from: origin.sidebar)
        let windows = parent.tabGroup?.windows ?? [parent]
        let anchor: NSWindow
        let order: NSWindow.OrderingMode
        if let index = state?.tabIndex, windows.indices.contains(index) {
            anchor = windows[index]
            order = .below
        } else {
            let append = state != nil || origin.ghostty.config.windowNewTabPosition == "end"
            anchor = append ? windows.last ?? parent : parent
            order = .above
        }
        // AppKit briefly activates a restored background tab while showing
        // it. Suppress focus history and unread acknowledgements until the
        // real selection below takes over on this same run-loop turn.
        if result.focus !== foreground {
            tab.workspaceFocus.select(foreground.id) {} focus: { .finished }
        }
        guard let child = tab.window as? TerminalWindow, child.tabbingMode != .disallowed,
              anchor.addTabbedWindowSafely(child, ordered: order),
              tab.showWindowSafely(nil), parent.tabGroup?.windows.contains(child) == true else {
            tab.surfaceTree = .init()
            return false
        }
        if let state { child.tabColor = state.tabColor }
        tab.bindFocusedSurface(result.focus)
        tab.sidebar.refresh()
        tab.relabelTabs()
        return true
    }
}
