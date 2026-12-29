import AppKit
import GhosttyKit

extension WorkspacePendingCenter {
    func showPanel() {
        refresh()
        guard !workspaces.isEmpty else { return }
        WorkspacePendingPanel.shared.show()
    }

    func togglePanel() {
        if WorkspacePendingPanel.shared.isVisible {
            WorkspacePendingPanel.shared.close()
        } else {
            showPanel()
        }
    }

    func showSettings() {
        WorkspacePendingNavigation.shared.showSettings()
    }

    func visit(_ row: WorkspacePendingRow) {
        if let message = WorkspacePendingNavigation.shared.visit(row) {
            if !WorkspacePendingPanel.shared.isVisible { showPanel() }
            WorkspacePendingPanel.shared.showMessage(message)
        }
    }

    /// Resolve again after window activation and before assigning first
    /// responder. A reused surface ID, title or history ID is insufficient.
    func resolve(_ row: WorkspacePendingRow) -> (controller: TerminalController, surface: Ghostty.SurfaceView)? {
        for owner in workspaces {
            guard let surface = owner.surfaceTree.first(where: { $0.workspaceAgent?.instanceID == row.id }),
                  let agent = surface.workspaceAgent, !currentRequests(row, in: agent).isEmpty else { continue }
            return (owner, surface)
        }
        return nil
    }

    private func currentRequests(_ row: WorkspacePendingRow, in agent: WorkspaceAgentSession) -> Set<UUID> {
        let now = Date()
        return Set(agent.status.pendingRequests.compactMap { request in
            guard row.requestIDs.contains(request.id),
                  agent.pendingPresentation.contains(request.id, snoozed: row.isSnoozed, now: now) else { return nil }
            return request.id
        })
    }

    func snooze(_ row: WorkspacePendingRow, for duration: WorkspacePendingSnooze) {
        guard let agent = resolve(row)?.surface.workspaceAgent else { return }
        let ids = currentRequests(row, in: agent)
        agent.pendingPresentation.snooze(ids, until: duration.deadline(from: Date()))
        refresh()
    }

    func resume(_ row: WorkspacePendingRow) {
        guard row.isSnoozed, let agent = resolve(row)?.surface.workspaceAgent else { return }
        agent.pendingPresentation.resume(currentRequests(row, in: agent))
        refresh()
    }

    func ignoreFailure(_ row: WorkspacePendingRow) {
        guard row.kind == .failure, let agent = resolve(row)?.surface.workspaceAgent else { return }
        let ids = currentRequests(row, in: agent)
        for failure in agent.status.pendingRequests where failure.kind == .failure && ids.contains(failure.id) {
            agent.ignoreFailure(failure.id)
        }
        refresh()
    }

    /// Read physical rows of the viewport, which may be in scrollback.
    /// Never touch the surface's accessibility cache or a full-screen dump.
    func preview(_ row: WorkspacePendingRow) -> String? {
        guard !row.isPrivate, !outputHidden, let view = resolve(row)?.surface,
              !Self.protectsOutput(view), let handle = view.surface else { return nil }
        let rows = UInt32(ghostty_surface_size(handle).rows)
        guard rows > 0 else { return nil }
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: rows > 8 ? rows - 8 : 0
            ),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0
            ),
            rectangle: false
        )
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(handle, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(handle, &text) }
        guard !Self.protectsOutput(view), let bytes = text.text else { return nil }
        return String(cString: bytes)
    }
}
