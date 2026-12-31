import AppKit
import QuartzCore

extension Ghostty.SurfaceView {
    /// A focused terminal may still be showing history. Wait for the renderer
    /// to confirm the last row is on screen before acknowledging a reply.
    var workspaceReplyVisible: Bool {
        guard let window, window.isKeyWindow, window.firstResponder === self,
              window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
              let scrollbar, scrollbar.len > 0, scrollbar.offset <= scrollbar.total else { return false }
        if let owner = window.windowController as? TerminalController {
            guard owner.sidebar.gitPreview == nil, !owner.sidebar.coversTerminal, !owner.sidebar.showsAgentOverview, owner.sidebar.overviewTarget == nil,
                  !owner.sidebar.isSessionSwitcherActive, !owner.workspaceFocus.openingReview,
                  owner.workspaceFocus.accepts(id) else { return false }
        }
        return scrollbar.total - scrollbar.offset == scrollbar.len
    }

    func markWorkspaceReplyReadIfVisible() {
        guard let workspaceAgent, workspaceAgent.status.unread, workspaceReplyVisible else { return }
        workspaceAgent.markRead()
    }
}

/// AppKit can report the previous split when the destination tab becomes key,
/// before SwiftUI has attached and focused the requested split.
@MainActor
final class WorkspaceFocus {
    enum Attempt { case waitingForView, finished }

    private var pending: (target: UUID, review: Bool, task: Task<Void, Never>)?

    var openingReview: Bool { isSelecting && pending?.review == true }

    var isSelecting: Bool { pending?.task.isCancelled == false }

    func accepts(_ id: UUID, firstResponder: UUID? = nil) -> Bool {
        if let firstResponder, firstResponder != id { return false }
        return !isSelecting || pending?.target == id
    }

    func cancelSelection() {
        pending?.task.cancel()
        pending = nil
    }

    // AppKit can start a newer selection inside makeFirstResponder, even for
    // the same split. Only retire the retry belonging to this activation.
    func finishImmediately(_ task: Task<Void, Never>) -> Bool {
        guard pending?.task == task, !task.isCancelled else { return false }
        pending = nil
        task.cancel()
        return true
    }

    @discardableResult
    func select(_ id: UUID, review: Bool = false, activate: () -> Void, focus: @escaping () -> Attempt) -> Task<Void, Never> {
        pending?.task.cancel()
        let task = Task { [weak self] in
            // Match Ghostty.moveFocus's bounded wait for attachment, but
            // stop if another click supersedes this selection.
            for delay in [0, 50, 100, 200, 400] {
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                if focus() == .finished { break }
            }
            if !Task.isCancelled { self?.pending = nil }
        }
        pending = (id, review, task)
        activate()
        return task
    }
}

struct WorkspaceLocation {
    let tab: Int
    let split: Int?

    func detail(directory: String?, project: String?, title: String) -> String {
        let position = if let split {
            localized("Tab \(tab) · Split \(split)")
        } else {
            localized("Tab \(tab)")
        }
        guard let directory, directory != title, directory != project else { return position }
        return "\(directory) · \(position)"
    }
}

/// A transient index into the visible tab group, never a second split tree.
struct WorkspaceSection: Identifiable {
    struct Entry: Identifiable {
        let surface: Ghostty.SurfaceView
        let location: WorkspaceLocation
        var id: UUID { surface.id }
    }

    let project: WorkspaceProject?
    let entries: [Entry]
    var sessions: [Ghostty.SurfaceView] { entries.map(\.surface) }
    var id: UUID? { project?.id }

    @MainActor
    var mostRecent: Ghostty.SurfaceView? {
        sessions.max {
            ($0.workspaceSession.lastFocused ?? .distantPast) < ($1.workspaceSession.lastFocused ?? .distantPast)
        }
    }
}

extension TerminalSidebarModel {
    var focusedSession: Ghostty.SurfaceView? {
        current.window?.terminalController?.focusedSurface
    }

