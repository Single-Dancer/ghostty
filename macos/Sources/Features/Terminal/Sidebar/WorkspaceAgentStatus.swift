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
    private var previousTurnID: String?
    private var authoritativeExit = false
    private var approvals = Approvals()
    private var elicitations = Set<String?>()
    private var hasDialog = false

    init(resuming id: UUID? = nil) {
        sessionID = id
        originalSessionID = id
    }

    var phase: Phase {
        if approvals.pending { return .approval }
        if hasDialog || !elicitations.isEmpty { return .reply }
        return work
    }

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
        guard id != previousTurnID else { return false }
        if event.kind == .submitted { return id != turnID }
        return turnID == nil || turnID == id
    }

    mutating func apply(_ event: WorkspaceAgentEvent, focused: Bool = false) {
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
            previousTurnID = turnID
            turnID = nil
            reset(.idle)
        case .submitted:
            receivedStop = false
            previousTurnID = turnID
            turnID = event.turnID
            reset(.running)
        case .startedTool:
            work = .running
            approvals.start(event)
        case .approval:
            work = .running
            approvals.request(event)
        case .reply:
            work = .running
            if event.source == .elicitation {
                elicitations.insert(event.request)
            } else {
                hasDialog = true
            }
        case .answered:
            elicitations.remove(event.request)
            hasDialog = false
        case .completedTool:
            approvals.complete(event)
        case .modelRequest:
            // Codex also continues after a denied tool, without PostToolUse.
            work = .running
            approvals = Approvals()
        case .completedBatch:
            approvals = Approvals()
            // Claude doesn't emit ElicitationResult for an answer supplied
            // by a hook. All tools in this batch have now resolved.
            elicitations.removeAll()
        case .interrupted:
            reset(.idle)
        case .stopped:
            guard !receivedStop else { return }
            receivedStop = true
            reset(.idle)
            unread = !focused
        case .turnFailed:
            reset(.turnFailed)
        case .ended:
            reset(.unknown)
        }
    }

    private mutating func reset(_ phase: Phase) {
        work = phase
        approvals = Approvals()
        elicitations.removeAll()
        hasDialog = false
    }

    mutating func markRead() {
        unread = false
    }

    mutating func exit(failed: Bool, authoritative: Bool = false) {
        // login(1) can exit successfully after the CLI failed. Only the
        // first direct CLI result may supersede the native exit status.
        guard !work.finished || (authoritative && !authoritativeExit) else { return }
        // A successful wrapper exit cannot turn a failed task into a result to approve.
        let failedTurn = work == .turnFailed
        authoritativeExit = authoritative || failedTurn
        reset(failed || failedTurn ? .failed : .exited)
        unread = false
    }
}

private struct Approvals: Equatable {
    // Claude omits tool_use_id for a permission prompt. Its batch boundary
    // is reliable even when the notification is the only signal we get.
    private var requests = Set<String?>()
    private var hasNotice = false
    private var active = [String: Set<String>]()
    private var candidates = [String: Set<String>]()
    private var anonymous = [String: Int]()
    private var completed = Set<String>()

    var pending: Bool {
        hasNotice || !requests.isEmpty || !candidates.isEmpty || !anonymous.isEmpty
    }

    mutating func start(_ event: WorkspaceAgentEvent) {
        guard let id = event.request, let tool = event.toolName, !completed.contains(id) else { return }
        active[tool, default: []].insert(id)
    }

    mutating func request(_ event: WorkspaceAgentEvent) {
        // A delayed notification can duplicate an ordinary request. Retain
        // it only until we have a more precise signal, in either order.
        if event.source == .notification {
            if !pending { hasNotice = true }
            return
        }
        hasNotice = false
        if let id = event.request {
            if !completed.contains(id) { requests.insert(id) }
        } else if let tool = event.toolName {
            // Codex provides the call ID only before and after execution.
            // If parallel calls share a name, wait for every plausible ID.
            anonymous[tool, default: 0] += 1
            if let ids = active[tool], !ids.isEmpty {
                candidates[tool, default: []].formUnion(ids)
            }
        } else {
            requests.insert(nil)
        }
    }

    mutating func complete(_ event: WorkspaceAgentEvent) {
        guard let id = event.request, completed.insert(id).inserted else { return }
        let identified = requests.remove(id) != nil
        guard let tool = event.toolName else { return }
        let sawStart = active[tool]?.remove(id) != nil
        let candidate = candidates[tool]?.remove(id) != nil
        if candidates[tool]?.isEmpty == true { candidates[tool] = nil }
        if candidate || !sawStart, !identified, let count = anonymous[tool] {
            anonymous[tool] = count == 1 ? nil : count - 1
        }
    }
}
