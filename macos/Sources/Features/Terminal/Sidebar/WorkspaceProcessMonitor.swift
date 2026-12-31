import AppKit
import GhosttyKit

struct WorkspaceProcessOrigin: Equatable {
    enum Kind {
        case workspace, compact, little, managed, detached

        var title: String {
            switch self {
            case .workspace: return localized("Ungrouped")
            case .compact: return localized("Compact Mode")
            case .little: return "Little Terminal"
            case .managed: return localized("Project Commands")
            case .detached: return localized("Detached Processes")
            }
        }
    }

    let root: WorkspaceProcessIndex.Root
    let kind: Kind
    let title: String
    var projectID: UUID?

    var canVisit: Bool { kind != .detached && kind != .managed }
}

/// The weak ownership table also covers hidden Little Terminals and compact
/// windows. No workspace catalog or Agent hooks are initialized by this loop.
@MainActor
enum WorkspaceProcessMonitor {
    typealias Root = WorkspaceProcessIndex.Root
    private static let runs = NSHashTable<WorkspaceCommandRun>.weakObjects()
    private static var polling: Task<Void, Never>?

    static func start(run: WorkspaceCommandRun? = nil) {
        if let run { runs.add(run) }
        guard polling == nil else { return }
        polling = Task {
            defer { polling = nil }
            while !Task.isCancelled {
                let roots = currentRoots()
                do {
                    let tracked = try await WorkspaceProcessIndex.shared.sample(roots)
                    if tracked.isEmpty && BaseTerminalController.processSurfaces.isEmpty &&
                        !runs.allObjects.contains(where: { $0.state.active }) { return }
                    try await Task.sleep(for: .seconds(2))
                } catch { return } // Only task cancellation can interrupt a sample.
            }
        }
    }

    private static func shell(_ surface: Ghostty.SurfaceView) -> Root? {
        guard let handle = surface.surface, let group = surface.surfaceModel?.foregroundPID.flatMap({ pid_t(exactly: $0) }),
              let leader = TerminalShell.trackingLeader(group: group) else { return nil }
        return Root(id: leader, instance: surface.id, surfaceID: ghostty_surface_id(handle))
    }

    private static var removals = [UInt64: WorkspaceProcessIndex.Removal]()

    static func removing(_ surface: Ghostty.SurfaceView) {
        guard let handle = surface.surface else { return }
        let token = ghostty_surface_id(handle)
        let schedule = removals.isEmpty
        removals[token] = .init(instance: surface.id, surfaceID: token, root: shell(surface))
        guard schedule else { return }
        Task {
            // Coalesce every split removed in this turn. Keep only value
            // identities, so this task cannot prolong a PTY retained for Undo.
            var batch = removals
            removals.removeAll()
            do {
                var first = true
                while !batch.isEmpty {
                    let active = tokens(BaseTerminalController.processSurfaces)
                    let retained = tokens(BaseTerminalController.processPrivacySurfaces)
                    batch = batch.filter { !active.contains($0.key) }
                    let due = batch.values.filter { first || !retained.contains($0.surfaceID) }
                    if !due.isEmpty { try await WorkspaceProcessIndex.shared.recoverAfterRemoval(due) }
                    batch = batch.filter { retained.contains($0.key) }
                    first = false
                    if !batch.isEmpty { try await Task.sleep(for: .seconds(2)) }
                }
            } catch is CancellationError {
                return
            } catch {
                Ghostty.logger.error("Could not recover detached processes: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private static func tokens(_ views: [Ghostty.SurfaceView]) -> Set<UInt64> {
        Set(views.compactMap { $0.surface.map { ghostty_surface_id($0) } })
    }

    static func currentRoots() -> [Root] {
        BaseTerminalController.processSurfaces.compactMap(shell) + runs.allObjects.compactMap { run in
            guard run.state.active, let id = run.trackingIdentity else { return nil }
            return Root(id: id, instance: run.instanceID)
        }
    }

    static func origins() -> [Root: WorkspaceProcessOrigin] {
        var result = [Root: WorkspaceProcessOrigin]()
        for surface in BaseTerminalController.processSurfaces {
            guard let root = shell(surface), let owner = BaseTerminalController.controller(owning: surface) else { continue }
            let kind: WorkspaceProcessOrigin.Kind
            if owner is LittleTerminalController {
                kind = .little
            } else {
                kind = (owner as? TerminalController)?.sidebar.mode == .workspace ? .workspace : .compact
            }
            let tty = surface.surfaceModel?.ttyName.map { ($0 as NSString).lastPathComponent }
            let label = kind == .workspace ? (surface.workspaceAgent?.tool.rawValue ?? "Shell") : kind.title
            let project = kind == .workspace ? (surface.workspaceAgent?.launchProjectID ??
                surface.workspaceCheckout?.projectID ?? surface.workspaceSession.projectID) : nil
            result[root] = .init(root: root, kind: kind, title: [label, tty].compactMap { $0 }.joined(separator: " · "),
                                 projectID: project)
        }
        for run in runs.allObjects where run.state.active {
            guard let id = run.trackingIdentity else { continue }
            let root = Root(id: id, instance: run.instanceID)
            result[root] = .init(root: root, kind: .managed, title: run.command.name, projectID: run.projectID)
        }
        return result
    }

    static func visit(_ origin: WorkspaceProcessOrigin, from model: TerminalSidebarModel) throws {
        guard origin.canVisit, let surface = BaseTerminalController.processSurfaces.first(where: {
            $0.id == origin.root.instance && shell($0) == origin.root
        }), !WorkspacePendingCenter.protectsOutput(surface),
        let owner = BaseTerminalController.controller(owning: surface), let window = owner.window,
        window.attachedSheet == nil, NSApp.modalWindow == nil else { throw WorkspaceServiceError.identity }
        if let little = owner as? LittleTerminalController {
            guard !little.transferring else { throw WorkspaceServiceError.identity }
            little.animateIn()
        } else if let controller = owner as? TerminalController, controller.sidebar.mode == .workspace {
            model.visitServiceTerminal(surface, in: controller)
        } else {
            if owner.surfaceTree.isZoomed, owner.surfaceTree.zoomed != owner.surfaceTree.root?.node(view: surface) {
                owner.updateZoomForNavigation(to: surface)
            }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.tabGroup?.selectedWindow = window
            owner.focusSurface(surface)
        }
    }
}
