import Foundation

/// A log's traversal and decorations both depend on refs, even for a HEAD-only
/// walk. Preserve their exact bytes, including non-UTF-8 names and symref targets.
struct GitHistoryReferences: Equatable, Sendable {
    let allBranches: Bool
    private let references: Data
    private let head: Data

    init(_ operations: WorkspaceGitOperations, allBranches: Bool) async throws {
        let snapshot = operations.snapshot
        let root = snapshot.root
        guard try WorkspaceCheckoutIdentity(root) == operations.identity else { throw WorkspaceGitError.invalidWorktree }
        self.allBranches = allBranches
        references = try await WorkspaceGit.preview(
            in: root, WorkspaceGit.previewCheckout + [
                "for-each-ref", "--sort=refname", "--format=%(HEAD)%00%(refname)%00%(objectname)%00%(symref)",
                "refs/heads/", "refs/remotes/", "refs/tags/", "refs/stash",
            ], maxBytes: 8 * 1_024 * 1_024
        )
        let unborn = snapshot.head == "(initial)"
        let detached = snapshot.branch == "HEAD · \(snapshot.head.prefix(7))"
        if unborn || detached {
            // Neither state has a current branch marked by %(HEAD).
            let arguments = unborn ? ["symbolic-ref", "HEAD"] : ["rev-parse", "HEAD", "--symbolic-full-name", "HEAD"]
            let expected = unborn ? "refs/heads/\(snapshot.branch)\n" : "\(snapshot.head)\nHEAD\n"
            head = try await WorkspaceGit.preview(in: root, WorkspaceGit.previewCheckout + arguments, maxBytes: 8192)
            guard head.elementsEqual(expected.utf8), references.range(of: Data("*\0".utf8)) == nil else {
                throw WorkspaceGitError.repositoryChanged
            }
        } else {
            // Git forbids '*' inside a ref name, so the marker starts a unique record.
            head = Data("*\0refs/heads/\(snapshot.branch)\0\(snapshot.head)\0".utf8)
            guard references.range(of: head) != nil else { throw WorkspaceGitError.repositoryChanged }
        }
        guard try WorkspaceCheckoutIdentity(root) == operations.identity else { throw WorkspaceGitError.invalidWorktree }
    }
}
