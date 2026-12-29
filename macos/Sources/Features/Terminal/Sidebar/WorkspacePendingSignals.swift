import Foundation

extension Notification.Name {
    static let workspacePendingSignalsDidChange = Notification.Name("WorkspacePendingSignalsDidChange")
}

/// Local identity lasts only until this request is resolved. A CLI can reuse
/// a call ID after a new prompt, a resume or a replacement PTY.
struct WorkspacePendingRequest: Identifiable, Equatable {
    enum Kind { case approval, reply, failure }

    let id: UUID
    let kind: Kind
    let date: Date
    let isIdentified: Bool

    init(id: UUID = UUID(), kind: Kind, date: Date = Date(), isIdentified: Bool = true) {
        self.id = id
        self.kind = kind
        self.date = date
        self.isIdentified = isIdentified
    }
}

/// Correlate hook metadata inside one turn. A notification can describe an
/// existing request, and a tool name alone can describe several parallel calls.
struct WorkspacePendingSignals: Equatable {
    private enum Key: Hashable {
        case tool(String)
        case anonymous(String?, WorkspacePendingRequest.Kind)
        case permissionNotice
        case elicitation(String?)
        case dialog

        var isTool: Bool {
            switch self {
            case .tool, .anonymous, .permissionNotice: return true
            case .elicitation, .dialog: return false
            }
        }
    }

    private struct AmbiguousCalls: Equatable {
        var candidates = Set<String>()
        var outstanding = 0
    }

    private var entries: [Key: WorkspacePendingRequest] = [:]
    private var active: [String: Set<String>] = [:]
    private var ambiguous: [String: AmbiguousCalls] = [:]
    private var resolved = Set<Key>()

    var requests: [WorkspacePendingRequest] {
        entries.values.sorted { lhs, rhs in
            lhs.date == rhs.date ? lhs.id.uuidString < rhs.id.uuidString : lhs.date < rhs.date
        }
    }

    var awaitingApproval: Bool { entries.values.contains { $0.kind == .approval } }
    var awaitingReply: Bool { entries.values.contains { $0.kind == .reply } }

    mutating func start(_ event: WorkspaceAgentEvent) {
        guard let id = event.request, let tool = event.toolName, !resolved.contains(.tool(id)) else { return }
        active[tool, default: []].insert(id)
    }

    mutating func request(_ event: WorkspaceAgentEvent, at date: Date, isSnoozed: (UUID) -> Bool) {
        let kind: WorkspacePendingRequest.Kind = event.kind == .approval ? .approval : .reply
        if event.source == .notification {
            // Claude also sends permission_prompt for AskUserQuestion.
            notice(kind == .approval ? .permissionNotice : .dialog, kind: kind, at: date)
        } else if kind == .reply && event.source != .tool {
            if event.source == .elicitation || event.request != nil {
                insert(.elicitation(event.request), kind: .reply, at: date, identified: event.request != nil)
            } else {
                notice(.dialog, kind: .reply, at: date)
            }
        } else if let id = event.request {
            insert(.tool(id), kind: kind, at: date, identified: true)
        } else {
            let key = Key.anonymous(event.toolName, kind)
            if let tool = event.toolName {
                permission(for: tool, kind: kind, at: date)
            } else {
                insert(key, kind: kind, at: date, identified: false)
            }
            // An explicit prompt without any correlation evidence may be new.
            // Retain the old identity on ordinary redelivery and reminders.
            if let current = entries[key], isSnoozed(current.id) {
                entries[key] = .init(kind: kind, date: date, isIdentified: false)
            }
        }
    }

    private mutating func notice(_ key: Key, kind: WorkspacePendingRequest.Kind, at date: Date) {
        guard !entries.keys.contains(where: { $0.isTool == key.isTool }) else { return }
        entries[key] = .init(kind: kind, date: date, isIdentified: false)
    }

    private mutating func insert(_ key: Key, kind: WorkspacePendingRequest.Kind, at date: Date, identified: Bool) {
        guard !resolved.contains(key), entries[key] == nil else { return }
        let prior = entries.removeValue(forKey: key.isTool ? .permissionNotice : .dialog)
        entries[key] = .init(id: prior?.id ?? UUID(), kind: kind, date: prior?.date ?? date, isIdentified: identified)
    }

    private mutating func permission(for tool: String, kind: WorkspacePendingRequest.Kind, at date: Date) {
        let started = active[tool] ?? []
        let calls = started.filter { entries[.tool($0)] == nil }
        if calls.count == 1, let id = calls.first, ambiguous[tool] == nil {
            insert(.tool(id), kind: kind, at: date, identified: true)
            return
        }
        // Without an unambiguous call ID keep the group visible until every
        // plausible call has resolved, or the CLI confirms the batch is over.
        var group = ambiguous[tool] ?? AmbiguousCalls()
        let key = Key.anonymous(tool, kind)
        if started.count == 1, calls.isEmpty, let id = started.first,
           let prior = entries.removeValue(forKey: .tool(id)) {
            // A repeated prompt with only one observed start may be a
            // redelivery or a missing start. Keep its original identity.
            entries[key] = .init(id: prior.id, kind: kind, date: prior.date, isIdentified: false)
            group.candidates.insert(id)
            group.outstanding = 1
        } else if let prior = entries[key], !calls.isSubset(of: group.candidates) || group.outstanding < calls.count {
            // Another plausible call must not inherit the group's snooze.
            entries[key] = .init(kind: kind, date: prior.date, isIdentified: false)
        }
        group.candidates.formUnion(calls)
        group.outstanding += 1
        ambiguous[tool] = group
        insert(key, kind: kind, at: date, identified: false)
    }

    mutating func answer(_ id: String?) {
        entries[.dialog] = nil
        entries[.elicitation(id)] = nil
        if let id { resolved.insert(.elicitation(id)) }
    }

    mutating func complete(_ event: WorkspaceAgentEvent) {
        guard let id = event.request, resolved.insert(.tool(id)).inserted else { return }
        let identified = entries.removeValue(forKey: .tool(id)) != nil
        guard let tool = event.toolName ?? active.first(where: { $0.value.contains(id) })?.key else { return }
        let sawStart = active[tool]?.remove(id) != nil
        guard var group = ambiguous[tool] else { return }
        let candidate = group.candidates.remove(id) != nil
        if (candidate || !sawStart) && !identified && group.outstanding > 0 { group.outstanding -= 1 }
        if group.candidates.isEmpty && group.outstanding == 0 {
            ambiguous[tool] = nil
            entries[.anonymous(tool, .approval)] = nil
            entries[.anonymous(tool, .reply)] = nil
        } else {
            ambiguous[tool] = group
        }
    }

    mutating func finishTools(includingElicitations: Bool) {
        // Codex may continue with a model call after denial. Claude may
        // auto-answer an elicitation and omit ElicitationResult entirely.
        resolved.formUnion(active.values.flatMap { $0.map(Key.tool) })
        for key in entries.keys {
            switch key {
            case .tool: resolved.insert(key)
            case .elicitation(.some) where includingElicitations: resolved.insert(key)
            default: break
            }
        }
        entries = entries.filter { key, _ in
            if key == .dialog { return true }
            return !includingElicitations && !key.isTool
        }
        active.removeAll()
        ambiguous.removeAll()
    }
}
