import AppKit
import Combine

@MainActor
final class WorkspaceCanvas: ObservableObject {
    weak var model: TerminalSidebarModel?
    @Published var layout: WorkspaceCanvasLayout
    @Published var selection: Set<UUID> = []
    @Published var marquee: CGRect?
    @Published var guides = [WorkspaceCanvasLayout.Guide]()
    weak var inputView: NSView?
    @Published var editing: UUID? {
        didSet {
            guard oldValue != nil, editing == nil else { return }
            // SwiftUI releases the field editor after dismissing the note.
            DispatchQueue.main.async { [weak self] in self?.restoreBrowsingFocus() }
        }
    }
    var size = CGSize.zero
    private var needsFit: Bool

    init(_ model: TerminalSidebarModel) {
        self.model = model
        let saved = model.windowCanvasLayout
        layout = saved ?? WorkspaceCanvasLayout()
        needsFit = saved == nil
        if let id = model.focusedSession?.id { selection = [id] }
    }

    var sections: [WorkspaceSection] {
        guard let model else { return [] }
        return model.workspaceSections(in: .shared, tabs: model.windowTabs)
    }

    var sessions: [Ghostty.SurfaceView] { sections.flatMap(\.sessions) }

    var groups: [WorkspaceTaskGroup] {
        sections.flatMap { section in
            let ids = Set(section.sessions.compactMap { $0.workspaceSession.groupID })
            return (section.project?.groups ?? []).filter { ids.contains($0.id) }
        }
    }

    var ids: [UUID] { sessions.map(\.id) + groups.filter { $0.note != nil }.map(\.id) }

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
        let ids = self.ids
        if layout.frames.keys.allSatisfy({ !ids.contains($0) }) { needsFit = true }
        layout.reconcile(ids)
        for id in layout.resized { applySize(id) }
        selection.formIntersection(ids)
        if let editing, !ids.contains(editing) { self.editing = nil }
        if needsFit, size.width > 0, size.height > 0, !ids.isEmpty {
            layout.fit(in: size)
            needsFit = false
        }
        save()
    }

    func resizeViewport(_ next: CGSize) {
        var fitted = layout
        fitted.fit(in: size)
        size = next
        // Keep manual views anchored. A fitted view should stay fitted.
        if fitted == layout {
            layout.fit(in: next)
            save()
        }
    }

    func restoreBrowsingFocus() {
        guard model?.canvas === self, editing == nil, let inputView,
              let window = inputView.window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(inputView)
    }

    func locate(_ surface: Ghostty.SurfaceView) {
        editing = nil
        restoreBrowsingFocus()
        if layout.frames[surface.id] == nil { update(size: size) }
        selection = [surface.id]
        if size != .zero { layout.locate(surface.id, in: size) }
        model?.objectWillChange.send()
        model?.current.window?.invalidateRestorableState()
    }

    func arrange() {
        let targets = selection.count > 1 ? ids.filter(selection.contains) : ids
        layout.arrange(targets)
        layout.fit(in: size)
        save()
    }

    func save() {
        guard let model, model.canvas === self else { return }
        for tab in model.windowTabs {
            guard let owner = tab.window?.terminalController, owner.sidebar.mode == .workspace else { continue }
            guard owner.sidebar.savedCanvas != layout else { continue }
            owner.sidebar.savedCanvas = layout
            tab.window?.invalidateRestorableState()
        }
    }

    func enter() {
        guard let model, model.canvas === self else { return }
        if let surface = selected {
            model.selectSession(surface, enteringFromCanvas: true)
        } else if let id = selection.first, selection.count == 1, groups.contains(where: { $0.id == id }) {
            editNote(id)
        }
    }

    func editNote(_ id: UUID) {
        guard let group = groups.first(where: { $0.id == id }), !WorkspaceServices.shared.hidden else { return }
        if group.note == nil {
            WorkspaceCatalog.shared.setCanvasNote("", for: id)
            let anchor = sessions.first { $0.workspaceSession.groupID == id }
            if let anchor, let frame = layout.frames[anchor.id] {
                var note = CGRect(x: frame.maxX + 28, y: frame.minY, width: 340, height: 232)
                while layout.frames.values.contains(where: { $0.intersects(note) }) {
                    note.origin.y += note.height + 28
                }
                layout.frames[id] = note
            }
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
        return activeCanvas?.layout ?? savedCanvas ?? windowTabs.lazy.compactMap {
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
        if canvas != nil { return localized("Terminal View") }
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
            (window as? TerminalWindow)?.consumeShortcutPress(event)
        }
        if sidebar.canvas == nil { sidebar.openCanvas() } else { sidebar.closeCanvas() }
    }
}
