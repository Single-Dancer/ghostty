import AppKit
import Combine

@MainActor
final class WorkspaceCanvas: ObservableObject {
    weak var model: TerminalSidebarModel?
    // Panning changes geometry on every pointer event. Only a change in
    // magnification also needs to update the toolbar and its menus.
    @MainActor final class Viewport: ObservableObject {
        @Published var layout: WorkspaceCanvasLayout

        init(_ layout: WorkspaceCanvasLayout) {
            self.layout = layout
        }
    }

    let viewport: Viewport
    var layout: WorkspaceCanvasLayout {
        get { viewport.layout }
        set {
            if newValue.scale != viewport.layout.scale { objectWillChange.send() }
            viewport.layout = newValue
        }
    }

    @Published var selection: Set<UUID> = [] {
        didSet {
            if selection.count == 1 { endpoint = selection.first }
            if let endpoint, !selection.contains(endpoint) { self.endpoint = nil }
        }
    }
    var endpoint: UUID? {
        didSet {
            // Selecting another visible card need not move the viewport.
            if endpoint != oldValue, model?.canvas === self { WorkspaceRestore.shared?.changed() }
        }
    }
    @Published var creatingNeighbor = false
    @Published var marquee: CGRect?
    @Published var guides = [WorkspaceCanvasLayout.Guide]()
    weak var inputView: WorkspaceCanvasInput.InputView?
    @Published var inline: WorkspaceCanvasInline? {
        didSet {
            // Return can enter the selected card without changing the sidebar selection.
            if (oldValue == nil) != (inline == nil), let model, model.canvas === self {
                model.objectWillChange.send()
            }
        }
    }
    @Published var inlineUnavailable = false
    @Published var editing: UUID? {
        didSet {
            guard oldValue != nil, editing == nil else { return }
            // SwiftUI releases the field editor after dismissing the note.
            DispatchQueue.main.async { [weak self] in self?.restoreBrowsingFocus() }
        }
    }
    var size = CGSize.zero
    private var needsInitialLayout: Bool

    init(_ model: TerminalSidebarModel) {
        self.model = model
        let saved = model.windowCanvasLayout
        viewport = Viewport(saved ?? WorkspaceCanvasLayout())
        needsInitialLayout = saved == nil
        if let id = model.focusedSession?.id { selection = [id] }
    }

    var sections: [WorkspaceSection] {
        guard let model else { return [] }
        return model.workspaceSections(in: .shared, tabs: model.windowTabs)
    }

    var sessions: [Ghostty.SurfaceView] { sections.flatMap(\.sessions) }

    var groups: [WorkspaceTaskGroup] {
        sections.flatMap(\.canvasGroups).compactMap(\.task)
    }

    /// Compact and grid arrangements use workspace order, with notes last.
    private var cards: (ids: [UUID], groups: [WorkspaceCanvasGroup]) {
        let sections = self.sections
        let groups = sections.flatMap(\.canvasGroups)
        return (sections.flatMap(\.entries).map(\.id) + groups.compactMap(\.note), groups)
    }

    var ids: [UUID] { cards.ids }

