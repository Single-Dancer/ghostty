import Foundation

/// Sources are linked checkouts, never arbitrary branches typed into a text field.
struct WorkspaceIntegration {
    struct Source {
        let tree: WorkspaceWorktree
        let snapshot: GitChangeSnapshot
    }

    // A refresh or a different selection requires a new check, even if
    // the resulting files happen to be identical.
    let id = UUID()
    let target: GitChangeSnapshot
    let identity: WorkspaceCheckoutIdentity
    let sources: [Source]
    let preview: WorkspaceIntegrationPreview

    var canMerge: Bool { preview.conflicts.isEmpty && !preview.steps.isEmpty }

    @MainActor private static var active = Set<URL>()

    static func prepare(in directory: URL, trees: [WorkspaceWorktree]) async throws -> Self {
        guard !trees.isEmpty else { throw WorkspaceGitError.invalidWorktree }
        let identity = try WorkspaceCheckoutIdentity(directory)
        let target = try await cleanSnapshot(in: directory)
        var sources = [Source]()
        var seen = Set<URL>()
        for tree in trees {
            try await tree.validateGit(for: directory)
            guard seen.insert(tree.directory).inserted else { continue }
            let snapshot = try await cleanSnapshot(in: tree.directory)
            sources.append(Source(tree: tree, snapshot: snapshot))
        }
        guard try WorkspaceCheckoutIdentity(directory) == identity else { throw WorkspaceGitError.repositoryChanged }
        let preview = try await WorkspaceIntegrationPreview.predict(
            target: target, identity: identity, sources: sources.map(\.snapshot)
        )
        return Self(target: target, identity: identity, sources: sources, preview: preview)
    }

    private static func cleanSnapshot(in directory: URL) async throws -> GitChangeSnapshot {
        guard let checkout = try await WorkspaceRepository.inspect(directory), !checkout.branch.isEmpty else {
            throw WorkspaceGitError.gitMessage("Switch to a local branch before merging.")
        }
        let snapshot = try await WorkspaceGitChanges.snapshot(in: directory)
        guard snapshot.root.path == directory.path, checkout.branch.utf8.elementsEqual(snapshot.branch.utf8),
              checkout.commit == snapshot.head else { throw WorkspaceGitError.repositoryChanged }
        try await requireClean(snapshot)
        try await checkIndex(in: directory)
        return snapshot
    }

    // Status may omit local edits to hidden entries. Even an unsuccessful
    // non-fast-forward merge can reset them during Git's error recovery.
    static func checkIndex(in directory: URL) async throws {
        let index = try await WorkspaceGit.preview(
            in: directory, WorkspaceGit.previewCheckout + ["ls-files", "--cached", "-v", "-z"],
            maxBytes: 16 * 1_024 * 1_024
        )
        guard WorkspaceGitOperations.hasOnlyVisibleIndexEntries(index) else {
            throw WorkspaceGitError.gitMessage("Check files marked assume-unchanged or skip-worktree in \(directory.path) before merging.")
        }
    }

    private static func requireClean(_ snapshot: GitChangeSnapshot) async throws {
        let directory = snapshot.root
        let git = try WorkspaceCheckoutIdentity(directory).gitDirectory
        let ongoing = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer"]
        guard !ongoing.contains(where: { FileManager.default.fileExists(atPath: git.appendingPathComponent($0).path) }) else {
            throw WorkspaceGitError.gitMessage("Finish the current Git operation in \(directory.path) first.")
        }
        // The regular preview intentionally omits dirty submodules. Don't
        // silently classify their edits as committed task results here.
        let overrides = try await snapshot.settings + WorkspaceGitChanges.disabledFilters(in: directory)
        let changes = try await WorkspaceGit.preview(
            in: directory, WorkspaceGit.previewCheckout + [
                "status", "--porcelain", "-z", "--untracked-files=normal", "--ignore-submodules=none",
            ], maxBytes: 4 * 1_024 * 1_024, overrides: overrides
        )
        guard snapshot.files.isEmpty, changes.isEmpty else {
            throw WorkspaceGitError.gitMessage("Commit or set aside changes in \(directory.path) before merging.")
        }
    }

