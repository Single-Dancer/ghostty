import AppKit
import Combine

/// The helper runs before AppKit initialization. It cannot approve a request
/// or write to the terminal, even when the observation channel is unavailable.
enum WorkspaceAgentHook {
    static let route = "GHOSTTY_WORKSPACE_EVENT_ID"

    static func handle(_ arguments: [String]) -> Bool {
        guard arguments.count > 1 else { return false }
        let message: WorkspaceAgentChannel.Message
        switch arguments[1] {
        case "+workspace-check-isolation" where arguments.count == 2:
            WorkspaceIsolationCheck.verifyBeforeLaunch()
        case "+workspace-exit" where arguments.count == 3:
            guard let code = UInt8(arguments[2]) else { return true }
            message = .exit(code)
        case "+workspace-event" where arguments.count == 2:
            guard ProcessInfo.processInfo.environment[route] != nil, let data = readPayload(),
                  let event = WorkspaceAgentEvent.parse(data) else { return true }
            message = .event(event)
        case "+workspace-usage" where arguments.count == 3:
            guard ProcessInfo.processInfo.environment[route] != nil,
                  let tool = WorkspaceAgent(rawValue: arguments[2]), let data = readPayload(),
                  let sample = WorkspaceUsageSample.parse(data, tool: tool) else { return true }
            if tool == .claude { print(sample.statusLine) }
            message = .usage(sample)
        default:
            return false
        }
        guard let token = ProcessInfo.processInfo.environment[route].flatMap(UUID.init(uuidString:)) else {
            return true
        }
        if !WorkspaceAgentChannel.deliver(message, to: token) {
            Ghostty.logger.warning("Could not deliver a workspace agent event")
        }
        return true
    }

    private static func readPayload() -> Data? {
        // Drain large tool results without retaining unbounded terminal data.
        var payload = Data()
        let limit = 1_048_576
        let input = FileHandle.standardInput
        do {
            while let chunk = try input.read(upToCount: 16_384), !chunk.isEmpty {
                if payload.count <= limit { payload.append(chunk) }
            }
        } catch {
            Ghostty.logger.warning("Could not read a workspace agent event")
            return nil
        }
        guard payload.count <= limit else {
            Ghostty.logger.warning("Workspace agent event exceeded the input limit")
            return nil
        }
        return payload
    }
}

/// Lives with the actual PTY, including while it is held by the undo stack.
@MainActor
final class WorkspaceAgentSession: ObservableObject {
    let instanceID = UUID()
    let pendingPresentation = WorkspacePendingPresentation()
    let tool: WorkspaceAgent
    let launchProjectID: UUID?
    fileprivate(set) var launchGroupID: UUID?
    let projectDirectory: URL?
    let worktree: WorkspaceWorktree?
    let directory: URL
    let launchDirectory: WorkspaceFilesRoot
    let launchRoot: WorkspaceFilesRoot
    private let linkedProjectRoot: WorkspaceFilesRoot?
    var hasOriginalRoot: Bool {
        launchRoot.isCurrent && (launchDirectory == launchRoot || launchDirectory.isCurrent) &&
            (linkedProjectRoot?.isCurrent ?? true)
    }
    let reviewBase: Task<WorkspaceReviewBase, Error>
    private(set) var reviewRevision = 0
    private var taskIdentity = WorkspaceTaskIdentity()
    var taskID: UUID { taskIdentity.id }
    var taskTitle: String { surface?.titleOverride ?? tool.rawValue }
    private var historyReview: Task<Void, Never>?
    private var recoveredBase: WorkspaceReviewBase?
    private weak var surface: Ghostty.SurfaceView?
    @Published private(set) var status: WorkspaceAgentStatus
    @Published private(set) var usage = WorkspaceAgentUsage()
    private(set) var activity = WorkspaceAgentActivity()
    private var history: WorkspaceAgentHistory
    var sessionID: UUID? { history.sessionID }
    var resumableID: UUID? { history.resumableID }
    private var channel: WorkspaceAgentChannel?
    var conductorRoute: UUID? { channel?.token }
    @Published var conductor: WorkspaceConductor?
    private var lastGroup: pid_t?
    private(set) var serviceProcess: WorkspaceProcessID?
    private var wrapperFailure: Bool?

    func confirmsServiceGroup(_ group: pid_t) -> Bool {
        lastGroup == group && wrapperFailure == nil && !status.phase.finished && hasOriginalRoot
    }

