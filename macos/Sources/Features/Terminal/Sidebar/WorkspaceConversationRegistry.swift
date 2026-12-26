import AppKit
import Combine

/// Undo retains detached PTYs. Keep the same lifetime as the native surface,
/// including an unstarted resume waiting for the user to fix its directory.
@MainActor
final class WorkspaceConversationRegistry: ObservableObject {
    static let shared = WorkspaceConversationRegistry()
    private let surfaces = NSHashTable<Ghostty.SurfaceView>.weakObjects()

    func register(_ surface: Ghostty.SurfaceView) {
        surfaces.add(surface)
        changed()
    }

    func changed() {
        objectWillChange.send()
    }

    func requireAvailable(_ tool: WorkspaceAgent, sessionID: UUID, excluding owner: Ghostty.SurfaceView? = nil) throws {
        guard surface(for: tool, sessionID: sessionID, excluding: owner) == nil else {
            throw WorkspaceLaunchError.conversationInUse
        }
    }

    func surface(
        for tool: WorkspaceAgent, sessionID: UUID, excluding owner: Ghostty.SurfaceView? = nil
    ) -> Ghostty.SurfaceView? {
        surfaces.allObjects.first { surface in
            guard surface !== owner else { return false }
            if let pending = surface.pendingWorkspaceLaunch {
                return pending.workspaceAgent == tool && pending.workspaceResumeID == sessionID
            }
            guard let agent = surface.workspaceAgent, agent.tool == tool, agent.sessionID == sessionID,
                  !agent.status.phase.finished else { return false }
            // processExited also returns true before ghostty_surface_new finishes.
            return surface.surface == nil || !surface.processExited
        }
    }
}
