import Foundation

enum WorkspacePendingSnooze: CaseIterable {
    case fiveMinutes, fifteenMinutes, oneHour, tomorrow

    func deadline(from now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .fiveMinutes: return now.addingTimeInterval(300)
        case .fifteenMinutes: return now.addingTimeInterval(900)
        case .oneHour: return now.addingTimeInterval(3600)
        case .tomorrow:
            // Advance a calendar day, even across a daylight saving transition.
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
            return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)!
        }
    }
}

/// A presentation is scoped to a live PTY. Undo can reattach it, but restoring
/// a snapshot or resuming the same conversation creates a fresh presentation.
final class WorkspacePendingPresentation {
    private var deadlines: [UUID: Date] = [:]
    private var seen = Set<UUID>()
    var number: Int?

    func snooze(_ ids: Set<UUID>, until date: Date) {
        for id in ids { deadlines[id] = date }
    }

    func resume(_ ids: Set<UUID>) {
        for id in ids { deadlines[id] = nil }
    }

    func contains(_ id: UUID, snoozed: Bool, now: Date) -> Bool {
        (deadlines[id].map { $0 > now } ?? false) == snoozed
    }

    /// Keep the request identity separate from the session identity. Neither
    /// marking a reply read nor delivering an alert resolves a request.
    func reconcile(_ requests: [WorkspacePendingRequest], now: Date) -> WorkspacePendingPartition {
        var result = WorkspacePendingPartition()
        let live = Set(requests.map(\.id))
        deadlines = deadlines.filter { live.contains($0.key) }
        seen.formIntersection(live)
        for request in requests {
            if let deadline = deadlines[request.id] {
                if deadline > now {
                    result.deferred.append(request)
                    result.earliestDeadline = min(result.earliestDeadline ?? deadline, deadline)
                    continue
                }
                deadlines[request.id] = nil
                seen.remove(request.id)
            }
            result.active.append(request)
            if seen.insert(request.id).inserted { result.arrivals.insert(request.id) }
        }
        return result
    }
}

struct WorkspacePendingPartition {
    var active: [WorkspacePendingRequest] = []
    var deferred: [WorkspacePendingRequest] = []
    var earliestDeadline: Date?
    var arrivals = Set<UUID>()
}

struct WorkspacePendingLabel {
    let tool: String
    let title: String
    let project: String?
    let anonymousNumber: Int?
}

struct WorkspacePendingRow: Identifiable, Equatable {
    let id: UUID
    var requestIDs: Set<UUID>
    let kind: WorkspacePendingRequest.Kind
    let tool: String
    let title: String
    let project: String?
    let isPrivate: Bool
    let since: Date
    let requestCount: Int?
    let until: Date?
    var isSnoozed: Bool { until != nil }

    static func make(
        id: UUID, requests: [WorkspacePendingRequest], label: WorkspacePendingLabel, until: Date? = nil
    ) -> Self? {
        guard let since = requests.map(\.date).min() else { return nil }
        let kind: WorkspacePendingRequest.Kind
        if requests.contains(where: { $0.kind == .approval }) {
            kind = .approval
        } else {
            kind = requests.contains(where: { $0.kind == .reply }) ? .reply : .failure
        }
        return Self(
            id: id, requestIDs: Set(requests.map(\.id)), kind: kind, tool: label.tool,
            title: label.anonymousNumber.map { "\(label.tool) \($0)" } ?? label.title,
            project: label.anonymousNumber == nil ? label.project : nil, isPrivate: label.anonymousNumber != nil,
            since: since, requestCount: requests.allSatisfy(\.isIdentified) ? requests.count : nil, until: until
        )
    }

    static func ordered(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.since == rhs.since ? lhs.id.uuidString < rhs.id.uuidString : lhs.since < rhs.since
    }
}

struct WorkspacePendingSnapshot: Equatable {
    var pending: [WorkspacePendingRow] = []
    var snoozed: [WorkspacePendingRow] = []
    var running = 0
    var completed = 0
}
