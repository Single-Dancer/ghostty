import AppKit

struct GitHistoryEntry: Identifiable, Sendable {
    let id: String
    let date: String
    let author: String
    let subject: String
}

struct GitLocalBranch: Identifiable, Equatable, Sendable {
    let id: String
    let commit: String
    let checkout: String
    let remote: String
    let remoteRef: String
    let upstream: String

    var canSync: Bool {
        !remote.isEmpty && remote != "." && !remote.hasPrefix("-") &&
            remoteRef.hasPrefix("refs/heads/") && upstream.hasPrefix("refs/remotes/")
    }
}

extension WorkspaceGitOperations {
    func history(since base: String? = nil) async throws -> [GitHistoryEntry] {
        guard snapshot.head != "(initial)" else { return [] }
        if let base, ![40, 64].contains(base.utf8.count) || !GitRevisionComparison.isCommitID(base) {
            throw WorkspaceGitError.invalidWorktree
        }
        let range = base.map { "\($0)..\(snapshot.head)" } ?? snapshot.head
        let entries = try await fields([
            "-c", "log.showSignature=false", "log", "-100", "-z", "--no-notes", "--no-decorate",
            "--encoding=UTF-8", "--format=%H%x00%as%x00%an%x00%s", range, "--",
        ], count: 4)
        return entries.map { GitHistoryEntry(id: $0[0], date: $0[1], author: $0[2], subject: $0[3]) }
    }

    func branches() async throws -> [GitLocalBranch] {
        let entries = try await fields([
            "for-each-ref", "--sort=-committerdate",
            "--format=%(refname:lstrip=2)%00%(objectname)%00%(worktreepath)%00%(upstream:remotename)%00%(upstream:remoteref)%00%(upstream)%00",
            "refs/heads/",
        ], count: 6)
        return entries.map { fields in
            let path = fields[2].isEmpty ? "" : URL(fileURLWithPath: fields[2]).resolvingSymlinksInPath().path
            return GitLocalBranch(id: fields[0], commit: fields[1], checkout: path,
                                  remote: fields[3], remoteRef: fields[4], upstream: fields[5])
        }
    }

    func trackingBranches() async throws -> [String] {
        let entries = try await fields([
            "for-each-ref", "--sort=-committerdate", "--format=%(refname:lstrip=2)%00%(symref)%00", "refs/remotes/",
        ], count: 2)
        // origin/HEAD and similar aliases duplicate the underlying branch.
        return entries.compactMap { $0[1].isEmpty ? $0[0] : nil }
    }

    private func fields(_ arguments: [String], count: Int) async throws -> [[String]] {
        guard try WorkspaceCheckoutIdentity(snapshot.root) == identity else { throw WorkspaceGitError.invalidWorktree }
        let data = try await WorkspaceGit.preview(
            in: snapshot.root, WorkspaceGit.previewCheckout + arguments, maxBytes: 2 * 1_024 * 1_024
        )
        guard !data.isEmpty else { return [] }
        var values = data.split(separator: 0, omittingEmptySubsequences: false)
        // for-each-ref adds a newline after each record. It can also occur
        // inside a checkout path so remove it only at record boundaries.
        values.removeLast()
        guard values.count.isMultiple(of: count) else { throw WorkspaceGitError.gitMessage("Cannot read Git output.") }
        return try stride(from: 0, to: values.count, by: count).map { start in
            try (start..<(start + count)).map { index in
                var bytes = values[index]
                if index == start, bytes.first == 10 { bytes = bytes.dropFirst() }
                guard let text = String(data: bytes, encoding: .utf8) else {
                    throw WorkspaceGitError.gitMessage("Cannot read Git output.")
                }
                return text
            }
        }
    }

    func upstreamBranch(_ current: GitChangeSnapshot) async throws -> GitLocalBranch {
        guard let branch = try await branches().first(where: { $0.id.utf8.elementsEqual(current.branch.utf8) }),
              branch.canSync, branch.commit == current.head, branch.checkout == current.root.path,
              let upstream = current.upstream,
              branch.upstream.utf8.elementsEqual("refs/remotes/\(upstream)".utf8) else {
            throw WorkspaceGitError.gitMessage("Set a remote upstream for this branch in the terminal first.")
        }
        return branch
    }

    func pull(current: GitChangeSnapshot) async throws {
        let branch = try await upstreamBranch(current)
        try requireClean(current)
        do {
            try await write(["fetch", "--no-tags", "--no-prune", "--no-recurse-submodules", "--refmap=", "--",
                             branch.remote, "\(branch.remoteRef):\(branch.upstream)"])
        } catch WorkspaceGitError.git {
            throw WorkspaceGitError.gitMessage("Pull failed. Check the remote branch and credentials in the terminal before retrying.")
        }
        // A network fetch may outlive a checkout or a change of branch.
        try requireClean(try await validate())
        let commit = try await WorkspaceGit.read(in: current.root, "rev-parse", "--verify", "\(branch.upstream)^{commit}")
        try await fastForward(to: commit)
    }