    private func validate(_ source: Source) async throws {
        try await source.tree.validateGit(for: target.root)
        let current = try await Self.cleanSnapshot(in: source.tree.directory)
        guard source.snapshot.head == current.head, source.snapshot.branch.utf8.elementsEqual(current.branch.utf8) else {
            throw WorkspaceGitError.repositoryChanged
        }
        try source.tree.validate(for: target.root)
    }

    func validatePreview() async throws {
        guard canMerge else { throw WorkspaceGitError.repositoryChanged }
        for source in sources { try await validate(source) }
        let operations = WorkspaceGitOperations(snapshot: target, identity: identity)
        try await Self.requireClean(operations.validate())
        try await Self.checkIndex(in: target.root)
        for step in preview.steps { try step.checkDestinations(in: target.root) }
    }

    /// Recheck all sources before the first write, then repeat the relevant
    /// checks at each step. Never rewind a successful merge after a later error.
    @MainActor
    func merge(confirm: () throws -> Void) async throws {
        guard canMerge, Self.active.insert(target.root).inserted else {
            throw WorkspaceGitError.repositoryChanged
        }
        defer { Self.active.remove(target.root) }
        try confirm()
        for source in sources { try await validate(source) }
        var current = target
        for step in preview.steps {
            guard let source = sources.first(where: { $0.snapshot.root == step.source.root }) else {
                throw WorkspaceGitError.repositoryChanged
            }
            if current.head != target.head { try await validate(source) }
            let operations = WorkspaceGitOperations(snapshot: current, identity: identity)
            try await Self.requireClean(operations.validate())
            try Task.checkCancellation()
            try confirm()
            try await Self.write(step, using: operations)
            current = try await verifyMerge(step, after: current)
        }
    }

    private static func write(_ step: WorkspaceIntegrationPreview.Step, using operations: WorkspaceGitOperations) async throws {
        let current = operations.snapshot
        try await operations.withReferenceCheck(mergeTree: step.tree) { hooks in
            try await checkIndex(in: current.root)
            try step.checkDestinations(in: current.root)
            let head = try await WorkspaceGit.read(
                in: current.root, "--no-replace-objects", "rev-parse", "HEAD", "--symbolic-full-name", "HEAD"
            )
            guard head.utf8.elementsEqual("\(current.head)\nrefs/heads/\(current.branch)".utf8) else {
                throw WorkspaceGitError.repositoryChanged
            }
            try Task.checkCancellation()
            // Git appends explicit strategies to branch.mergeOptions, so
            // an earlier configured 'ours' can discard all task changes.
            try await operations.write([
                "merge", "--ff", "--commit", "--no-squash", "--no-autostash", "--no-overwrite-ignore",
                "--no-edit", "--strategy=ort", "-m", "Merge branch '\(step.source.branch)'", "--", step.source.head,
            ], overrides: [("core.hooksPath", hooks), ("branch.\(current.branch).mergeOptions", "")])
        }
    }

    private func verifyMerge(
        _ step: WorkspaceIntegrationPreview.Step, after previous: GitChangeSnapshot
    ) async throws -> GitChangeSnapshot {
        guard try WorkspaceCheckoutIdentity(target.root) == identity else { throw WorkspaceGitError.repositoryChanged }
        let next = try await Self.cleanSnapshot(in: target.root)
        let tree = try await WorkspaceGit.read(
            in: target.root, "--no-replace-objects", "rev-parse", "--verify", "\(next.head)^{tree}"
        )
        guard next.branch.utf8.elementsEqual(target.branch.utf8), tree == step.tree else {
            throw WorkspaceGitError.repositoryChanged
        }
        if next.head != step.source.head {
            let parents = try await WorkspaceGit.read(
                in: target.root, "--no-replace-objects", "rev-list", "--parents", "-n1", next.head, "--"
            )
            guard parents == "\(next.head) \(previous.head) \(step.source.head)" else {
                throw WorkspaceGitError.repositoryChanged
            }
        }
        return next
    }
}
