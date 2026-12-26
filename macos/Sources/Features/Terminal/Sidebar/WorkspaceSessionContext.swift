import Darwin
import Foundation

/// Keep the full reported path. Two splits can have identically named directories
/// in different worktrees, and a launch directory may no longer be current.
struct WorkspaceSessionLocation: Hashable {
    let id: UUID
    let path: String?
    let pending: Bool

    var directory: String? {
        guard !pending, let path, path.hasPrefix("/"), !path.contains("\0") else { return nil }
        return path
    }

    static func shortPath(_ directory: String) -> String {
        let path = (directory as NSString).abbreviatingWithTildeInPath
        let parts = path.split(separator: "/")
        guard path.count > 44, parts.count > 3 else { return path }
        return "…/" + parts.suffix(3).joined(separator: "/")
    }
}

struct WorkspaceGitContext: Equatable, Sendable {
    enum Head: Equatable, Sendable {
        case branch(String)
        case detached(String)

        var label: String {
            switch self {
            case .branch(let name): return name
            case .detached(let revision): return "HEAD · \(revision)"
            }
        }
    }

    let root: URL
    let linked: Bool
    let head: Head

    enum State: Equatable, Sendable {
        case repository(WorkspaceGitContext)
        case plain
        case unavailable
    }

    /// Keep observing even when Git is unavailable or the directory has yet to
    /// become a repository. A shell need not report its unchanged path again.
    static func observe(
        at path: String,
        update: @MainActor @Sendable (State) -> Void
    ) async {
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        var previous: State?
        var failures = 0
        while !Task.isCancelled {
            var watch = WorkspaceGitWatch(directory: directory)
            let state: State
            do {
                state = try await read(in: directory, watch: &watch).map(State.repository) ?? .plain
                failures = 0
            } catch {
                guard !Task.isCancelled else { return }
                watch.watchForRepair()
                state = .unavailable
                failures += 1
            }
            guard !Task.isCancelled else { return }
            if state != previous, !watch.changed {
                await update(state)
                previous = state
            }
            // A brief failure may leave no file event (e.g. process timeout).
            // Persistent errors wait for a repair instead of repeatedly running Git.
            if failures == 1 || failures == 2 {
                try? await Task.sleep(for: .milliseconds(failures == 1 ? 300 : 900))
            } else {
                await watch.waitForChange()
            }
        }
    }

    private static func read(in directory: URL, watch: inout WorkspaceGitWatch) async throws -> WorkspaceGitContext? {
        let paths: (root: URL, git: URL, common: URL)
        do {
            paths = try await WorkspaceGit.worktreePaths(in: directory)
        } catch WorkspaceGitError.git(let message) where
            !watch.hasRegistration && message.hasPrefix("fatal: not a git repository (or any ") {
            // Git uses the same prefix followed by a colon for a broken gitfile.
            // Only an unsuccessful ancestor search is an ordinary directory.
            return nil
        }
        try Task.checkCancellation()
        watch.include(git: paths.git, common: paths.common)
        let head = try await readHead(in: directory)
        return Self(root: paths.root, linked: paths.git.path != paths.common.path, head: head)
    }

    private static func readHead(in directory: URL) async throws -> Head {
        let branch = try await WorkspaceGit.read(in: directory, "branch", "--show-current")
        if !branch.isEmpty { return .branch(branch) }
        let revision = try await WorkspaceGit.read(in: directory, "rev-parse", "--short", "--verify", "HEAD")
        return .detached(revision)
    }
}
