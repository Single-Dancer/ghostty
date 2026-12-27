import Foundation

extension GitChangeFile {
    var supportsHunks: Bool {
        (group == .unstaged || group == .staged) && status == "M" &&
            oldMode == newMode && (oldMode == "100644" || oldMode == "100755")
    }

    // A reverse patch only copies canonical bytes from HEAD. For a worktree
    // patch, git apply --cached skips the clean driver that git add would run.
    func canApplyHunks(in snapshot: GitChangeSnapshot) async throws -> Bool {
        guard supportsHunks else { return false }
        guard group == .unstaged else { return true }
        let attributes = try await WorkspaceGit.preview(
            in: snapshot.root, WorkspaceGit.previewCheckout + ["check-attr", "-z", "--all", "--", path],
            maxBytes: 32 * 1_024, overrides: snapshot.settings
        )
        // --all omits unspecified attributes. Named lookups also print
        // "unspecified" for a real driver with that literal name.
        let fields = attributes.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.last?.isEmpty == true, fields.count % 3 == 1 else {
            throw WorkspaceGitError.gitMessage("Cannot parse Git file attributes.")
        }
        return !stride(from: 1, to: fields.count, by: 3).contains { fields[$0].elementsEqual("filter".utf8) }
    }
}

extension WorkspaceDiff {
    /// Git's hunk boundaries can differ from the displayed alignment. Keep the
    /// entire index side as context and replace only the clicked run of lines.
    func patch(for file: GitChangeFile, hunk: Int) throws -> Data {
        guard file.supportsHunks, (0..<hunkCount).contains(hunk),
              let start = rows.firstIndex(where: { $0.hunk == hunk }) else {
            throw GitChangeReadError.indexChanged
        }
        let end = rows[start...].firstIndex { $0.hunk != hunk } ?? rows.endIndex
        let index: KeyPath<WorkspaceDiffRow, WorkspaceDiffLine?> = file.group == .staged ? \.new : \.old
        let replacement: KeyPath<WorkspaceDiffRow, WorkspaceDiffLine?> = file.group == .staged ? \.old : \.new
        let before = rows[..<start].compactMap { $0[keyPath: index] }
        let removed = rows[start..<end].compactMap { $0[keyPath: index] }
        let added = rows[start..<end].compactMap { $0[keyPath: replacement] }
        let after = rows[end...].compactMap { $0[keyPath: index] }
        let common = before.count + after.count
        func range(_ count: Int) -> String { count == 0 ? "0,0" : "1,\(count)" }
        // Use Git's C-style quoting even for leading spaces, tabs and newlines.
        let path = file.path.utf8.map { byte in
            (32...126).contains(byte) && byte != 34 && byte != 92
                ? String(UnicodeScalar(byte)) : String(format: "\\%03o", byte)
        }.joined()
        var patch = "--- \"a/\(path)\"\n+++ \"b/\(path)\"\n"
        patch += "@@ -\(range(common + removed.count)) +\(range(common + added.count)) @@\n"
        func append(_ prefix: String, _ lines: [WorkspaceDiffLine]) {
            for line in lines {
                patch += prefix + line.text
                patch += line.terminator.isEmpty ? "\n\\ No newline at end of file\n" : line.terminator
            }
        }
        append(" ", before)
        append("-", removed)
        append("+", added)
        append(" ", after)
        return Data(patch.utf8)
    }
}
