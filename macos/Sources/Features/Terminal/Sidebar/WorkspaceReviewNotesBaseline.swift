import Darwin
import Foundation

/// One snapshot per explicitly commented path at the time of the paste.
/// This includes edits predating the request so they won't appear as rework.
struct WorkspaceReviewBaseline: Sendable {
    static let byteLimit = 16 * 1_024 * 1_024
    let time: Date
    private(set) var text: String?
    private(set) var expired = false

    // A nil working side also represents a file deleted before the paste.
    // Keep that case distinguishable from a discarded snapshot.
    mutating func expire() {
        text = nil
        expired = true
    }

    static func capture(
        _ comments: [WorkspaceReviewNotes.Comment], in snapshot: GitChangeSnapshot
    ) async throws -> [Data: Self] {
        let time = Date()
        var files = [Data: Self]()
        var remaining = byteLimit
        for comment in comments {
            try Task.checkCancellation()
            let path = comment.file.path
            let key = Data(path.utf8)
            guard files[key] == nil else { continue }
            let text = try await workingText(path, in: snapshot)
            remaining -= text?.utf8.count ?? 0
            guard remaining >= 0 else {
                throw WorkspaceGitError.gitMessage("Commented files exceed 16 MiB. Request changes in smaller batches.")
            }
            files[key] = Self(time: time, text: text)
        }
        return files
    }

    func compare(_ path: String, in root: URL, identity: WorkspaceCheckoutIdentity) async throws -> WorkspaceDiff {
        guard !expired else { throw WorkspaceGitError.gitMessage("The earlier file snapshot is no longer available.") }
        guard try WorkspaceCheckoutIdentity(root) == identity else { throw WorkspaceGitError.invalidWorktree }
        try await identity.verifyGit(at: root)
        let snapshot = try await WorkspaceGitChanges.snapshot(in: root)
        guard snapshot.root.path == root.path else { throw WorkspaceGitError.invalidWorktree }
        let current = try await Self.workingText(path, in: snapshot)
        guard try WorkspaceCheckoutIdentity(root) == identity else { throw WorkspaceGitError.invalidWorktree }
        return try WorkspaceDiff.make(old: text ?? "", new: current ?? "", ignoringWhitespace: false, granularity: .word)
    }

    private static func workingText(_ path: String, in snapshot: GitChangeSnapshot) async throws -> String? {
        guard !path.utf8.contains(0), path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." }) else { throw WorkspaceGitError.invalidWorktree }
        // A deletion has no working side. Every actual read goes through the
        // existing no-follow file handle, size limits and encoding checks.
        var info = stat()
        if lstat(snapshot.root.path + "/" + path, &info) != 0, errno == ENOENT { return nil }
        let file = GitChangeFile(group: .unstaged, path: path, oldPath: nil, status: "M", readsWorkingFile: true)
        let content = try await WorkspaceGitChanges.content(of: file, in: snapshot, expanded: true)
        guard case .text(_, let text) = content else {
            throw WorkspaceGitError.gitMessage("Only text files can be compared for rework.")
        }
        return text
    }
}