    // An idle badge alone may outlive the CLI or a foreground process change.
    var canReceiveReviewDraft: Bool {
        guard let surface, let lastGroup, wrapperFailure == nil,
              !surface.processExited, !surface.readonly, !surface.passwordInput,
              status.phase == .idle, status.receivedStop else { return false }
        return surface.surfaceModel?.foregroundPID == Int(lastGroup)
    }

    init(_ tool: WorkspaceAgent, surface: Ghostty.SurfaceView, config: inout Ghostty.SurfaceConfiguration) throws {
        self.tool = tool
        self.surface = surface
        history = WorkspaceAgentHistory(resuming: config.workspaceResumeID)
        status = WorkspaceAgentStatus(resuming: config.workspaceResumeID)
        launchProjectID = config.workspaceSession.projectID
        launchGroupID = surface.workspaceSession.projectID == launchProjectID
            ? surface.workspaceSession.groupID : config.workspaceSession.groupID
        projectDirectory = config.workspaceProjectDirectory
        worktree = config.workspaceWorktree
        guard let path = config.workingDirectory, let physical = realpath(path, nil) else {
            throw WorkspaceCatalog.DirectoryError.unavailable
        }
        defer { free(physical) }
        let resolved = String(cString: physical)
        directory = URL(fileURLWithPath: path)
        guard directory.resolvingSymlinksInPath().path == path else {
            throw WorkspaceCatalog.DirectoryError.unavailable
        }
        // A linked checkout can survive replacement of the main project that
        // receives handoffs. Pin both directories before starting the CLI.
        launchRoot = try WorkspaceFilesRoot(worktree?.directory ?? projectDirectory ?? directory)
        launchDirectory = try WorkspaceFilesRoot(directory)
        linkedProjectRoot = worktree == nil ? nil : try projectDirectory.map(WorkspaceFilesRoot.init)
        if let assignment = config.workspaceAssignment, launchDirectory != assignment.root {
            throw WorkspaceLaunchError.directoryChanged
        }
        let recorded = config.workspaceAssignment?.base
        reviewBase = Task { [directory] in
            if let recorded { return try recorded.get() }
            return try await WorkspaceReviewBase.capture(in: directory)
        }
        let listener = try WorkspaceAgentChannel { [weak self] message, groups in
            self?.receive(message, groups: groups) ?? false
        }
        if let assignment = config.workspaceAssignment {
            guard let executable = Bundle.main.executablePath else { throw WorkspaceLaunchError.missingExecutable }
            let isolation = assignment.isolation
            if assignment.canStart != nil, surface.workspaceSession.projectID != launchProjectID {
                _ = assignment.take()
                throw WorkspaceLaunchError.directoryChanged
            }
            let prompt = try assignment.takeForLaunch()
            config.command = try tool.command(
                executable: executable, resumeID: sessionID, assigned: prompt != nil, expectedRoot: assignment.root,
                isolated: isolation != nil
            )
            config.environmentVariables[WorkspaceIsolationCheck.key] = try isolation?.encoded()
            config.environmentVariables["GHOSTTY_WORKSPACE_TASK"] = prompt
        }
        channel = listener
        config.environmentVariables[WorkspaceAgentHook.route] = listener.token.uuidString
        config.environmentVariables["GHOSTTY_WORKSPACE_CLI"] = Bundle.main.executablePath
        config.environmentVariables["GHOSTTY_WORKSPACE_DIRECTORY"] = resolved
        // The controller attaches the new surface after this initializer returns.
        Task { @MainActor [weak self] in self?.saveTask() }
    }

    deinit {
        reviewBase.cancel()
        historyReview?.cancel()
    }

    /// Only a directory consistently outside Git can be reviewed without a
    /// revision. A broken or missing checkout must never bypass validation.
    func reviewIfRepository() async throws -> WorkspaceAgentReview? {
        func outsideGit(_ error: Error) -> Bool {
            guard case WorkspaceGitError.git(let message) = error else { return false }
            return message.hasPrefix("fatal: not a git repository (or any ")
        }
        do {
            return try await readReview()
        } catch {
            guard outsideGit(error), case .failure(let original) = await reviewBase.result,
                  outsideGit(original), worktree == nil, recoveredBase == nil,
                  !WorkspaceGitWatch(directory: directory).hasRegistration else { throw error }
            return nil
        }
    }