    func merge(_ branch: GitLocalBranch, current: GitChangeSnapshot) async throws {
        try requireClean(current)
        guard branch.id != current.branch, try await branches().contains(branch) else {
            throw WorkspaceGitError.repositoryChanged
        }
        try await fastForward(to: branch.commit)
    }

    private func fastForward(to commit: String) async throws {
        // A configured --squash can otherwise stage the changes without moving HEAD.
        try await write(["merge", "--ff-only", "--no-squash", "--no-autostash", "--no-overwrite-ignore", "--", commit])
        // An already up-to-date branch can legitimately be ahead of the target.
        guard try WorkspaceCheckoutIdentity(snapshot.root) == identity,
              try await WorkspaceGit.read(in: snapshot.root, "--no-replace-objects", "merge-base", "HEAD", commit) == commit else {
            throw WorkspaceGitError.repositoryChanged
        }
    }

    private func requireClean(_ current: GitChangeSnapshot) throws {
        guard current.files.isEmpty else {
            throw WorkspaceGitError.gitMessage("Commit or set aside your changes before updating this branch.")
        }
    }

    func remove(_ branch: GitLocalBranch) async throws {
        let directory = URL(fileURLWithPath: branch.checkout, isDirectory: true)
        guard !branch.checkout.isEmpty, branch.checkout != snapshot.root.path, branch.id != snapshot.branch,
              try await branches().contains(branch) else { throw WorkspaceGitError.invalidWorktree }
        let tree = try WorkspaceCheckoutIdentity(directory)
        guard tree.gitDirectory.path != tree.commonDirectory.path,
              tree.commonDirectory.path == identity.commonDirectory.path else {
            throw WorkspaceGitError.invalidWorktree
        }
        // Git can still associate a branch with a detached checkout during
        // a rebase. Never remove a different tip from the one being reviewed.
        guard let checkout = try await WorkspaceRepository.inspect(directory),
              checkout.branch == branch.id, checkout.commit == branch.commit else {
            throw WorkspaceGitError.repositoryChanged
        }
        let base = try await WorkspaceGit.read(in: snapshot.root, "merge-base", branch.commit, snapshot.head)
        guard base == branch.commit else {
            throw WorkspaceGitError.gitMessage("Merge this branch into the current branch before removing its worktree.")
        }
        // Both status and worktree remove can overlook files hidden by
        // assume-unchanged or skip-worktree. Never clear the user's flags.
        let overrides = try await WorkspaceGitChanges.disabledFilters(in: directory)
        let index = try await WorkspaceGit.preview(
            in: directory, WorkspaceGit.previewCheckout + ["ls-files", "--cached", "-v", "-z"],
            maxBytes: 16 * 1_024 * 1_024, overrides: overrides
        )
        guard Self.hasOnlyVisibleIndexEntries(index) else {
            throw WorkspaceGitError.gitMessage("Check files marked assume-unchanged or skip-worktree in this worktree before removing it.")
        }
        // Git permits removal of ignored files. Also reject build output and
        // private files such as .env, even if ordinary status is clean.
        let contents = try await WorkspaceGit.preview(
            in: directory, WorkspaceGit.previewCheckout + [
                "status", "--porcelain", "-z", "--untracked-files=all", "--ignored", "--ignore-submodules=none",
            ], maxBytes: 4 * 1_024 * 1_024, overrides: overrides
        )
        guard contents.isEmpty, !(await Self.inUse(directory)) else {
            throw WorkspaceGitError.gitMessage("Close sessions in this worktree and check for changes, untracked or ignored files.")
        }
        guard try await branches().contains(branch), try WorkspaceCheckoutIdentity(directory) == tree else {
            throw WorkspaceGitError.repositoryChanged
        }
        try await write(["worktree", "remove", "--", directory.path])
    }

    // With -v, normal cached entries start with "H ". Split by NUL at
    // the byte level because filenames may contain newlines or invalid UTF-8.
    static func hasOnlyVisibleIndexEntries(_ entries: Data) -> Bool {
        var remaining = entries[...]
        while !remaining.isEmpty {
            guard remaining.starts(with: "H ".utf8), let end = remaining.firstIndex(of: 0),
                  end - remaining.startIndex > 2 else { return false }
            remaining = remaining[(end + 1)...]
        }
        return true
    }

    private static func inUse(_ directory: URL) async -> Bool {
        let components = directory.pathComponents
        let paths = await sessionDirectories()
        return paths.contains { path in
            let url = URL(fileURLWithPath: path, isDirectory: true)
            return url.standardizedFileURL.pathComponents.starts(with: components)
                || url.resolvingSymlinksInPath().pathComponents.starts(with: components)
        }
    }

    // Resolve aliases off the main actor, including for hidden Quick Terminals.
    @MainActor private static func sessionDirectories() -> Set<String> {
        var paths = Set<String>()
        for window in NSApp.windows {
            guard let owner = window.windowController as? BaseTerminalController else { continue }
            for surface in owner.surfaceTree {
                if let path = surface.workspaceCheckout?.worktree.directory.path { paths.insert(path) }
                if let pwd = surface.pwd, pwd.hasPrefix("/") { paths.insert(pwd) }
            }
        }
        return paths
    }
}
