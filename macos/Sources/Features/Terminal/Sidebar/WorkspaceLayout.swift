import AppKit
import GhosttyKit

/// The target is the pane that was focused when the picker or menu opened.
/// Keep identifiers only. AppKit can change tab membership while a menu is open.
struct WorkspaceLayout: Identifiable {
    enum Position { case right, below }

    enum Action {
        case move(UUID, Position)
        case newShell(Position)
        case detach(UUID)
    }

    let id: UUID

    @MainActor
    func apply(_ action: Action, in model: TerminalSidebarModel) {
        guard !perform(action, in: model), let window = model.current.window else { return }
        LocalizedAlert(
            message: localized("Cannot change the split layout"),
            detail: localized("Check that the session is still in this window and that the window supports tabs.")
        ).beginSheetModal(for: window)
    }

    @MainActor
    func perform(_ action: Action, in model: TerminalSidebarModel) -> Bool {
        guard let window = model.current.window, let owner = window.terminalController,
              window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window,
              let target = owner.focusedSurface, target.id == id, owner.surfaceTree.contains(target) else {
            return false
        }

        switch action {
        case .newShell(let position):
            guard let handle = target.surface else { return false }
            owner.ghostty.split(
                surface: handle,
                direction: position == .right ? GHOSTTY_SPLIT_DIRECTION_RIGHT : GHOSTTY_SPLIT_DIRECTION_DOWN
            )
            return true
        case .move(let sourceID, let position):
            guard sourceID != id, let (_, source) = find(sourceID, in: window) else { return false }
            owner.performSplitAction(.drop(.init(
                payload: source, destination: target, zone: position == .right ? .right : .bottom
            )))
            return owner.surfaceTree.contains(source)
        case .detach(let sourceID):
            guard let (controller, source) = find(sourceID, in: window) else { return false }
            return WorkspaceLayoutTransfer.perform(
                moving: source, from: controller, to: nil, result: .init(view: source), foreground: target
            )
        }
    }

    @MainActor
    private func find(_ id: UUID, in window: NSWindow) -> (TerminalController, Ghostty.SurfaceView)? {
        for member in window.tabGroup?.windows ?? [window] {
            guard let owner = member.windowController as? TerminalController,
                  let source = owner.surfaceTree.first(where: { $0.id == id }) else { continue }
            return (owner, source)
        }
        return nil
    }
}
