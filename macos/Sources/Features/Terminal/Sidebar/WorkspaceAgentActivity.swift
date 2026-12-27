import Foundation

enum WorkspaceTaskStage: CaseIterable {
    case waiting, running, attention, review, done

    init(status: WorkspaceAgentStatus, decision: WorkspaceAcceptanceDecision?) {
        if status.phase.needsResponse {
            self = .attention
        } else if status.phase == .running {
            self = .running
        } else if let decision {
            self = decision == .accepted ? .done : .waiting
        } else if status.phase == .failed || status.phase == .turnFailed {
            self = .attention
        } else {
            self = status.receivedStop || status.phase == .exited ? .review : .waiting
        }
    }

    var title: String {
        switch self {
        case .waiting: return localized("Waiting")
        case .running: return localized("Running")
        case .attention: return localized("Needs Attention")
        case .review: return localized("Awaiting Review")
        case .done: return localized("Done")
        }
    }

    var icon: String {
        switch self {
        case .waiting: return "clock"
        case .running: return "play.circle"
        case .attention: return "exclamationmark.bubble"
        case .review: return "checklist"
        case .done: return "checkmark.circle"
        }
    }
}

/// Keep only status metadata for the current conversation. A pending
/// question follows the live CLI, even after the rest of the inbox is read.
struct WorkspaceAgentActivity {
    struct Notice: Identifiable {
        let id = UUID()
        let phase: WorkspaceAgentStatus.Phase
        let date: Date
        var unread: Bool

        var title: String { phase == .idle ? localized("Turn Completed") : phase.title }
        var failed: Bool { phase == .failed || phase == .turnFailed }
    }

    private(set) var pending: Notice?
    private(set) var recent: [Notice] = []
    private(set) var hasStarted = false
    private var activeSince: TimeInterval?
    private var elapsed: TimeInterval = 0

    func duration(at uptime: TimeInterval) -> TimeInterval {
        elapsed + (activeSince.map { max(0, uptime - $0) } ?? 0)
    }

    var unreadCount: Int {
        recent.filter(\.unread).count + (pending == nil ? 0 : 1)
    }

    mutating func markRead(_ id: UUID? = nil) {
        for index in recent.indices where id == nil || recent[index].id == id {
            recent[index].unread = false
        }
    }

    mutating func update(
        from previous: WorkspaceAgentStatus, to current: WorkspaceAgentStatus,
        date: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        if current.changedConversation(from: previous) { self = Self() }
        let phase = current.phase
        let working = phase == .running || phase.needsResponse
        if working {
            hasStarted = true
            if activeSince == nil { activeSince = uptime }
        } else if activeSince != nil {
            elapsed = duration(at: uptime)
            activeSince = nil
        }

        if phase != previous.phase || current.turnID != previous.turnID {
            pending = phase.needsResponse ? Notice(phase: phase, date: date, unread: true) : nil
        }
        if previous.unread && !current.unread && phase == .idle && previous.phase == .idle,
           recent.first?.phase == .idle {
            recent[0].unread = false
        }
        // A normal exit following Stop is the same completion, not another task.
        switch phase {
        case .idle where current.receivedStop && !previous.receivedStop:
            recent.insert(Notice(phase: phase, date: date, unread: current.unread), at: 0)
        case .turnFailed, .failed, .exited:
            guard phase != previous.phase else { return }
            if phase == .exited && (previous.receivedStop || previous.phase == .turnFailed) { return }
            if phase == .failed && previous.phase == .turnFailed { return }
            if previous.phase == .exited, recent.first?.phase == .exited { recent.removeFirst() }
            recent.insert(Notice(phase: phase, date: date, unread: true), at: 0)
        default: return
        }
        if recent.count > 20 { recent.removeLast() }
    }
}

/// A submit can follow an interrupt or a failed tool without a Stop event.
/// Only the first prompt belongs to the record created at agent launch.
struct WorkspaceTaskIdentity {
    private(set) var id = UUID()
    private var submitted = false

    mutating func observe(
        _ event: WorkspaceAgentEvent?, from previous: WorkspaceAgentStatus, to current: WorkspaceAgentStatus
    ) -> Bool {
        if current.changedConversation(from: previous) {
            id = UUID()
            submitted = false
            return true
        }
        guard event?.kind == .submitted else { return false }
        defer { submitted = true }
        guard submitted || previous.receivedStop || previous.phase == .turnFailed else { return false }
        id = UUID()
        return true
    }
}
