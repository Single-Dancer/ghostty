import Combine
import Darwin
import Foundation

enum WorkspaceAcceptanceDecision: String, Codable {
    case accepted, changesRequested

    var title: String {
        switch self {
        case .accepted: return localized("Accepted")
        case .changesRequested: return localized("Changes Requested")
        }
    }
}

/// Porcelain status alone cannot distinguish two edits to an unstaged file.
/// Compare metadata too, without opening untracked files or following symlinks.
struct WorkspaceAcceptanceVersion: Equatable, Sendable {
    let identity: WorkspaceCheckoutIdentity
    let head: String
    let branch: Data
    private let changes: [Change]

    var cleanHead: String? { changes.isEmpty && head != "(initial)" ? head : nil }

    init(snapshot: GitChangeSnapshot, identity: WorkspaceCheckoutIdentity) async throws {
        self.identity = identity
        head = snapshot.head
        branch = Data(snapshot.branch.utf8)
        var entries = [Change]()
        for file in snapshot.files {
            try Task.checkCancellation()
            entries.append(try await Change(file, in: snapshot.root))
        }
        changes = entries
    }

    private struct Change: Equatable, Sendable {
        let file: GitChangeFile
        let path: Data
        let oldPath: Data?
        let metadata: String?

        init(_ file: GitChangeFile, in root: URL) async throws {
            self.file = file
            path = Data(file.path.utf8)
            oldPath = file.oldPath.map { Data($0.utf8) }
            guard file.readsWorkingFile else {
                metadata = nil
                return
            }
            if file.newMode == "160000" {
                metadata = try await WorkspaceGitChanges.workingGitlinkID(file.path, in: root)
                return
            }
            var info = stat()
            guard lstat(root.path + "/" + file.path, &info) == 0 else { throw GitChangeReadError.indexChanged }
            let time = info.st_ctimespec
            metadata = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(time.tv_sec):\(time.tv_nsec)"
        }
    }
}

extension WorkspaceAgentReview {
    func validate() async throws {
        try await base.identity.verifyGit(at: base.root)
        let snapshot = try await WorkspaceGitChanges.snapshot(in: base.root)
        guard snapshot.root.path == base.root.path,
              try WorkspaceCheckoutIdentity(base.root) == base.identity,
              try await WorkspaceAcceptanceVersion(snapshot: snapshot, identity: base.identity) == version else {
            throw GitChangeReadError.indexChanged
        }
    }
}

/// Decisions live only as long as the original PTY, including undo. A new
/// turn, a different checkout or a refreshed Git report invalidates approval.
@MainActor
final class WorkspaceAcceptanceStore: ObservableObject {
    typealias ReadResult = @MainActor (WorkspaceAgentSession, Int) async throws -> WorkspaceHandoff.Item

    static let shared = WorkspaceAcceptanceStore()

    private final class Record {
        let decision: WorkspaceAcceptanceDecision
        let revision: Int
        let version: WorkspaceAcceptanceVersion?

        init(_ decision: WorkspaceAcceptanceDecision, item: WorkspaceHandoff.Item) {
            self.decision = decision
            revision = item.revision
            version = item.review?.version
        }
    }

    private let records = NSMapTable<WorkspaceAgentSession, Record>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )
    private let history: WorkspaceTaskHistory
    private let readResult: ReadResult

    init(history: WorkspaceTaskHistory? = nil, readResult: @escaping ReadResult = { try await $0.result(for: $1) }) {
        self.history = history ?? .shared
        self.readResult = readResult
    }

    func decision(for agent: WorkspaceAgentSession) -> WorkspaceAcceptanceDecision? {
        guard let record = records.object(forKey: agent),
              record.revision == agent.reviewRevision, agent.hasOriginalRoot else { return nil }
        return record.decision
    }

    func approved(_ item: WorkspaceHandoff.Item, for agent: WorkspaceAgentSession) -> Bool {
        guard decision(for: agent) == .accepted, let record = records.object(forKey: agent) else { return false }
        return record.revision == item.revision && record.version == item.review?.version
    }

    func accepted(for agent: WorkspaceAgentSession, head: String, branch: String) -> Bool {
        guard decision(for: agent) == .accepted, let version = records.object(forKey: agent)?.version else {
            return false
        }
        return version.cleanHead == head && version.branch.elementsEqual(branch.utf8) &&
            (try? WorkspaceCheckoutIdentity(agent.launchRoot.directory)) == version.identity
    }

    func set(_ decision: WorkspaceAcceptanceDecision, for agent: WorkspaceAgentSession, item: WorkspaceHandoff.Item) {
        guard agent.hasOriginalRoot, agent.reviewRevision == item.revision else { return }
        objectWillChange.send()
        records.setObject(Record(decision, item: item), forKey: agent)
        history.record(agent, review: item.review, decision: decision)
    }

    func read(for agent: WorkspaceAgentSession, revision: Int) async throws -> WorkspaceHandoff.Item {
        do {
            let item = try await readResult(agent, revision)
            reconcile(item, for: agent)
            return item
        } catch {
            if !Task.isCancelled { suspendApproval(for: agent, revision: revision) }
            throw error
        }
    }

    /// Losing access to the reviewed version cannot erase a user's decision.
    func suspendApproval(for agent: WorkspaceAgentSession, revision: Int) {
        guard revision == agent.reviewRevision, let record = records.object(forKey: agent),
              record.revision == revision, record.decision == .accepted else { return }
        remove(for: agent)
    }

    func reconcile(_ item: WorkspaceHandoff.Item, for agent: WorkspaceAgentSession) {
        guard item.revision == agent.reviewRevision else { return }
        if let record = records.object(forKey: agent),
           record.revision != item.revision || (record.decision == .accepted && record.version != item.review?.version) {
            remove(for: agent)
        }
        if agent.status.hasTaskResult { history.record(agent, review: item.review) }
    }

    func undo(for agent: WorkspaceAgentSession) {
        history.record(agent, undo: true)
        remove(for: agent)
    }

    private func remove(for agent: WorkspaceAgentSession) {
        objectWillChange.send()
        records.removeObject(forKey: agent)
    }
}

struct WorkspaceTestOrigin {
    weak var agent: WorkspaceAgentSession?
    let revision: Int
    let version: WorkspaceAcceptanceVersion?

    @MainActor
    func scope(for current: WorkspaceAgentSession, version: WorkspaceAcceptanceVersion?) -> WorkspaceCommandTest.Scope {
        guard agent === current, revision == current.reviewRevision, self.version == version else { return .directory }
        return version?.cleanHead.map(WorkspaceCommandTest.Scope.commit) ?? .task
    }
}
