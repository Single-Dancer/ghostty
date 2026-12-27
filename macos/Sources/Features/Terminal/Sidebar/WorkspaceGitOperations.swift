import Foundation

/// Every operation belongs to the checkout and revision presented to the user.
struct WorkspaceGitOperations: Sendable {
    let snapshot: GitChangeSnapshot
    let identity: WorkspaceCheckoutIdentity
    var reviewedText: (file: GitChangeFile, content: String)?

    enum Action: Sendable {
        case index([GitChangeFile])
        case hunk(GitChangeFile, WorkspaceDiff, Int)
        case commit(String)
        case pull, push(GitPushTarget)
        case merge(GitLocalBranch), remove(GitLocalBranch, expected: WorkspaceCheckoutIdentity? = nil)
    }

    func perform(_ action: Action) async throws {
        let current = try await validate()
        switch action {
        case .index(let files):
            try await changeIndex(files, current: current)
        case .hunk(let file, let diff, let index):
            guard current.files.contains(file) else { throw GitChangeReadError.indexChanged }
            let patch = try diff.patch(for: file, hunk: index)
            // Attributes can change without changing the file or its index entry.
            guard try await file.canApplyHunks(in: current) else {
                throw WorkspaceGitError.gitMessage("Stage the entire file because it uses a Git filter.")
            }
            try await write(["apply", "--cached", "--whitespace=nowarn", "-"], input: patch)
        case .commit(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard current.canCommit, !trimmed.isEmpty, !trimmed.contains("\0") else {
                throw GitChangeReadError.indexChanged
            }
            try await commit(trimmed)
        case .pull: try await pull(current: current)
        case .push(let target): try await push(target, current: current)
        case .merge(let branch):
            try await merge(branch, current: current)
        case .remove(let branch, let expected):
            try await remove(branch, expected: expected)
        }
    }

    func validate() async throws -> GitChangeSnapshot {
        guard snapshot.revisions == nil else { throw GitChangeReadError.indexChanged }
        try checkIdentity()
        try await identity.verifyGit(at: snapshot.root)
        let current = try await WorkspaceGitChanges.snapshot(in: snapshot.root)
        try checkSnapshot(current)
        try checkIdentity()
        return current
    }

    func checkSnapshot(_ current: GitChangeSnapshot) throws {
        guard current.root.path == snapshot.root.path, current.head == snapshot.head,
              current.branch.utf8.elementsEqual(snapshot.branch.utf8),
              current.upstream == snapshot.upstream, current.staged == snapshot.staged else {
            throw GitChangeReadError.indexChanged
        }
    }

    private func checkIdentity() throws {
        guard try WorkspaceCheckoutIdentity(snapshot.root) == identity else {
            throw WorkspaceGitError.invalidWorktree
        }
    }

    private func changeIndex(_ files: [GitChangeFile], current: GitChangeSnapshot) async throws {
        let available = Set(current.files)
        guard let group = files.first?.group, group != .conflict,
              files.allSatisfy({ $0.group == group && available.contains($0) && !$0.path.hasSuffix("/") }) else {
            throw GitChangeReadError.indexChanged
        }
        // A second edit can leave porcelain status and all object IDs unchanged.
        if let reviewedText, files.contains(reviewedText.file) {
            let content = try await WorkspaceGitChanges.content(of: reviewedText.file, in: current, expanded: true)
            guard case .text(_, let working) = content, working.utf8.elementsEqual(reviewedText.content.utf8) else {
                throw GitChangeReadError.indexChanged
            }
        }
        // Pathspecs are literal and NUL-delimited, including both sides of a rename.
        // A copy, unlike a rename, must leave the source's staging alone.
        let names = files.flatMap(\.indexPaths)
        if group == .staged {
            try checkPathOverlap(names, staged: current.staged)
        } else if group == .untracked {
            try await checkReplacements(names, in: current)
        }
        var paths = Data()
        for name in names {
            paths.append(contentsOf: name.utf8)
            paths.append(0)
        }
        // If a tracked file became a directory, never sweep its untracked
        // descendants into the index when staging the original deletion.
        let command = group == .staged ? ["reset", "-q"] : ["add", group == .untracked ? "-A" : "-u"]
        try await write(command + ["--pathspec-from-file=-", "--pathspec-file-nul"], input: paths)
    }

    // Git's --killed list covers both directions of file/directory replacement,
    // including tracked paths hidden from status by index flags.
    private func checkReplacements(_ names: [String], in current: GitChangeSnapshot) async throws {
        let conflicts = try await WorkspaceGit.preview(
            in: current.root, WorkspaceGit.previewCheckout + ["ls-files", "--killed", "--exclude-standard", "-z"],
            maxBytes: 4 * 1_024 * 1_024, overrides: current.settings
        )
        let selected = Set(names.map { Data($0.utf8) })
        if conflicts.split(separator: 0).contains(where: selected.contains) {
            throw WorkspaceGitError.gitMessage("This file would replace other index entries. Stage the deletions first.")
        }
    }

    // A literal Git pathspec still matches descendants. Resetting a file
    // replaced by a directory must not unstage children hidden by a filter.
    private func checkPathOverlap(_ names: [String], staged: [GitChangeFile]) throws {
        // A combining mark can join '/' into a single Swift Character.
        let selected = Set(names.map { Data($0.utf8) })
        let remaining = Set(staged.flatMap(\.indexPaths).map { Data($0.utf8) }).subtracting(selected)
        guard !remaining.isEmpty else { return }
        for path in selected.union(remaining) {
            let other = selected.contains(path) ? remaining : selected
            for separator in path.indices where path[separator] == UInt8(ascii: "/") {
                if other.contains(path[..<separator]) {
                    throw WorkspaceGitError.gitMessage("Unstage the file and its replacement directory together.")
                }
            }
        }
    }

    /// An explicit write honors the user's Git identity, signing, hooks and filters.
    /// Never inherit repository selectors (e.g. GIT_INDEX_FILE) from the parent shell.
    private static func writeEnvironment(_ overrides: [(String, String)]) -> [String: String] {
        let keys = ["HOME", "PATH", "XDG_CONFIG_HOME", "SSH_AUTH_SOCK", "TMPDIR", "LANG", "USER", "LOGNAME"]
        var environment = ProcessInfo.processInfo.environment.filter { keys.contains($0.key) }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_EDITOR"] = "true"
        environment["GIT_NO_LAZY_FETCH"] = "1"
        environment["GIT_ALLOW_PROTOCOL"] = "file:https:ssh"
        WorkspaceGit.apply(overrides, to: &environment)
        return environment
    }

    func write(_ arguments: [String], input: Data? = nil, overrides: [(String, String)] = []) async throws {
        let process = writeCommand(arguments, overrides: overrides)
        let handle = try input.map(Self.inputHandle)
        defer { handle?.closeFile() }
        process.standardInput = handle ?? FileHandle.nullDevice
        try checkIdentity()
        try await Self.writer.write(process)
    }

    func writeCommand(_ arguments: [String], overrides: [(String, String)] = []) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", snapshot.root.path, "--literal-pathspecs", "--no-replace-objects"] +
            WorkspaceGit.previewCheckout + arguments
        process.environment = Self.writeEnvironment(overrides)
        process.standardInput = FileHandle.nullDevice
        return process
    }

    static let writer = WorkspaceGitRunner(limit: 1, timeout: .seconds(10))

    /// An unlinked descriptor avoids command-line disclosure and pipe backpressure
    /// when the child fails before it reads a large patch.
    static func inputHandle(_ bytes: Data) throws -> FileHandle {
        var path = Array((NSTemporaryDirectory() + "ghostty-git-XXXXXX").utf8CString)
        let descriptor = mkstemp(&path)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard unlink(path) == 0 else { throw POSIXError(.EIO) }
        try handle.write(contentsOf: bytes)
        try handle.seek(toOffset: 0)
        return handle
    }
}

private extension GitChangeFile {
    var indexPaths: [String] {
        if status == "R", let oldPath { return [oldPath, path] }
        return [path]
    }
}

extension GitChangeSnapshot {
    var staged: [GitChangeFile] { files.filter { $0.group == .staged } }
    var canCommit: Bool { !staged.isEmpty && !files.contains { $0.group == .conflict } }
}
