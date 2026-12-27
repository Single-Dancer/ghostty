import Darwin
import Foundation

/// Keep merge-tree's blobs, conflict markers and synthetic parents out of the
/// user's object store. A bare scratch repository also excludes local merge drivers.
struct WorkspaceIntegrationPreview {
    struct Step: Sendable {
        let source: GitChangeSnapshot
        let tree: String
        let additions: Data

        // A non-fast-forward merge can overwrite ignored files despite
        // --no-overwrite-ignore. Check only paths the merge would introduce.
        // Refuse existing directories and symlink ancestors without traversing
        // them, including case aliases on case-insensitive filesystems.
        func checkDestinations(in directory: URL) throws {
            guard !additions.isEmpty else { return }
            let root = try WorkspaceFilesRoot(directory).openItem("")
            defer { close(root) }
            for bytes in additions.split(separator: 0) {
                try Task.checkCancellation()
                let parts = bytes.split(separator: 47, omittingEmptySubsequences: false)
                guard parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }),
                      let path = WorkspaceGitChanges.text(bytes) else { throw WorkspaceGitError.invalidWorktree }
                var info = stat()
                guard fstatat(root, path, &info, AT_SYMLINK_NOFOLLOW_ANY) < 0, errno == ENOENT else {
                    throw WorkspaceGitError.gitMessage("Check the existing file or directory at \(path) before merging.")
                }
            }
        }
    }

    let steps: [Step]
    let conflicts: [String]

    static func predict(
        target: GitChangeSnapshot, identity: WorkspaceCheckoutIdentity, sources: [GitChangeSnapshot],
        checkout: WorkspaceIntegrationCheckout? = nil
    ) async throws -> Self {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: scratch) }
        let format = target.head.utf8.count == 64 ? "sha256" : "sha1"
        _ = try await WorkspaceGit.preview(
            in: scratch, ["init", "--bare", "--quiet", "--template=", "--object-format=\(format)"], maxBytes: 128
        )
        let objects = identity.commonDirectory.appendingPathComponent("objects").path
        guard !objects.contains(where: \.isNewline) else { throw WorkspaceGitError.invalidWorktree }
        try (objects + "\n").write(to: scratch.appendingPathComponent("objects/info/alternates"), atomically: true, encoding: .utf8)

        var previous = target.head
        var steps = [Step]()
        for source in sources {
            try Task.checkCancellation()
            let ancestor = try await WorkspaceGit.read(in: scratch, "merge-base", previous, source.head)
            if ancestor == source.head { continue }
            let result = try await forecast(in: scratch, previous: previous, source: source.head)
            if !result.paths.isEmpty { return Self(steps: steps, conflicts: result.paths) }
            // Read the new paths while synthetic trees are still available.
            // Disabling rename detection also protects rename destinations.
            let additions = try await WorkspaceGit.preview(
                in: scratch, ["diff-tree", "--no-commit-id", "--no-renames", "--diff-filter=A",
                              "-r", "-z", "--name-only", previous, result.tree, "--"], maxBytes: 4 * 1_024 * 1_024
            )
            let step = Step(source: source, tree: result.tree, additions: additions)
            try step.checkDestinations(in: target.root)
            steps.append(step)

            if ancestor == previous {
                previous = source.head
            } else {
                // Use both parents so the next task is compared with all
                // earlier merges, even when three branches share a base.
                previous = try await WorkspaceGit.read(
                    in: scratch, "-c", "user.name=Preview", "-c", "user.email=preview@example.invalid",
                    "commit-tree", result.tree, "-p", previous, "-p", source.head, "-m", "Preview"
                )
            }
        }
        if let checkout, let tree = steps.last?.tree {
            try await checkout.copy(tree: tree, format: format, from: scratch)
        }
        return Self(steps: steps, conflicts: [])
    }

    private static func forecast(
        in scratch: URL, previous: String, source: String
    ) async throws -> (tree: String, paths: [String]) {
        // --stdin reports the merge status in its NUL-delimited stdout. A
        // conflict is data to display, distinct from a failed Git invocation.
        let input = try WorkspaceGitOperations.inputHandle(Data("\(previous) \(source)\n".utf8))
        defer { input.closeFile() }
        let output = try await WorkspaceGit.preview(
            in: scratch, ["--attr-source=\(previous)", "merge-tree", "--write-tree", "--stdin", "-z", "--name-only", "--no-messages"],
            maxBytes: 4 * 1_024 * 1_024, input: input
        )
        let fields = output.split(separator: 0)
        guard fields.count >= 2, let tree = String(bytes: fields[1], encoding: .utf8),
              tree.utf8.count == previous.utf8.count, GitRevisionComparison.isCommitID(tree) else {
            throw WorkspaceGitError.gitMessage("Cannot read Git output.")
        }
        if fields[0].elementsEqual("1".utf8), fields.count == 2 { return (tree, []) }
        guard fields[0].elementsEqual("0".utf8) else { throw WorkspaceGitError.gitMessage("Cannot read Git output.") }
        let paths = fields.dropFirst(2).map { String(bytes: $0, encoding: .utf8) ?? localized("Cannot parse Git status or filenames.") }
        return (tree, paths.isEmpty ? [localized("Conflicts")] : paths)
    }
}