    func workspaceSections(in catalog: WorkspaceCatalog, tabs: [TerminalSidebarTab]? = nil) -> [WorkspaceSection] {
        let projectIDs = Set(catalog.projects.map(\.id))
        var entries: [WorkspaceSection.Entry] = []
        for (tabIndex, tab) in (tabs ?? (canvas == nil ? self.tabs : windowTabs)).enumerated() {
            guard let tree = tab.window?.terminalController?.surfaceTree else { continue }
            for (index, surface) in tree.enumerated() {
                let location = WorkspaceLocation(tab: tabIndex + 1, split: tree.isSplit ? index + 1 : nil)
                entries.append(.init(surface: surface, location: location))
            }
        }
        // Unavailable catalog entries (including a removed project's undo
        // history) must never leave a running terminal unreachable.
        let groups = Dictionary(grouping: entries) { entry in
            entry.surface.workspaceSession.projectID.flatMap { projectIDs.contains($0) ? $0 : nil }
        }
        func section(_ project: WorkspaceProject?) -> WorkspaceSection {
            let sorted = (groups[project?.id] ?? []).sorted {
                ($0.surface.workspaceSession.order ?? .max) < ($1.surface.workspaceSession.order ?? .max)
            }
            return WorkspaceSection(project: project, entries: sorted)
        }
        var result = catalog.projects.map { section($0) }
        if groups[nil] != nil { result.append(section(nil)) }
        return result
    }

    func workspaceTreeDidChange() {
        if let canvasInput, let owner = current.window?.terminalController, !owner.surfaceTree.isEmpty,
           !owner.surfaceTree.contains(where: { $0.id == canvasInput }) {
            openCanvas()
        }
        if mode == .workspace { WorkspacePendingCenter.shared.scheduleRefresh() }
        guard let window = current.window else { return }
        if mode == .workspace { discardInactiveRows(in: window.tabGroup) }
        let selected = window.tabGroup?.selectedWindow as? TerminalWindow ?? window
        guard let sidebar = selected.terminalController?.sidebar,
              sidebar.isVisible || sidebar.showsAgentOverview || sidebar.canvas != nil else { return }
        sidebar.objectWillChange.send()
    }

    func recordWorkspaceFocus(_ surface: Ghostty.SurfaceView?, selectionChanged: Bool = false) {
        guard let surface, let window = current.window, let owner = window.terminalController,
              window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window else { return }
        let responder = window.firstResponder as? Ghostty.SurfaceView
        guard owner.workspaceFocus.accepts(surface.id, firstResponder: responder?.id) else { return }
        if canvasInput != nil, responder === surface, canvasInput != surface.id { canvasInput = surface.id }
        surface.markWorkspaceReplyReadIfVisible()
        if surface.workspaceSession.projectID != nil {
            surface.workspaceSession.lastFocused = Date()
        }
        // Becoming key and confirming the first responder can both acknowledge
        // the same selection. Only a changed row or return button needs a redraw.
        if isVisible && (mode == .workspace || previousSession != nil) && (selectionChanged || previousSession === surface) {
            if previousSession === surface { previousSession = nil }
            objectWillChange.send()
        }
    }

    func revealSession(_ session: WorkspaceSession, in catalog: WorkspaceCatalog) {
        guard isVisible, mode == .workspace,
              let project = catalog.projects.first(where: { $0.id == session.projectID }),
              project.group(session.groupID)?.id == session.groupID else { return }
        catalog.setCollapsed(false, for: project.id)
        if let groupID = session.groupID { catalog.setGroupCollapsed(false, in: project.id, groupID: groupID) }
    }

    func leaveCanvasForInput(_ surface: Ghostty.SurfaceView, in owner: TerminalController) {
        closeCanvas(restoreFocus: false)
        owner.sidebar.closeCanvas(restoreFocus: false)
        owner.sidebar.canvasInput = surface.id
        // A zoomed-away target may need a run-loop turn to attach. Never
        // leave the old pane accepting keys while the new one mounts.
        if let window = owner.window, window.firstResponder is Ghostty.SurfaceView, window.firstResponder !== surface {
            window.makeFirstResponder(nil)
        }
    }

