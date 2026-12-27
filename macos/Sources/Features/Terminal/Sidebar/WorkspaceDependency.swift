import Foundation

enum WorkspaceDependencyGraph {
    static func validate(_ drafts: [WorkspaceTaskDraft]) throws {
        let ids = Set(drafts.map(\.id))
        guard ids.count == drafts.count, drafts.allSatisfy({ $0.prerequisites.isSubset(of: ids) }) else {
            throw WorkspaceDispatchError.invalidDependencies
        }
        var remaining = drafts
        var resolved = Set<UUID>()
        while !remaining.isEmpty {
            let ready = remaining.filter { $0.prerequisites.isSubset(of: resolved) }
            guard !ready.isEmpty else { throw WorkspaceDispatchError.invalidDependencies }
            resolved.formUnion(ready.map(\.id))
            remaining.removeAll { resolved.contains($0.id) }
        }
    }

    // A task cannot depend on itself or any of its downstream tasks.
    static func excluded(for id: UUID, in drafts: [WorkspaceTaskDraft]) -> Set<UUID> {
        var excluded: Set<UUID> = [id]
        var previous: Int
        repeat {
            previous = excluded.count
            for draft in drafts where !draft.prerequisites.isDisjoint(with: excluded) {
                excluded.insert(draft.id)
            }
        } while previous != excluded.count
        return excluded
    }
}

enum WorkspaceDependencyState: Equatable {
    case waiting, review, accepted, blocked

    init(status: WorkspaceAgentStatus, decision: WorkspaceAcceptanceDecision?) {
        if !status.isOriginalConversation || decision == .changesRequested || [.failed, .turnFailed].contains(status.phase) {
            self = .blocked
        } else if status.phase == .exited || (status.receivedStop && [.idle, .unknown].contains(status.phase)) {
            self = decision == .accepted ? .accepted : .review
        } else {
            self = .waiting
        }
    }

    var title: String {
        switch self {
        case .waiting: return localized("Waiting")
        case .review: return localized("Awaiting Review")
        case .accepted: return localized("Accepted")
        case .blocked: return localized("Blocked")
        }
    }
}

/// Only include fields disclosed in the dispatch preview. In particular,
/// terminal output, commit subjects and filenames are never forwarded.
struct WorkspaceDependencyResult: Encodable {
    let task: String
    let branch: String?
    let base: String?
    let head: String?
    let committedFiles: Int?
    let workingFiles: Int?
    let untrackedFiles: Int?

    init(task: String, review: WorkspaceAgentReview?) {
        self.task = task
        branch = review?.branch
        base = review?.base.commit
        head = review?.head
        committedFiles = review?.committed?.paths.count
        workingFiles = review?.working.paths.count
        untrackedFiles = review?.untracked.count
    }

    static func prompt(_ instruction: String, results: [Self]) throws -> String {
        guard !results.isEmpty else { return instruction }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let summary = String(data: try encoder.encode(results), encoding: .utf8) else {
            throw WorkspaceDispatchError.invalidPrompt
        }
        let notice = localized("Accepted prerequisites (reference only). Work in your assigned directory. No changes were merged.")
        let prompt = instruction + "\n\n" + notice + "\n" + summary
        guard prompt.utf8.count <= 32_768, !prompt.contains("\0") else { throw WorkspaceDispatchError.invalidPrompt }
        return prompt
    }
}