    /// Only completed turns have a stable result to persist. A submit or
    /// conversation switch during a Git read invalidates the entire observation.
    func result(for revision: Int) async throws -> WorkspaceHandoff.Item {
        guard revision == reviewRevision else { throw CancellationError() }
        let review = try await reviewIfRepository()
        if status.hasTaskResult { try await review?.validate() }
        try Task.checkCancellation()
        guard revision == reviewRevision else { throw CancellationError() }
        return .init(review: review, revision: revision)
    }

    func readReview() async throws -> WorkspaceAgentReview {
        guard hasOriginalRoot else { throw WorkspaceLaunchError.directoryChanged }
        let base: WorkspaceReviewBase
        switch await reviewBase.result {
        case .success(let original):
            base = original
        case .failure:
            // The CLI may have initialized Git since launch. Pin the first
            // verified checkout, but never claim its history as agent work.
            if let recoveredBase {
                base = recoveredBase
            } else {
                try Task.checkCancellation()
                base = try await WorkspaceReviewBase.capture(in: directory, atLaunch: false)
                try Task.checkCancellation()
                recoveredBase = base
            }
        }
        try Task.checkCancellation()
        let report = try await WorkspaceAgentReview.read(from: base)
        guard hasOriginalRoot else { throw WorkspaceLaunchError.directoryChanged }
        return report
    }

    private func receive(_ message: WorkspaceAgentChannel.Message, groups: Set<pid_t>) -> Bool {
        guard let surface else { return false }
        let foreground = surface.surfaceModel?.foregroundPID.flatMap { pid_t(exactly: $0) }
        let finished = surface.processExited || status.phase.finished
        guard let group = foreground ?? (finished ? lastGroup : nil), groups.contains(group) else { return false }
        if lastGroup != group || serviceProcess == nil {
            // login(1) can own the foreground group without exposing its
            // birth time. Pin its sole verified child in that same group.
            let leader = getsid(group) == group ? TerminalShell.leader(group: group) : WorkspaceProcessID.read(group)
            serviceProcess = leader.flatMap { getpgid($0.pid) == group ? $0 : nil }
        }
        if lastGroup != group { conductor?.revoke() }
        lastGroup = group

        switch message {
        case .usage(let sample):
            guard !finished, sample.matches(tool: tool, sessionID: sessionID, turnID: status.turnID) else { return false }
            usage.record(sample)
        case .exit(let code):
            // An exit report is advisory until the underlying PTY actually exits.
            wrapperFailure = code != 0
            if finished { exit(failed: code != 0) }
        case .event(let event):
            guard accepts(event, finished: finished) else { return false }
            track(event)
            if event.kind == .ended || conductor?.conversation != sessionID { conductor?.revoke() }
            if !finished || status.acceptsLateFailure(event) {
                let now = Date()
                update(event) { status in
                    status.apply(event, focused: surface.workspaceReplyVisible, date: now) { id in
                        pendingPresentation.contains(id, snoozed: true, now: now)
                    }
                }
            }
        }
        return true
    }

    private func accepts(_ event: WorkspaceAgentEvent, finished: Bool) -> Bool {
        if finished {
            if status.acceptsLateFailure(event) { return true }
            // Only persist a delayed final record from the known turn. An
            // already terminated session must never be marked active again.
            guard history.hasTurn, event.hasHistory, event.sessionID == sessionID,
                  status.turnID == nil || event.turnID == status.turnID,
                  [.stopped, .ended, .interrupted, .turnFailed].contains(event.kind) else { return false }
        } else if event.kind == .started && event.source != .compact {
            return true
        }
        if let id = event.sessionID, let sessionID, id != sessionID { return false }
        return status.acceptsTurn(event)
    }

    private func track(_ event: WorkspaceAgentEvent) {
        let previous = sessionID
        let saved = history.observe(event, receivedStop: status.receivedStop)
        if previous != sessionID {
            usage = WorkspaceAgentUsage()
            WorkspaceConversationRegistry.shared.changed()
        }
        guard let id = saved, let surface, let launchProjectID else { return }
        guard WorkspaceConversationRegistry.shared.surface(for: tool, sessionID: id, excluding: surface) == nil else {
            return
        }
        WorkspaceCatalog.shared.recordConversation(
            id, tool: tool, title: surface.titleOverride, projectID: launchProjectID,
            directory: directory, projectDirectory: projectDirectory,
            groupID: launchGroupID, worktree: worktree
        )
        history.recorded(event)
    }

    func markRead() {
        guard status.unread else { return }
        update { $0.markRead() }
    }

