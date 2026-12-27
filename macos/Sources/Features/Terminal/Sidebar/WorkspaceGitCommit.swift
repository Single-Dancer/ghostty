import Foundation

extension WorkspaceGitOperations {
    // Another process can add files or switch branches while pre-commit or
    // signing is running. Check Git's proposed commit under the ref locks,
    // before the ref moves. Leave other processes' index changes intact.
    func commit(_ message: String) async throws {
        try await withReferenceCheck { hooks in
            try await write(["commit", "--file=-"], input: Data(message.utf8), overrides: [("core.hooksPath", hooks)])
        }
    }

    /// Ordinary commits review the index. Merges review the predicted tree
    /// instead, including when Git fast-forwards without creating a commit.
    func withReferenceCheck(mergeTree: String? = nil, operation: (String) async throws -> Void) async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("ghostty-commit-\(UUID().uuidString)")
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }

        let tree: String
        if let mergeTree {
            tree = mergeTree
        } else {
            tree = try await reviewedTree(in: directory)
        }
        let old = snapshot.head == "(initial)" ? String(repeating: "0", count: tree.count) : snapshot.head
        let ref = snapshot.branch.hasPrefix("HEAD · ") ? "HEAD" : "refs/heads/\(snapshot.branch)"
        try "\(old) \(tree) \(ref)\n".write(to: directory.appendingPathComponent("expected"), atomically: true, encoding: .utf8)
        try await installCommitCheck(in: directory, merging: mergeTree != nil)
        do {
            try await operation(directory.path)
        } catch {
            if files.fileExists(atPath: directory.appendingPathComponent("changed").path) {
                if mergeTree != nil { throw WorkspaceGitError.repositoryChanged }
                throw GitChangeReadError.indexChanged
            }
            throw error
        }
    }

    private func reviewedTree(in directory: URL) async throws -> String {
        // Both status and write-tree must read the same copy. Git replaces the
        // real index atomically and never sees this copy as its lock.
        let index = directory.appendingPathComponent("index")
        let source = identity.gitDirectory.appendingPathComponent("index")
        guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw GitChangeReadError.indexChanged
        }
        try FileManager.default.copyItem(at: source, to: index)
        let copy = try await WorkspaceGitChanges.status(in: snapshot.root, settings: snapshot.settings, index: index)
        try checkSnapshot(copy)
        let data = try await WorkspaceGit.preview(
            in: snapshot.root, WorkspaceGit.previewCheckout + ["write-tree"], maxBytes: 128, index: index
        )
        guard data.last == 10, let tree = String(data: data.dropLast(), encoding: .utf8),
              [40, 64].contains(tree.count), tree.allSatisfy(\.isHexDigit) else {
            throw WorkspaceGitError.gitMessage("Cannot read Git output.")
        }
        return tree
    }

    // Use a per-command hook directory, never edit repository config or hooks.
    // Keep hooks that source files relative to $0 next to their original files.
    private func installCommitCheck(in directory: URL, merging: Bool) async throws {
        let command = writeCommand(["rev-parse", "--path-format=absolute", "--git-path", "hooks"])
        let path = try await Self.writer.read(command, maxBytes: 8192)
        guard path.last == 10, let hooks = String(data: path.dropLast(), encoding: .utf8), hooks.hasPrefix("/") else {
            throw WorkspaceGitError.gitMessage("Cannot read Git output.")
        }
        let files = FileManager.default
        try files.createSymbolicLink(atPath: directory.appendingPathComponent("original").path, withDestinationPath: hooks)
        var names = ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "post-index-change", "reference-transaction"]
        if merging { names += ["pre-merge-commit", "post-merge"] }
        for name in names {
            guard name == "reference-transaction" || files.isExecutableFile(atPath: hooks + "/" + name) else { continue }
            let script = directory.appendingPathComponent(name)
            try Self.commitHook.write(to: script, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            guard files.isExecutableFile(atPath: script.path) else { throw POSIXError(.EACCES) }
        }
    }

    // Git's "prepared" phase can still abort atomically. Two branches may
    // share the same HEAD object ID, so check the branch and tree as well.
    private static let commitHook = #"""
    #!/bin/sh
    set -e
    dir=${0%/*}
    name=${0##*/}
    unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1
    reject() {
        : > "$dir/changed"
        exit 1
    }
    if [ "$name" = reference-transaction ] && [ "$1" = prepared ]; then
        IFS=' ' read -r base tree branch < "$dir/expected" || reject
        cat > "$dir/updates.$$"
        while IFS=' ' read -r old new ref; do
            case "$ref" in HEAD|refs/*) ;; *) continue ;; esac
            [ "$old" = "$base" ] || reject
            [ "$ref" = "$branch" ] || [ "$ref" = HEAD ] || reject
            current=$(/usr/bin/git symbolic-ref -q HEAD) || { [ "$?" = 1 ] || reject; current=HEAD; }
            [ "$current" = "$branch" ] || reject
            actual=$(/usr/bin/git --no-replace-objects rev-parse --verify "$new^{tree}") || reject
            [ "$actual" = "$tree" ] || reject
        done < "$dir/updates.$$"
        exec < "$dir/updates.$$"
    fi
    if [ -x "$dir/original/$name" ]; then
        exec "$dir/original/$name" "$@"
    fi
    """#
}
