import Combine
import Foundation

/// A historical observation, never an authorization to run, resume or merge.
struct WorkspaceTaskRecord: Codable, Identifiable, Equatable {
    struct Changes: Codable, Equatable {
        let branch: String
        let head: String?
        struct Delta: Codable, Equatable {
            let added: Int
            let removed: Int
            let count: Int

            init(_ changes: WorkspaceChangeCount) {
                added = changes.added
                removed = changes.removed
                count = changes.paths.count
            }
        }

        let working: Delta
        let committed: Delta?
        let untracked: Int
        let paths: [String]
        let count: Int

        init(_ review: WorkspaceAgentReview) {
            branch = review.branch
            head = review.head
            working = Delta(review.working)
            committed = review.committed.map(Delta.init)
            untracked = review.untracked.count
            let files = review.working.paths + review.untracked + (review.committed?.paths ?? [])
            var seen = Set<Data>()
            let unique = files.filter { seen.insert(Data($0.utf8)).inserted }
            count = unique.count
            paths = unique.prefix(20).map { String($0.prefix(240)) }
        }
    }

    struct Test: Codable, Equatable {
        let name: String
        let date: Date
        let status: String
        let commit: String?
    }

    let id: UUID
    let projectID: UUID
    let project: String
    var title: String
    let tool: WorkspaceAgent
    var phase: WorkspaceAgentStatus.Phase
    var updated = Date()
    var archived = false
    var changes: Changes?
    // Older rows and tasks still in progress have no capture result.
    var changesUnavailable: Bool?
    var decision: WorkspaceAcceptanceDecision?
    var test: Test?

    mutating func recordTest(_ result: Test) {
        if let test, result.date < test.date { return }
        test = result
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let fields = [title, project, tool.rawValue, phase.title, changes?.branch, changes?.head,
                      decision?.title, test?.name, test?.commit].compactMap { $0 } + (changes?.paths ?? [])
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            fields.contains { $0.localizedStandardContains(String(word)) }
        }
    }
}

@MainActor
final class WorkspaceTaskHistory: ObservableObject {
    static let shared = WorkspaceTaskHistory(defaults: .ghostty)
    static let key = "WorkspaceTaskHistoryV1"
    @Published private(set) var records = [WorkspaceTaskRecord]()
    @Published private(set) var failure: String?
    private let defaults: UserDefaults
    private let catalog: WorkspaceCatalog
    private let recentLimit: Int
    // Re-encode only the changed row when several agents report at once.
    private var encoded = [UUID: Data]()

    init(defaults: UserDefaults, recentLimit: Int = 200, catalog: WorkspaceCatalog? = nil) {
        self.defaults = defaults
        self.recentLimit = recentLimit
        self.catalog = catalog ?? .shared
        guard let stored = defaults.object(forKey: Self.key) else { return }
        do {
            guard let data = stored as? [Data] else { throw CocoaError(.fileReadCorruptFile) }
            let decoder = PropertyListDecoder()
            let decoded = try data.map { try decoder.decode(WorkspaceTaskRecord.self, from: $0) }
            guard Set(decoded.map(\.id)).count == decoded.count else { throw CocoaError(.fileReadCorruptFile) }
            encoded = Dictionary(uniqueKeysWithValues: zip(decoded.map(\.id), data))
            records = decoded
        } catch {
            failure = localized("Cannot read task history. The original data was preserved.")
        }
    }

    func save(_ record: WorkspaceTaskRecord, promote: Bool = true) {
        guard failure == nil else { return }
        var next = records
        var position = 0
        if let index = next.firstIndex(where: { $0.id == record.id }) {
            if next[index] == record { return }
            if !promote { position = index }
            next.remove(at: index)
        }
        next.insert(record, at: position)
        do {
            encoded[record.id] = try PropertyListEncoder().encode(record)
            var recent = 0
            next.removeAll { entry in
                if entry.archived { return false }
                recent += 1
                guard recent > recentLimit else { return false }
                encoded.removeValue(forKey: entry.id)
                return true
            }
            let rows = next.compactMap { encoded[$0.id] }
            guard rows.count == next.count else { throw CocoaError(.fileReadCorruptFile) }
            defaults.set(rows, forKey: Self.key)
            records = next
        } catch {
            failure = localized("Cannot save task history. \(error.localizedDescription)")
        }
    }

    func archive(_ id: UUID, archived: Bool) {
        guard var record = records.first(where: { $0.id == id }) else { return }
        record.archived = archived
        save(record)
    }

    func record(
        _ agent: WorkspaceAgentSession, review: WorkspaceAgentReview? = nil,
        decision: WorkspaceAcceptanceDecision? = nil, undo: Bool = false
    ) {
        guard let projectID = agent.launchProjectID,
              let project = catalog.projects.first(where: { $0.id == projectID }),
              project.directory.path == agent.projectDirectory?.path else { return }
        var entry = records.first { $0.id == agent.taskID } ?? WorkspaceTaskRecord(
            id: agent.taskID, projectID: projectID, project: project.name, title: agent.taskTitle,
            tool: agent.tool, phase: agent.status.phase
        )
        let old = entry
        entry.title = agent.taskTitle
        entry.phase = agent.status.phase
        // A subsequent refresh of the worktree must not move a past decision to a new head.
        if let decision {
            entry.decision = decision
            entry.changes = review.map(WorkspaceTaskRecord.Changes.init)
            entry.changesUnavailable = false
        } else if undo {
            entry.decision = nil
        } else if entry.decision == nil, let review {
            entry.changes = .init(review)
            entry.changesUnavailable = false
        }
        if entry != old { entry.updated = Date() }
        save(entry)
    }

    /// A newer prompt may cancel the read after Git has already returned.
    /// Only update the original row, preserving any verified review or decision.
    func captureChanges(for id: UUID, read: () async throws -> WorkspaceAgentReview?) async {
        let review: WorkspaceAgentReview?
        do {
            try Task.checkCancellation()
            review = try await read()
            try Task.checkCancellation()
        } catch {
            if !(error is CancellationError) {
                Ghostty.logger.warning("Cannot capture task changes: \(error.localizedDescription, privacy: .private)")
            }
            guard var entry = records.first(where: { $0.id == id }), entry.decision == nil,
                  entry.changes == nil, entry.changesUnavailable == nil else { return }
            entry.changesUnavailable = true
            save(entry, promote: false)
            return
        }
        guard var entry = records.first(where: { $0.id == id }), entry.decision == nil else { return }
        entry.changes = review.map(WorkspaceTaskRecord.Changes.init)
        entry.changesUnavailable = false
        save(entry, promote: false)
    }

    func recordTest(_ run: WorkspaceCommandRun, id: UUID) {
        guard var record = records.first(where: { $0.id == id }), !run.state.active else { return }
        record.recordTest(.init(name: run.command.name, date: run.date, status: run.state.title, commit: run.origin?.version?.cleanHead))
        save(record)
    }
}
