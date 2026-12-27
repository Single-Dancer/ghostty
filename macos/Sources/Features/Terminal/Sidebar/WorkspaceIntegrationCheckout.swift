import Foundation

/// A disposable repository with its own objects and index. Never expose the
/// preview's alternates file, the user's remotes or their hooks to a command.
struct WorkspaceIntegrationCheckout {
    let root: WorkspaceFilesRoot
    private let tree: String

    static func withPreview(
        _ plan: WorkspaceIntegration,
        perform: @MainActor (WorkspaceIntegrationCheckout) async throws -> Void
    ) async throws {
        guard plan.canMerge, let tree = plan.preview.steps.last?.tree else { throw WorkspaceGitError.repositoryChanged }
        let files = FileManager.default
        let directory = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ghostty-check-\(UUID())", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let checkout = try Self(root: WorkspaceFilesRoot(directory), tree: tree)
        do {
            // predict() discards synthetic commits after returning. Reconstruct
            // them from the reviewed object IDs, never from moving branch names.
            let replay = try await WorkspaceIntegrationPreview.predict(
                target: plan.target, identity: plan.identity, sources: plan.sources.map(\.snapshot), checkout: checkout
            )
            guard replay.conflicts.isEmpty, replay.steps.map(\.tree) == plan.preview.steps.map(\.tree) else {
                throw WorkspaceGitError.repositoryChanged
            }
            try Task.checkCancellation()
            try await perform(checkout)
        } catch {
            try checkout.remove()
            throw error
        }
        try checkout.remove()
    }

    func copy(tree: String, format: String, from scratch: URL) async throws {
        guard self.tree == tree, root.isCurrent else { throw WorkspaceGitError.repositoryChanged }
        let directory = root.directory
        _ = try await WorkspaceGit.preview(
            in: directory, ["init", "--quiet", "--template=", "--object-format=\(format)"], maxBytes: 128
        )
        // Pack only the final tree and its contents, not the project's history.
        // In particular, a local clone could hard-link the original objects.
        let input = try WorkspaceGitOperations.inputHandle(Data("\(tree)\n".utf8))
        defer { input.closeFile() }
        let pack = directory.appendingPathComponent(".git/objects/pack/pack")
        _ = try await WorkspaceGit.preview(
            in: scratch, ["pack-objects", "--revs", "--quiet", "--window=0", pack.path], maxBytes: 128, input: input
        )
        let head = try await WorkspaceGit.read(
            in: directory, "-c", "user.name=Preview", "-c", "user.email=preview@example.invalid",
            "commit-tree", tree, "-m", "Preview"
        )
        guard GitRevisionComparison.isCommitID(head) else { throw WorkspaceGitError.repositoryChanged }
        _ = try await WorkspaceGit.preview(
            in: directory, ["checkout", "--quiet", "--detach", head, "--"], maxBytes: 128
        )
    }

    // A build may produce untracked artifacts used by a later test. A
    // different tracked tree cannot count as evidence for the preview.
    func validate() async throws {
        let directory = root.directory
        guard root.isCurrent, try WorkspaceCheckoutIdentity(directory).commonDirectory.path == directory.appendingPathComponent(".git").path else {
            throw WorkspaceGitError.repositoryChanged
        }
        try await WorkspaceIntegration.checkIndex(in: directory)
        let head = try await WorkspaceGit.preview(
            in: directory, WorkspaceGit.previewCheckout + ["rev-parse", "HEAD^{tree}"], maxBytes: 128
        )
        let filters = try await WorkspaceGitChanges.disabledFilters(in: directory)
        let changes = try await WorkspaceGit.preview(
            in: directory, WorkspaceGit.previewCheckout + ["status", "--porcelain", "-z", "--untracked-files=no", "--ignore-submodules=none"],
            maxBytes: 4 * 1_024 * 1_024, overrides: filters
        )
        guard head.elementsEqual("\(tree)\n".utf8), changes.isEmpty else {
            throw WorkspaceGitError.gitMessage("The check changed tracked files in the temporary repository.")
        }
    }

    private func remove() throws {
        guard root.isCurrent else { throw WorkspaceLaunchError.directoryChanged }
        try FileManager.default.removeItem(at: root.directory)
    }
}