    func ignoreFailure(_ id: UUID) {
        update { $0.ignoreFailure(id) }
    }

    func markNotificationsRead(_ id: UUID? = nil) {
        guard activity.recent.contains(where: { $0.unread && (id == nil || $0.id == id) }) else { return }
        objectWillChange.send()
        activity.markRead(id)
        if status.unread, activity.recent.first?.unread == false {
            markRead()
        } else {
            notifySidebar()
        }
    }

    func exit(failed: Bool) {
        update { $0.exit(failed: wrapperFailure ?? failed, authoritative: wrapperFailure != nil) }
    }

    private func update(_ event: WorkspaceAgentEvent? = nil, _ body: (inout WorkspaceAgentStatus) -> Void) {
        var next = status
        body(&next)
        let changedTask = taskIdentity.observe(event, from: status, to: next)
        guard status != next || changedTask else { return }
        let changedLiveness = status.phase.finished != next.phase.finished
        let changedTurn = changedTask || status.phase != next.phase ||
            status.turnID != next.turnID || status.receivedStop != next.receivedStop
        let changedBadge = changedTurn || status.unread != next.unread
        let changedRequests = changedTurn || status.pendingRequests != next.pendingRequests
        if changedTurn { reviewRevision += 1 }
        activity.update(from: status, to: next)
        status = next
        if changedRequests {
            NotificationCenter.default.post(name: .workspacePendingSignalsDidChange, object: self)
        }
        if changedLiveness {
            conductor?.revoke()
            WorkspaceConversationRegistry.shared.changed()
        }
        if changedBadge { notifySidebar() }
        if changedTurn { saveTask() }
    }

    private var isWorkspaceTask: Bool {
        guard let surface, launchProjectID != nil,
              let owner = TerminalController.controller(owning: surface) as? TerminalController else { return false }
        return owner.sidebar.mode == .workspace
    }

    private func saveTask() {
        historyReview?.cancel()
        guard isWorkspaceTask else { return }
        let phase = status.phase
        // Permission and tool events can arrive in bursts. Persist task boundaries only.
        guard !phase.needsResponse else { return }
        let history = WorkspaceTaskHistory.shared
        history.record(self)
        guard status.hasTaskResult else { return }
        historyReview = Task { [weak self, reviewRevision, taskID] in
            await history.captureChanges(for: taskID) {
                guard let self, self.isWorkspaceTask else { throw CancellationError() }
                let item = try await self.result(for: reviewRevision)
                guard self.isWorkspaceTask, self.taskID == taskID else { throw CancellationError() }
                return item.review
            }
        }
    }

    private func notifySidebar() {
        guard let surface,
              let owner = TerminalController.controller(owning: surface) as? TerminalController else { return }
        owner.sidebar.workspaceTreeDidChange()
    }
}

@MainActor
extension Ghostty.SurfaceView {
    /// A project move never changes the CLI's launch project. Retain the last
    /// group there even before the CLI starts or has a conversation ID.
    func updateLaunchGroup(in catalog: WorkspaceCatalog) {
        guard let projectID = workspaceSession.projectID else { return }
        let tool: WorkspaceAgent
        let sessionID: UUID?
        if let agent = workspaceAgent {
            guard agent.launchProjectID == projectID else { return }
            agent.launchGroupID = workspaceSession.groupID
            tool = agent.tool
            sessionID = agent.sessionID
        } else {
            guard let pending = pendingWorkspaceLaunch, let agent = pending.workspaceAgent,
                  pending.workspaceSession.projectID == projectID else { return }
            setPendingWorkspaceGroup(workspaceSession.groupID)
            tool = agent
            sessionID = pending.workspaceResumeID
        }
        guard let sessionID,
              WorkspaceConversationRegistry.shared.surface(for: tool, sessionID: sessionID, excluding: self) == nil
        else { return }
        catalog.moveConversation(sessionID, tool: tool, in: projectID, to: workspaceSession.groupID)
    }

    func launchGroupID(in project: WorkspaceProject) -> UUID? {
        if let agent = workspaceAgent {
            guard project.id == agent.launchProjectID else { return nil }
            return project.group(agent.launchGroupID)?.id
        }
        guard let pending = pendingWorkspaceLaunch, pending.workspaceAgent != nil,
              pending.workspaceSession.projectID == project.id else { return nil }
        return project.group(pending.workspaceSession.groupID)?.id
    }
}
