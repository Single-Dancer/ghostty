import Foundation

/// Recorded once per terminal. No diff, command, or conversation is retained.
struct WorkspaceReviewBase: Sendable {
    let root: URL
    let identity: WorkspaceCheckoutIdentity
    let commit: String?
    let capturedAtLaunch: Bool

    static func capture(in directory: URL, atLaunch: Bool = true) async throws -> Self {
        let root = try await WorkspaceGitChanges.root(in: directory)
        let identity = try WorkspaceCheckoutIdentity(root)
        let commit = atLaunch ? try await head(in: root) : nil
        guard try WorkspaceCheckoutIdentity(root) == identity else { throw WorkspaceGitError.invalidWorktree }
        return Self(root: root, identity: identity, commit: commit, capturedAtLaunch: atLaunch)
    }

    static func head(in root: URL) async throws -> String? {
        let data = try await WorkspaceGit.preview(
            in: root, WorkspaceGit.previewCheckout + ["rev-parse", "--revs-only", "HEAD"], maxBytes: 128
        )
        guard !data.isEmpty else { return nil } // Unborn branch.
        guard let id = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines),
              [40, 64].contains(id.utf8.count), GitRevisionComparison.isCommitID(id) else {
            throw WorkspaceGitError.invalidWorktree
        }
        return id
    }
}

struct WorkspaceReviewRequest {
    let base: WorkspaceReviewBase
    let comparison: GitRevisionComparison?
    var showComments = false
}

struct WorkspaceChangeCount: Equatable, Sendable {
    var added = 0
    var removed = 0
    var binary = 0
    var paths: [String] = []

    static func parse(_ data: Data) throws -> Self {
        var result = Self()
        var records = data.split(separator: 0, omittingEmptySubsequences: true).makeIterator()
        while let record = records.next() {
            try Task.checkCancellation()
            let fields = record.split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, let plus = String(data: fields[0], encoding: .utf8),
                  let minus = String(data: fields[1], encoding: .utf8) else {
                throw WorkspaceGitError.gitMessage("Cannot read Git output.")
            }
            // With -z a rename has an empty path followed by old and new names.
            // Count the destination once, matching the Git review file list.
            var name = fields[2]
            if name.isEmpty {
                guard records.next() != nil, let destination = records.next() else {
                    throw WorkspaceGitError.gitMessage("Cannot read Git output.")
                }
                name = destination
            }
            guard let path = WorkspaceGitChanges.text(name) else {
                throw WorkspaceGitError.gitMessage("Cannot parse Git status or filenames.")
            }
            if plus == "-", minus == "-" {
                result.binary += 1
            } else if let added = Int32(plus), let removed = Int32(minus), added >= 0, removed >= 0 {
                result.added += Int(added)
                result.removed += Int(removed)
            } else {
                throw WorkspaceGitError.gitMessage("Cannot read Git output.")
            }
            result.paths.append(path)
        }
        return result
    }
}

/// Committed and local counts have different endpoints. Never add them together:
/// the same file or line can change in both ranges, or in another terminal.
struct WorkspaceAgentReview: Sendable {
    let base: WorkspaceReviewBase
    let version: WorkspaceAcceptanceVersion
    let head: String?
    let branch: String
    let working: WorkspaceChangeCount
    let untracked: [String]
    let committed: WorkspaceChangeCount?
    let commits: [GitHistoryEntry]
    let diverged: Bool

    var localLabel: String { head == nil ? localized("Staged") : localized("Working Tree") }

    var historyNotice: String? {
        if !base.capturedAtLaunch {
            return localized("The launch revision is unknown. Only local changes are shown.")
        }
        return diverged ? localized("History changed since launch. Only local changes are shown.") : nil
    }

    var comparison: GitRevisionComparison? {
        guard let start = base.commit, let head, start != head, !diverged else { return nil }
        return .range(from: start, to: head)
    }

    static func read(from base: WorkspaceReviewBase) async throws -> Self {
        let root = base.root
        guard try WorkspaceCheckoutIdentity(root) == base.identity else { throw WorkspaceGitError.invalidWorktree }
        let snapshot = try await WorkspaceGitChanges.snapshot(in: root)
        guard snapshot.root.path == root.path else { throw WorkspaceGitError.invalidWorktree }
        let version = try await WorkspaceAcceptanceVersion(snapshot: snapshot, identity: base.identity)
        let head = snapshot.head == "(initial)" ? nil : snapshot.head
        if let head, !GitRevisionComparison.isCommitID(head) { throw WorkspaceGitError.invalidWorktree }
        let settings = try await snapshot.settings + WorkspaceGitChanges.disabledFilters(in: root)
        func count(_ endpoints: [String]) async throws -> WorkspaceChangeCount {
            let data = try await WorkspaceGit.preview(
                in: root, WorkspaceGit.previewCheckout + [
                    "diff", "--numstat", "--find-renames", "--no-ext-diff", "--no-textconv",
                    "--ignore-submodules=dirty", "-z",
                ] + endpoints + ["--"], maxBytes: 4 * 1_024 * 1_024, overrides: settings
            )
            return try WorkspaceChangeCount.parse(data)
        }
        // Untracked content stays unread until a file is explicitly selected in Git.
        var working = try await count(head.map { [$0] } ?? ["--cached"])
        let tracked = snapshot.files.filter { head == nil ? $0.group == .staged : $0.group != .untracked }.map(\.path)
        var counted = Set(working.paths.map { Data($0.utf8) })
        for path in tracked where counted.insert(Data(path.utf8)).inserted { working.paths.append(path) }
        let untracked = snapshot.files.filter { $0.group == .untracked }.map(\.path)
        var committed: WorkspaceChangeCount?
        var commits: [GitHistoryEntry] = []
        let operations = WorkspaceGitOperations(snapshot: snapshot, identity: base.identity)
        var diverged = false
        if let start = base.commit, let head, start != head {
            let missing = try await WorkspaceGit.preview(
                in: root, WorkspaceGit.previewCheckout + ["rev-list", "-1", "\(head)..\(start)", "--"], maxBytes: 128
            )
            diverged = !missing.isEmpty
            if !diverged {
                committed = try await count([start, head])
                commits = try await operations.history(since: start)
            }
        } else if base.capturedAtLaunch, base.commit == nil, head != nil {
            commits = try await operations.history()
        }
        guard try await WorkspaceReviewBase.head(in: root) == head,
              try WorkspaceCheckoutIdentity(root) == base.identity else { throw WorkspaceGitError.repositoryChanged }
        return Self(base: base, version: version, head: head, branch: snapshot.branch, working: working, untracked: untracked,
                    committed: committed, commits: commits, diverged: diverged)
    }
}
