import Foundation

struct WorkspaceAgentStatus: Equatable {
    enum Phase: String, Codable {
        case unknown, idle, running, approval, reply, turnFailed, exited, failed

        var title: String {
            switch self {
            case .unknown: return localized("Unknown")
            case .idle: return localized("Idle")
            case .running: return localized("Running")
            case .approval: return localized("Awaiting Approval")
            case .reply: return localized("Awaiting Reply")
            case .turnFailed: return localized("Turn Failed")
            case .exited: return localized("Exited")
            case .failed: return localized("Unexpected Exit")
            }
        }

        var needsResponse: Bool { self == .approval || self == .reply }
        var finished: Bool { self == .exited || self == .failed }
    }

    private var work = Phase.unknown
    private var sessionID: UUID?
    private var originalSessionID: UUID?
    var isOriginalConversation: Bool { sessionID == originalSessionID }
    private(set) var unread = false
    private(set) var receivedStop = false
    private(set) var turnID: String?
    private var previousTurnIDs = Set<String>()
    private var authoritativeExit = false
    private var exitedWhileRunning = false
    private var signals = WorkspacePendingSignals()
    private var failure: WorkspacePendingRequest?

    init(resuming id: UUID? = nil) {
        sessionID = id
        originalSessionID = id
    }

    var phase: Phase {
        if signals.awaitingApproval { return .approval }
        if signals.awaitingReply { return .reply }
        return work
    }

    var pendingRequests: [WorkspacePendingRequest] {
        if let failure { return [failure] }
        return signals.requests
    }

    var isRunning: Bool { phase == .running }
    var completedNormally: Bool { receivedStop && [.idle, .unknown, .exited].contains(phase) }

    var hasTaskResult: Bool {
        phase.finished || phase == .turnFailed || (receivedStop && [.idle, .unknown].contains(phase))
    }

    func changedConversation(from previous: Self) -> Bool {
        previous.sessionID != nil && previous.sessionID != sessionID
    }

    /// The history recorder also needs to reject a delayed submission.
    /// A matching final event can still confirm a saved transcript after exit.
    func acceptsTurn(_ event: WorkspaceAgentEvent) -> Bool {
        guard let id = event.turnID else { return true }
        if event.kind == .started && event.source != .compact { return true }
        guard !previousTurnIDs.contains(id) else { return false }
        if event.kind == .submitted { return id != turnID }
        return turnID == nil || turnID == id
    }

    func acceptsLateFailure(_ event: WorkspaceAgentEvent) -> Bool {
        event.kind == .turnFailed && (work == .running || (work.finished && exitedWhileRunning)) &&
            event.sessionID != nil && event.sessionID == sessionID && event.turnID != nil && event.turnID == turnID
    }

    mutating func apply(
        _ event: WorkspaceAgentEvent, focused: Bool = false, date: Date = Date(), isSnoozed: (UUID) -> Bool = { _ in false }
    ) {
        if work.finished && acceptsLateFailure(event) {
            if work != .failed { failure = .init(kind: .failure, date: date) }
            work = .failed
            authoritativeExit = true
            return
        }
        guard !work.finished, acceptsTurn(event) else { return }
        // An interactive resume reuses the PTY. The first ID may arrive in
        // the middle of a turn and must not discard its pending work.
        if let id = event.sessionID {
            if let sessionID, sessionID != id {
                guard event.kind == .started, event.source != .compact else { return }
                self = Self(resuming: originalSessionID)
            }
            // The queue may not be inspected until after an interactive resume.
            // Pin the first ID here, even if it arrived after the first prompt.
            if originalSessionID == nil { originalSessionID = id }
            sessionID = id
        }
        // Only a new prompt or a different conversation supersedes StopFailure.
        guard work != .turnFailed || event.kind == .submitted else { return }
        // Even a matching late tool result must not reopen a closed turn.
        if let id = event.turnID, event.kind != .started, event.kind != .submitted {
            guard turnID == nil || work == .running || event.kind == .ended else { return }
            turnID = id
        }
        switch event.kind {
        case .started:
            // Both CLIs can re-run SessionStart in the middle of a turn.
            guard event.source != .compact else { return }
            receivedStop = false
            if let turnID { previousTurnIDs.insert(turnID) }
            turnID = nil
            reset(.idle)
        case .submitted:
            receivedStop = false
            if let turnID { previousTurnIDs.insert(turnID) }
            turnID = event.turnID
            reset(.running)
        case .startedTool:
            work = .running
            signals.start(event)
        case .approval, .reply:
            work = .running
            signals.request(event, at: date, isSnoozed: isSnoozed)
        case .answered:
            signals.answer(event.request)
        case .completedTool:
            signals.complete(event)
        case .modelRequest:
            work = .running
            signals.finishTools(includingElicitations: false)
        case .completedBatch:
            signals.finishTools(includingElicitations: true)
        case .interrupted:
            reset(.idle)
        case .stopped:
            guard !receivedStop else { return }
            receivedStop = true
            reset(.idle)
            unread = !focused
        case .turnFailed:
            reset(.turnFailed)
            failure = .init(kind: .failure, date: date)
        case .ended:
            reset(.unknown)
        }
    }

    private mutating func reset(_ phase: Phase) {
        work = phase
        signals = WorkspacePendingSignals()
        if phase != .failed { failure = nil }
    }

    mutating func ignoreFailure(_ id: UUID) {
        // Dismiss this alert without changing the task's acceptance state.
        if failure?.id == id { failure = nil }
    }

    mutating func markRead() {
        unread = false
    }

    mutating func exit(failed: Bool, authoritative: Bool = false, date: Date = Date()) {
        // login(1) can exit successfully after the CLI failed. Only the
        // first direct CLI result may supersede the native exit status.
        guard !work.finished || (authoritative && !authoritativeExit) else { return }
        // A successful wrapper exit cannot turn a failed task into a result to approve.
        if !work.finished { exitedWhileRunning = work == .running }
        let failedTurn = work == .turnFailed
        if failed && !failedTurn && work != .failed {
            failure = .init(kind: .failure, date: date)
        }
        authoritativeExit = authoritative || failedTurn
        reset(failed || failedTurn ? .failed : .exited)
        unread = false
    }
}