    var selected: Ghostty.SurfaceView? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return sessions.first { $0.id == id }
    }

    var selectedSection: WorkspaceSection? {
        guard !selection.isEmpty else { return nil }
        return sections.first { $0.project != nil && selection.isSubset(of: $0.entries.map(\.id)) }
    }

    func update(size: CGSize) {
        self.size = size
        let (ids, batches) = cards
        if Set(layout.frames.keys).isDisjoint(with: ids) { needsInitialLayout = true }
        var result = layout
        result.reconcile(ids, groups: batches, width: size.width)
        if needsInitialLayout, let compact = result.compacted(ids, groups: batches, in: size) {
            result = compact
            result.fit(in: size, groups: batches)
            needsInitialLayout = false
        }
        layout = result
        selection.formIntersection(ids)
        if let editing, !ids.contains(editing) { self.editing = nil }
        // A sibling or note can disappear during IME composition. Preserve
        // the live viewport only while the same renderer is still selected.
        if let inline, selected !== inline.surface || !repositionInline(in: size) {
            endInline()
        }
        for id in layout.resized where id != inline?.surface.id { applySize(id) }
        save()
    }

    private func repositionInline(in size: CGSize) -> Bool {
        guard let inline, let frame = layout.frames[inline.surface.id] else { return false }
        return inline.reposition(card: layout.screen(frame, in: size), in: size)
    }

    func resizeViewport(_ next: CGSize) {
        // SwiftUI may first present the canvas before its viewport has a size.
        if needsInitialLayout, next.width > 0, next.height > 0 {
            update(size: next)
            return
        }
        // Keep a live card at its current scale while the window resizes.
        if repositionInline(in: next) {
            size = next
            return
        }
        endInline()
        var fitted = layout
        let groups = layout.outlinedGroups == nil ? [] : sections.flatMap(\.canvasGroups)
        fitted.fit(in: size, groups: groups)
        size = next
        // Keep manual views anchored. A fitted view should stay fitted.
        if fitted == layout {
            layout.fit(in: next, groups: groups)
            save()
        }
    }

    func restoreBrowsingFocus() {
        guard model?.canvas === self, editing == nil, inline == nil, let inputView,
              let window = inputView.window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(inputView)
    }

    func locate(_ surface: Ghostty.SurfaceView) {
        endInline()
        editing = nil
        restoreBrowsingFocus()
        if layout.frames[surface.id] == nil { update(size: size) }
        selection = [surface.id]
        if size != .zero { layout.locate(surface.id, in: size) }
        model?.objectWillChange.send()
        model?.current.window?.invalidateRestorableState()
    }

    enum Arrangement {
        case compact, taskGroups, grid
    }

    func arrange(_ mode: Arrangement = .compact) {
        let (ids, groups) = cards
        let targets = selection.count > 1 ? ids.filter(selection.contains) : ids
        let candidate: WorkspaceCanvasLayout?
        switch mode {
        case .compact:
            candidate = layout.compacted(targets, groups: groups, in: size)
        case .taskGroups:
            candidate = layout.packed(Set(targets), groups: groups, in: size)
        case .grid:
            candidate = layout.arrangedInGrid(targets, groups: groups, in: size)
        }
        guard var result = candidate else { return }
        result.fit(in: size, groups: groups)
        layout = result
        save()
    }

    // Restoring provisional frames would skip compact packing at the first usable viewport size.
    fileprivate var restorableLayout: WorkspaceCanvasLayout? {
        needsInitialLayout ? nil : layout
    }

    func save() {
        guard let layout = restorableLayout, let model, model.canvas === self else { return }
        for tab in model.windowTabs {
            guard let owner = tab.window?.terminalController, owner.sidebar.mode == .workspace else { continue }
            guard owner.sidebar.savedCanvas != layout else { continue }
            owner.sidebar.savedCanvas = layout
            tab.window?.invalidateRestorableState()
        }
    }

    func activateCard(_ id: UUID) {
        guard inputView?.isDragging != true, model?.canvas === self, editing == nil, ids.contains(id) else { return }
        // VoiceOver can reach a different card without a mouse-down first.
        let returning = inline != nil
        endInline()
        selection = [id]
        model?.objectWillChange.send()
        if !returning { enter() }
    }

    func enter() {
        guard inputView?.isDragging != true, let model, model.canvas === self, inline == nil, editing == nil else { return }
        if let surface = selected {
            // A paused launch has no PTY to mount. Its recovery controls
            // live on the complete terminal page.
            if surface.surface == nil {
                openFullTerminal()
            } else {
                beginInline(surface)
            }
        } else if let id = selection.first, selection.count == 1, groups.contains(where: { $0.id == id }) {
            editNote(id)
        }
    }

    func editNote(_ id: UUID) {
        guard inline == nil, let group = groups.first(where: { $0.id == id }), !WorkspaceServices.shared.hidden else { return }
        if group.note == nil {
            WorkspaceCatalog.shared.setCanvasNote("", for: id)
            update(size: size)
        }
        selection = [id]
        layout.locate(id, in: size)
        editing = id
        save()
    }

    func assign(to id: UUID?) {
        guard let section = selectedSection else { return }
        let changed = section.moveMembers(selection, to: id)
        for surface in changed { surface.updateLaunchGroup(in: .shared) }
        if let id, let project = section.project {
            WorkspaceCatalog.shared.setGroupCollapsed(false, in: project.id, groupID: id)
        }
        model?.objectWillChange.send()
        update(size: size)
    }
}