    func selectSession(
        _ surface: Ghostty.SurfaceView, review: WorkspaceReviewRequest? = nil, enteringFromCanvas: Bool = false
    ) {
        guard let owner = TerminalController.controller(owning: surface) as? TerminalController,
              let window = owner.window,
              windowTabs.contains(where: { $0.window === window }) else { return }
        if enteringFromCanvas {
            guard canvas != nil, window.attachedSheet == nil else { return }
        } else if let canvas, review == nil {
            canvas.locate(surface)
            return
        }
        if review != nil { closeCanvas(restoreFocus: false) }
        // Flushing the disappearing canvas would redraw every visible preview
        // before the destination can accept its first key.
        if !enteringFromCanvas, review == nil, mode == .workspace, isPresented, isVisible,
           let outgoing = current.window, outgoing !== window, outgoing.isKeyWindow {
            // Finish a pending sidebar reveal before AppKit moves the tab strip.
            // Commit the incoming tab only if it survives this synchronous
            // batch of selections. Focus and input must still move immediately.
            if outgoing.contentView?.needsLayout == true { CATransaction.flush() }
            DispatchQueue.main.async { [weak window] in
                if window?.isKeyWindow == true { CATransaction.flush() }
            }
        }
        closeServices(restoreFocus: false)
        owner.sidebar.closeServices(restoreFocus: false)
        owner.sidebar.revealSession(surface.workspaceSession, in: .shared)
        let selection = owner.workspaceFocus.select(surface.id, review: review != nil) {
            // Explicit selection takes precedence over the covered split's old focus.
            owner.closeGitPreview(restoreFocus: false)
            if enteringFromCanvas { leaveCanvasForInput(surface, in: owner) }
            window.makeKeyAndOrderFront(nil)
            if owner.surfaceTree.isZoomed, owner.surfaceTree.zoomed != owner.surfaceTree.root?.node(view: surface) {
                owner.updateZoomForNavigation(to: surface)
            }
        } focus: { [weak owner, weak window, weak surface] in
            // The chosen tab can already have a first responder before it
            // becomes key. Don't re-activate it if the user switched away.
            guard let owner, let window, let surface, window.windowController === owner,
                  owner.surfaceTree.contains(surface),
                  window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window else {
                return .finished
            }
            guard surface.window === window else { return .waitingForView }
            if window.makeFirstResponder(surface), window.firstResponder === surface {
                // Selecting the existing first responder won't fire onChange.
                if let review {
                    guard window.isKeyWindow, window.attachedSheet == nil else { return .waitingForView }
                    owner.openAgentReview(review, source: surface)
                }
                owner.sidebar.recordWorkspaceFocus(surface)
            }
            return .finished
        }

        // A queued keystroke can reach either the responder or a menu action
        // before SwiftUI reports the new focused value to the controller.
        guard review == nil, !selection.isCancelled, window.windowController === owner,
              window.attachedSheet == nil, owner.surfaceTree.contains(surface),
              surface.window === window, !surface.isHiddenOrHasHiddenAncestor,
              window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window,
              window.firstResponder === surface || window.makeFirstResponder(surface),
              window.firstResponder === surface, owner.workspaceFocus.finishImmediately(selection) else { return }
        guard owner.focusedSurface !== surface else {
            owner.sidebar.recordWorkspaceFocus(surface)
            return
        }
        owner.focusedSurfaceDidChange(to: surface)
    }

    func assign(_ surface: Ghostty.SurfaceView, to projectID: UUID?) {
        guard surface.workspaceSession.projectID != projectID else { return }
        let project = WorkspaceCatalog.shared.projects.first { $0.id == projectID }
        let groupID = project.flatMap { surface.launchGroupID(in: $0) }
        surface.workspaceSession = WorkspaceSession(projectID: projectID, groupID: groupID)
        if let projectID {
            WorkspaceCatalog.shared.setCollapsed(false, for: projectID)
            if focusedSession === surface { recordWorkspaceFocus(surface) }
        }
        objectWillChange.send()
    }

    func moveSession(_ surface: Ghostty.SurfaceView, in section: WorkspaceSection, by offset: Int) {
        var sessions = section.sessions
        guard let index = sessions.firstIndex(of: surface), sessions.indices.contains(index + offset) else { return }
        // The user's workspace order must not rearrange native tabs or panes.
        sessions.swapAt(index, index + offset)
        for (order, session) in sessions.enumerated() {
            session.workspaceSession.order = order
        }
        objectWillChange.send()
    }
}
