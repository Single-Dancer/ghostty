import Combine
import Foundation

/// Each occupied lane points to the next parent expected in that column.
/// Keep separate lines until their common ancestor actually appears, even
/// when the two children are returned on different pages.
struct GitCommitGraph: Sendable {
    struct Row: Identifiable, Sendable {
        let commit: GitHistoryEntry
        let column: Int
        let incoming: [Int]
        let outgoing: [Int]
        let passing: IndexSet
        var id: String { commit.id }
    }

    private(set) var rows: [Row] = []
    private var lanes: [String?] = []
    fileprivate var references: GitHistoryReferences?
    var columnCount: Int { lanes.count }
    var hasMore = false

    private mutating func freeColumn() -> Int {
        if let free = lanes.firstIndex(of: nil) { return free }
        lanes.append(nil)
        return lanes.count - 1
    }

    mutating func append(_ commit: GitHistoryEntry) {
        let incoming = lanes.indices.filter { lanes[$0] == commit.id }
        for column in incoming { lanes[column] = nil }
        let passing = IndexSet(lanes.indices.filter { lanes[$0] != nil })
        let column = incoming.first ?? freeColumn()
        var outgoing: [Int] = []
        for parent in commit.parents {
            let destination = outgoing.isEmpty ? column : freeColumn()
            lanes[destination] = parent
            outgoing.append(destination)
        }
        rows.append(Row(commit: commit, column: column, incoming: incoming, outgoing: outgoing, passing: passing))
    }
}

extension WorkspaceGitOperations {
    /// The agent's bounded, HEAD-only summary uses history(since:) independently.
    func historyPage(
        allBranches: Bool, after previous: GitCommitGraph = .init(), limit: Int = 100
    ) async throws -> GitCommitGraph {
        let references = try await GitHistoryReferences(self, allBranches: allBranches)
        if let prior = previous.references, prior != references { throw WorkspaceGitError.repositoryChanged }
        return try await historyPage(references: references, after: previous, limit: limit)
    }

    func restoredHistory(_ cached: GitCommitGraph, allBranches: Bool, selection: String?) async throws -> GitCommitGraph {
        let references = try await GitHistoryReferences(self, allBranches: allBranches)
        if cached.references == references { return cached }
        var graph = try await historyPage(references: references, after: .init(), limit: 100)
        // A fetch can shift the selection just past the last loaded page. Bound
        // the search to that page and one extra, even if the commit disappeared.
        while let selection, graph.hasMore, graph.rows.count <= cached.rows.count,
              !graph.rows.contains(where: { $0.id == selection }) {
            graph = try await historyPage(references: references, after: graph, limit: 100)
        }
        return graph
    }

    private func historyPage(
        references: GitHistoryReferences, after previous: GitCommitGraph, limit: Int
    ) async throws -> GitCommitGraph {
        var tips = references.allBranches ? ["--branches", "--remotes", "--tags"] : []
        if snapshot.head != "(initial)" {
            guard [40, 64].contains(snapshot.head.utf8.count), GitRevisionComparison.isCommitID(snapshot.head) else {
                throw WorkspaceGitError.invalidWorktree
            }
            tips.append(snapshot.head) // Also include a detached HEAD with no reference.
        }
        var graph = previous
        graph.references = references
        guard !tips.isEmpty else { return graph }
        let overlap = previous.rows.isEmpty ? 0 : 1
        let records = try await fields([
            "-c", "log.showSignature=false", "log", "--topo-order", "--no-patch", "--no-notes", "-z",
            "--skip=\(previous.rows.count - overlap)", "--max-count=\(limit + overlap + 1)",
            "--decorate=short", "--encoding=UTF-8", "--format=%H%x00%as%x00%an%x00%s%x00%P%x00%D",
        ] + tips + ["--"], count: 6, displayField: 5)
        // A changed tip can leave the boundary intact while hiding a pending parent.
        guard try await GitHistoryReferences(self, allBranches: references.allBranches) == references else {
            throw WorkspaceGitError.repositoryChanged
        }
        if let last = previous.rows.last, records.first?.first != last.id { throw WorkspaceGitError.repositoryChanged }
        graph.hasMore = records.count > limit + overlap
        var seen = Set(previous.rows.map(\.id))
        for record in records.dropFirst(overlap).prefix(limit) {
            try Task.checkCancellation()
            guard seen.insert(record[0]).inserted else { throw WorkspaceGitError.repositoryChanged }
            graph.append(GitHistoryEntry(
                id: record[0], date: record[1], author: record[2], subject: record[3],
                parents: record[4].split(separator: " ").map(String.init), references: record[5]
            ))
        }
        return graph
    }
}

@MainActor
final class WorkspaceGitHistory: ObservableObject {
    @Published private(set) var graph = GitCommitGraph()
    @Published private(set) var allBranches = true
    @Published private(set) var loading = false
    @Published private(set) var error: Error?
    @Published var selection: String?
    @Published var comparing = false
    @Published var from = ""
    @Published var to = ""
    private var task: Task<Void, Never>?

    func stop() {
        task?.cancel()
        loading = false
    }

    /// The preview keeps its controls disabled until this check completes.
    func restore(_ operations: WorkspaceGitOperations) async {
        do {
            let next = try await operations.restoredHistory(graph, allBranches: allBranches, selection: selection)
            guard !Task.isCancelled else { return }
            graph = next
            if let selection, !next.rows.contains(where: { $0.id == selection }) { self.selection = nil }
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            graph = GitCommitGraph()
            selection = nil
            self.error = error
        }
    }

    func load(_ operations: WorkspaceGitOperations, allBranches: Bool, more: Bool = false) {
        stop()
        if !more {
            graph = GitCommitGraph()
            selection = nil
        }
        self.allBranches = allBranches
        loading = true
        error = nil
        task = Task { [weak self, graph] in
            do {
                let next = try await operations.historyPage(allBranches: allBranches, after: graph)
                guard !Task.isCancelled else { return }
                self?.graph = next
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error
            }
            self?.loading = false
        }
    }

    func move(_ offset: Int) {
        let rows = graph.rows
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selection } ?? (offset > 0 ? -1 : rows.count)
        selection = rows[min(rows.count - 1, max(0, index + offset))].id
    }
}
