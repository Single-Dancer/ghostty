import AppKit
import CoreServices

/// Retain only unsent assignments. The tabs themselves can be closed, moved
/// or undone by AppKit; a different terminal must never replace them by name.
@MainActor
final class WorkspaceDependencyBatch: Identifiable {
    struct Task: Identifiable {
        let id: UUID
        let name: String
        let directory: WorkspaceFilesRoot
        weak var surface: Ghostty.SurfaceView?
    }

    @MainActor
    final class Approval {
        let agent: WorkspaceAgentSession
        let session: WorkspaceOverview.Session
        let item: WorkspaceHandoff.Item
        private var watch: WorkspaceGitPreviewWatch?
        private(set) var changed = false

        init(
            agent: WorkspaceAgentSession, session: WorkspaceOverview.Session,
            item: WorkspaceHandoff.Item, since: FSEventStreamEventId
        ) throws {
            self.agent = agent
            self.session = session
            self.item = item
            guard let base = item.review?.base else { return }
            watch = WorkspaceGitPreviewWatch(root: base.root, checkout: base.identity, since: since) { [weak self] in
                self?.changed = true
            }
            guard watch != nil else { throw GitChangeReadError.indexChanged }
        }

        func validate(in catalog: WorkspaceCatalog, decisions: WorkspaceAcceptanceStore) async throws {
            do {
                try await item.validate(for: session, in: catalog)
            } catch {
                if !(error is CancellationError) { decisions.suspendApproval(for: agent, revision: item.revision) }
                throw error
            }
        }
    }

    struct Release {
        let dispatch: WorkspaceDispatch
        let approvals: [UUID: Approval]
    }

    let id = UUID()
    private(set) var tasks: [Task]
    private(set) var pending: WorkspaceDispatch
    var processing = false
    var failure: String?

    init(dispatch: WorkspaceDispatch, opened: [UUID: Ghostty.SurfaceView], unsent: Set<UUID>? = nil) {
        tasks = dispatch.recipients.map {
            Task(id: $0.id, name: $0.name, directory: $0.root, surface: opened[$0.id])
        }
        pending = dispatch.selecting { unsent?.contains($0.id) ?? !$0.prerequisites.isEmpty }
    }

    /// Unrelated agents in the same batch must not keep orphaned prompts alive.
    var prerequisites: [Ghostty.SurfaceView] {
        let required = Set(pending.recipients.flatMap(\.prerequisites))
        return tasks.compactMap { required.contains($0.id) ? $0.surface : nil }
    }

    func belongs(to visible: Set<UUID>) -> Bool {
        prerequisites.contains { visible.contains($0.id) }
    }

    func didLaunch(_ task: WorkspaceDispatch.Recipient, on surface: Ghostty.SurfaceView) {
        guard let index = tasks.firstIndex(where: { $0.id == task.id }) else { return }
        tasks[index].surface = surface
        pending = pending.selecting { $0.id != task.id }
    }

    func replace(_ sessionID: UUID, with surface: Ghostty.SurfaceView, in directory: WorkspaceFilesRoot) {
        guard let index = tasks.firstIndex(where: { $0.surface?.id == sessionID }),
              tasks[index].directory == directory,
              tasks[index].surface?.workspaceAgent?.status.phase.finished == true else { return }
        tasks[index].surface = surface
        failure = nil
    }

    func states(
        in visible: Set<UUID>, decisions: WorkspaceAcceptanceStore
    ) -> [UUID: WorkspaceDependencyState] {
        let queued = Set(pending.recipients.map(\.id))
        var result = [UUID: WorkspaceDependencyState]()
        for task in tasks {
            if queued.contains(task.id) {
                result[task.id] = .waiting
            } else if let surface = task.surface, visible.contains(surface.id),
                      let agent = surface.workspaceAgent, agent.launchProjectID == pending.project.id,
                      agent.launchDirectory == task.directory, agent.hasOriginalRoot {
                result[task.id] = .init(status: agent.status, decision: decisions.decision(for: agent))
            } else {
                result[task.id] = .blocked
            }
        }
        return result
    }

    func ready(_ states: [UUID: WorkspaceDependencyState]) -> WorkspaceDispatch {
        pending.selecting { task in task.prerequisites.allSatisfy { states[$0] == .accepted } }
    }

    /// Start every watch at the same point, including changes while a previous
    /// prerequisite was being read or a checkout was being discovered.
    func prepare(
        in visible: Set<UUID>, catalog: WorkspaceCatalog, decisions: WorkspaceAcceptanceStore
    ) async throws -> Release? {
        var launch = ready(states(in: visible, decisions: decisions))
        guard !launch.recipients.isEmpty else { return nil }
        let since = FSEventsGetCurrentEventId()
        try launch.check(in: catalog)
        try await launch.refreshBases()
        try await launch.validateLaunch(in: catalog)
        let required = Set(launch.recipients.flatMap(\.prerequisites))
        var approvals = [UUID: Approval]()
        for (offset, task) in tasks.enumerated() where required.contains(task.id) {
            guard let surface = task.surface, let agent = surface.workspaceAgent else {
                throw WorkspaceLaunchError.directoryChanged
            }
            let item = try await decisions.read(for: agent, revision: agent.reviewRevision)
            let session = WorkspaceOverview.Session(surface: surface, number: offset + 1)
            guard decisions.approved(item, for: agent) else { throw GitChangeReadError.indexChanged }
            approvals[task.id] = try Approval(agent: agent, session: session, item: item, since: since)
        }
        try launch.check(in: catalog)
        return Release(dispatch: launch, approvals: approvals)
    }

    /// FSEvents can lag behind a write. Check all versions again together after
    /// the last report, before any sibling can start writing to the same root.
    func assignments(
        _ release: Release, in catalog: WorkspaceCatalog, decisions: WorkspaceAcceptanceStore
    ) async throws -> [(task: WorkspaceDispatch.Recipient, prompt: String)] {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for approval in release.approvals.values {
                group.addTask { try await approval.validate(in: catalog, decisions: decisions) }
            }
            try await group.waitForAll()
        }
        try release.dispatch.check(in: catalog)
        let visible = Set(release.approvals.values.map(\.session.id))
        let states = states(in: visible, decisions: decisions)
        return try release.dispatch.recipients.map { recipient in
            let prompt = try prompt(for: recipient, release: release, states: states, decisions: decisions)
            return (recipient, prompt)
        }
    }

    private func prompt(
        for recipient: WorkspaceDispatch.Recipient, release: Release, states: [UUID: WorkspaceDependencyState],
        decisions: WorkspaceAcceptanceStore
    ) throws -> String {
        var results = [WorkspaceDependencyResult]()
        for task in tasks where recipient.prerequisites.contains(task.id) {
            guard states[task.id] == .accepted, let approval = release.approvals[task.id], !approval.changed,
                  approval.agent === task.surface?.workspaceAgent,
                  decisions.approved(approval.item, for: approval.agent) else {
                throw GitChangeReadError.indexChanged
            }
            results.append(.init(task: task.name, review: approval.item.review))
        }
        guard results.count == recipient.prerequisites.count,
              pending.recipients.contains(where: { $0.id == recipient.id }) else {
            throw WorkspaceDispatchError.invalidDependencies
        }
        return try WorkspaceDependencyResult.prompt(recipient.prompt, results: results)
    }
}
