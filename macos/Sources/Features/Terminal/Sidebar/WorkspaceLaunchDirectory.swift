import Foundation

/// Once Git has created the checkout, retries must stay inside that checkout,
/// even if sparse checkout excluded the originally selected subdirectory.
@MainActor
struct WorkspaceLaunchDirectory {
    private(set) var directory: URL?
    private(set) var worktree: WorkspaceWorktree?

    mutating func use(_ tree: WorkspaceWorktree, subdirectory: String) {
        worktree = tree
        directory = subdirectory.isEmpty ? tree.directory : tree.directory.appendingPathComponent(subdirectory)
    }

    mutating func select(_ url: URL, in project: WorkspaceProject, catalog: WorkspaceCatalog) throws {
        directory = try project.sessionDirectory(url, in: catalog, worktree: worktree)
    }

    func validated(in project: WorkspaceProject, catalog: WorkspaceCatalog) throws -> URL {
        try project.sessionDirectory(directory, in: catalog, worktree: worktree)
    }
}
