import AppKit
import Combine
import CoreServices

/// A tab created by the queue can wait for Git before it has an agent.
/// Pin the first task, not a title, directory, tab index or later prompt.
@MainActor
final class WorkspaceConductorTask {
    typealias Result = WorkspaceConductorReport.Result

    let recipient: WorkspaceDispatch.Recipient
    weak var surface: Ghostty.SurfaceView?
    private let project: UUID
    private let assignment: WorkspaceAssignment?
    private let decisions: WorkspaceAcceptanceStore
    private weak var originalAgent: WorkspaceAgentSession?
    private var taskID: UUID?
    private var status: AnyCancellable?
    private var watch: WorkspaceGitPreviewWatch?
    private var reading: Task<Void, Never>?
    private var item: WorkspaceHandoff.Item?
    private let changed: @MainActor () -> Void

    init(
        _ task: WorkspaceDispatch.Recipient, project: UUID, surface: Ghostty.SurfaceView,
        decisions: WorkspaceAcceptanceStore? = nil, changed: @escaping @MainActor () -> Void
    ) {
        recipient = task
        self.surface = surface
        self.project = project
        self.changed = changed
        self.decisions = decisions ?? .shared
        assignment = surface.pendingWorkspaceLaunch?.workspaceAssignment
        if assignment != nil {
            status = surface.$isCheckingWorkspace.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.changed()
            }
        }
        attach()
    }

    deinit { reading?.cancel() }

    // No receipt means the tab already left synchronous launch or the
    // outcome is unknown. Neither case authorizes another dispatch.
    var undelivered: Bool { assignment?.delivered == false }

    var needsRetry: Bool {
        guard undelivered else { return false }
        guard let surface, surface.isCheckingWorkspace else { return true }
        return TerminalController.controller(owning: surface)?.window?.contentView == nil
    }

    func cancelBeforeLaunch() { assignment?.cancelBeforeLaunch() }

    func attach() {
        guard taskID == nil, !undelivered, let agent = surface?.workspaceAgent else { return }
        originalAgent = agent
        taskID = agent.taskID
        // A second prompt can replace taskID without changing the running badge.
        status = agent.$status.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }
        retryMissingEvidence()
    }

    private var owner: TerminalController? {
        guard let surface, surface.workspaceSession.projectID == project,
              let owner = TerminalController.controller(owning: surface) as? TerminalController,
              owner.sidebar.mode == .workspace, !owner.isReceivingLittleTerminal, owner.window?.contentView != nil,
              let agent = surface.workspaceAgent, agent === originalAgent,
              agent.tool == recipient.tool, agent.launchProjectID == project,
              agent.launchDirectory == recipient.root, agent.hasOriginalRoot, agent.status.isOriginalConversation
        else { return nil }
        return owner
    }

    var agent: WorkspaceAgentSession? {
        guard owner != nil, let originalAgent, originalAgent.taskID == taskID else { return nil }
        return originalAgent
    }

    var sessionID: UUID? { agent == nil ? nil : surface?.id }

    func navigationIssue(from model: TerminalSidebarModel) -> String? {
        guard let owner, originalAgent?.taskID == taskID, model.mode == .workspace else {
            return pendingNavigationText("This request is no longer available.")
        }
        // locate() ends inline input and dismisses the note editor. Neither
        // should happen as a side effect of visiting a task from another tab.
        // AppKit's selected tab can differ from the hidden destination.
        // Both boards can still own input until the next selection update.
        for case let canvas? in [owner.sidebar.canvas, owner.sidebar.activeCanvas] {
            if canvas.inline != nil || canvas.editing != nil {
                return pendingNavigationText("Another view needs attention in the target window.")
            }
        }
        // The local tab group still has our own review sheet attached.
        if model.windowTabs.contains(where: { $0.window === owner.window }) { return nil }
        if let issue = WorkspacePendingNavigation.obstruction(in: owner) { return issue }
        if let selected = owner.window?.tabGroup?.selectedWindow?.windowController as? TerminalController, selected !== owner {
            return WorkspacePendingNavigation.obstruction(in: selected)
        }
        return nil
    }

    func openSession(from model: TerminalSidebarModel) -> Bool {
        guard navigationIssue(from: model) == nil, let owner, let surface else { return false }
        if model.windowTabs.contains(where: { $0.window === owner.window }) {
            model.visitAgent(surface)
            return true
        }
        if owner.sidebar.activeCanvas == nil, owner.sidebar.canvas != nil {
            owner.window?.makeKeyAndOrderFront(nil)
            guard navigationIssue(from: model) == nil else { return false }
        }
        return model.switchAcrossWindows(.init(id: surface.id, scope: .all, query: "", project: nil))
    }

    func retryMissingEvidence() {
        guard reading == nil, let agent, agent.status.hasTaskResult, item?.revision != agent.reviewRevision else { return }
        readEvidence(for: agent)
    }

    private func refresh() {
        reading?.cancel()
        reading = nil
        // Keep the previous watch through the read. A second save can
        // invalidate the in-flight snapshot and must still cause a refresh.
        item = nil
        changed()
        guard let agent, agent.status.hasTaskResult else {
            watch = nil
            return
        }
        readEvidence(for: agent)
    }

    private func readEvidence(for agent: WorkspaceAgentSession) {
        reading = Task { [weak self, decisions, revision = agent.reviewRevision] in
            defer { if !Task.isCancelled { self?.reading = nil } }
            let since = FSEventsGetCurrentEventId()
            do {
                let item = try await decisions.read(for: agent, revision: revision)
                guard !Task.isCancelled, let self, self.agent === agent, revision == agent.reviewRevision else { return }
                if let base = item.review?.base {
                    watch = WorkspaceGitPreviewWatch(root: base.root, checkout: base.identity, since: since) { [weak self] in
                        self?.refresh()
                    }
                    guard watch != nil else { return }
                }
                self.item = item
                changed()
            } catch {
                if !Task.isCancelled { self?.changed() }
            }
        }
    }

    // FSEvents can lag a write. A reconnect should not report an approval
    // from an older checkout while its change notification is still pending.
    func verify(in catalog: WorkspaceCatalog) async {
        retryMissingEvidence()
        await reading?.value
        guard let item, let surface, let agent, item.revision == agent.reviewRevision else { return }
        do {
            try await item.validate(for: .init(surface: surface, number: 1), in: catalog)
        } catch {
            if self.item?.revision == item.revision { refresh() }
        }
    }

    func result() -> Result {
        var row = Result(id: recipient.id, state: .unknown)
        if undelivered {
            row.state = needsRetry ? .failed : .waiting
            return row
        }
        guard let agent else {
            if owner != nil, originalAgent?.taskID != taskID { row.state = .superseded }
            return row
        }
        let state = agent.status
        switch state.phase {
        case .approval: row.state = .approval
        case .reply: row.state = .reply
        case .running: row.state = .running
        case .failed, .turnFailed: row.state = .failed
        case .exited, .idle, .unknown:
            guard state.completedNormally else { return row }
            row.state = .review
        }
        if decisions.decision(for: agent) == .changesRequested { row.state = .rejected }
        guard let item, item.revision == agent.reviewRevision else {
            if row.state == .review { row.state = .unverified }
            return row
        }
        if row.state == .review && decisions.approved(item, for: agent) {
            row.state = item.review == nil ? .unverified : .accepted
        }
        row.head = item.review?.version.cleanHead
        row.evidence = agent.taskID
        if let test = item.test(for: agent, in: .shared), case .commit = test.scope {
            row.test = test.status
        }
        return row
    }
}