extension TerminalSidebarModel {
    var activeCanvas: WorkspaceCanvas? {
        guard let selected = current.window?.tabGroup?.selectedWindow else { return canvas }
        return (selected.windowController as? TerminalController)?.sidebar.canvas
    }

    var canvasReturnTabs: [TerminalWindow] {
        guard canvasInput != nil || canvas != nil, let window = current.window,
              window.tabGroup?.selectedWindow === window else { return [] }
        return windowTabs.compactMap(\.window).filter { $0 !== window }
    }

    var windowCanvasLayout: WorkspaceCanvasLayout? {
        guard mode == .workspace else { return nil }
        // A newly added tab may be asked to save before it ever opens the canvas.
        return activeCanvas?.restorableLayout ?? savedCanvas ?? windowTabs.lazy.compactMap {
            $0.window?.terminalController?.sidebar.savedCanvas
        }.first
    }

    func prepareCanvasForTabSelection() {
        // Native tab selection and split detachment bypass selectSession. Retire
        // the old board before its stale layout or backing sizes can win again.
        guard mode == .workspace, let window = current.window, window.contentView != nil else { return }
        for case let other as TerminalWindow in window.tabGroup?.windows ?? [] where other !== window {
            other.terminalController?.sidebar.closeCanvas(restoreFocus: false)
        }
        // A tab dragged into a different window is no longer reachable
        // when the source canvas enumerates its remaining sessions.
        guard canvas == nil, let owner = window.terminalController else { return }
        for surface in owner.surfaceTree where surface.canvasContentSize != nil { surface.canvasContentSize = nil }
    }

    var coversTerminal: Bool { showsServices || canvas != nil }
    var canvasTitle: String {
        if canvas?.inline != nil { return localized("Back to Browsing") }
        if canvas != nil { return localized("Back to Terminal") }
        return canvasInput == nil ? localized("Session Canvas") : localized("Back to Canvas")
    }

    func openCanvas() {
        guard mode == .workspace, canvas == nil, let window = current.window,
              let owner = window.terminalController, window.attachedSheet == nil else { return }
        // AppKit may change selectedWindow without sending a key-window event.
        // Bind the current group before relying on selection notifications.
        refresh()
        timeline?.close(restore: false)
        closeServices(restoreFocus: false)
        owner.closeGitPreview(restoreFocus: false)
        owner.commandPaletteIsShowing = false
        WorkspaceServices.shared.updateProtection()
        canvasInput = nil
        owner.workspaceFocus.cancelSelection()
        canvas = WorkspaceCanvas(self)
        window.makeFirstResponder(nil)
        owner.syncSurfaceTreeOcclusionState()
    }

    func closeCanvas(restoreFocus: Bool = true) {
        guard let canvas else { return }
        canvas.endInline()
        if savedCanvas != canvas.layout { canvas.save() }
        if !canvas.layout.resized.isEmpty {
            for surface in canvas.sessions where surface.canvasContentSize != nil { surface.canvasContentSize = nil }
        }
        self.canvas = nil
        current.window?.terminalController?.syncSurfaceTreeOcclusionState()
        guard restoreFocus, let window = current.window, let owner = window.terminalController else { return }
        if let target = focusedSession, owner.surfaceTree.contains(target), target.window === window {
            window.makeFirstResponder(target)
        } else if let remaining = owner.surfaceTree.first(where: { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }) {
            // A closed split's automatic refocus was suppressed during browsing.
            // Only the explicit return to terminal view may focus its neighbor.
            selectSession(remaining)
        }
    }
}

extension TerminalController {
    @IBAction func toggleWorkspaceCanvas(_ sender: Any?) {
        guard sidebar.mode == .workspace else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown {
            guard !event.isARepeat else { return }
            (window as? TerminalWindow)?.consumeCanvasShortcut(event)
        }
        if let canvas = sidebar.canvas, canvas.inline != nil {
            canvas.endInline()
        } else if sidebar.canvas == nil {
            sidebar.openCanvas()
        } else {
            sidebar.closeCanvas()
        }
    }
}
