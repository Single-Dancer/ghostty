import Foundation

/// Include detached and stale registrations, which for-each-ref cannot enumerate.
struct WorkspaceWorktreeEntry: Identifiable, Sendable {
    let target: WorkspaceGitOperations
    let path: String
    let branch: GitLocalBranch?
    let main: Bool
    let locked: Bool
    let prunable: Bool
    var id: Data { Data(path.utf8) }

    static func parse(_ data: Data, branches: [GitLocalBranch], target: WorkspaceGitOperations) throws -> [Self] {
        let checkouts = Dictionary(grouping: branches.filter { !$0.checkout.isEmpty }) { Data($0.checkout.utf8) }
        var entries = [Self]()
        var seen = Set<Data>()
        var fields = [String]()
        let invalid = WorkspaceGitError.gitMessage("Cannot read Git output.")
        for field in data.split(separator: 0, omittingEmptySubsequences: false) {
            if !field.isEmpty {
                guard let text = String(data: field, encoding: .utf8) else { throw invalid }
                fields.append(text)
                continue
            }
            guard let first = fields.first else { continue }
            guard first.hasPrefix("worktree /") else { throw invalid }
            // Match branches() and WorkspaceCheckoutIdentity. macOS presents
            // /private/var and /var as the same native checkout.
            let raw = String(first.dropFirst("worktree ".count))
            let path = URL(fileURLWithPath: raw, isDirectory: true).resolvingSymlinksInPath().path
            let key = Data(path.utf8)
            guard seen.insert(key).inserted else { throw invalid }
            let branch = checkouts[key]?.first { candidate in
                fields.contains("HEAD \(candidate.commit)") &&
                    fields.contains { $0.utf8.elementsEqual("branch refs/heads/\(candidate.id)".utf8) }
            }
            entries.append(Self(
                target: target, path: path, branch: branch, main: entries.isEmpty,
                locked: fields.contains { $0 == "locked" || $0.hasPrefix("locked ") },
                prunable: fields.contains { $0 == "prunable" || $0.hasPrefix("prunable ") }
            ))
            fields.removeAll(keepingCapacity: true)
        }
        guard fields.isEmpty, !entries.isEmpty else { throw invalid }
        return entries
    }

    struct Status {
        let label: String
        var merged = false
        var removable: WorkspaceCheckoutIdentity?
    }
}

extension WorkspaceGitOperations {
    func worktrees() async throws -> [WorkspaceWorktreeEntry] {
        let branches = try await branches()
        // The parent review intentionally keeps its original snapshot. Share
        // one fresh target across all rows and their removal confirmations.
        let current = try await WorkspaceGitChanges.snapshot(in: snapshot.root)
        let data = try await WorkspaceGit.preview(
            in: snapshot.root, WorkspaceGit.previewCheckout + ["worktree", "list", "--porcelain", "-z"],
            maxBytes: 2 * 1_024 * 1_024
        )
        guard current.root.path == snapshot.root.path, try WorkspaceCheckoutIdentity(snapshot.root) == identity else {
            throw WorkspaceGitError.repositoryChanged
        }
        return try WorkspaceWorktreeEntry.parse(data, branches: branches, target: Self(snapshot: current, identity: identity))
    }

    func inspect(_ entry: WorkspaceWorktreeEntry) async -> WorkspaceWorktreeEntry.Status {
        guard entry.target.identity == identity, entry.target.snapshot.root.path == snapshot.root.path else {
            return .init(label: WorkspaceGitError.repositoryChanged.localizedDescription)
        }
        let snapshot = entry.target.snapshot
        if entry.path == snapshot.root.path { return .init(label: localized("Current Worktree")) }
        if entry.main { return .init(label: localized("Main Worktree")) }
        if entry.locked { return .init(label: localized("Locked")) }
        if entry.prunable { return .init(label: localized("Missing Worktree")) }
        guard let branch = entry.branch else { return .init(label: localized("Detached or changed checkout")) }
        var merged = false
        do {
            let pending = try await WorkspaceGit.preview(
                in: snapshot.root, WorkspaceGit.previewCheckout + ["rev-list", "-1", "\(snapshot.head)..\(branch.commit)", "--"],
                maxBytes: 128
            )
            merged = pending.isEmpty
            if await Self.inUse(URL(fileURLWithPath: entry.path, isDirectory: true)) {
                return .init(label: localized("In Use"), merged: merged)
            }
            guard merged else { return .init(label: localized("Idle · Not merged")) }
            let identity = try await entry.target.removalIdentity(branch)
            return .init(label: localized("Ready to Remove"), merged: true, removable: identity)
        } catch {
            return .init(label: error.localizedDescription, merged: merged)
        }
    }
}
