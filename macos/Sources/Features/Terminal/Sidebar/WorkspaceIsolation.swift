import Foundation

/// Frozen before the user approves any writes. A failed batch leaves its
/// successful checkouts available for a retry, never a fallback to the project.
@MainActor
final class WorkspaceIsolation {
    let repository: WorkspaceRepository
    private let names: [UUID: String]
    private(set) var created = [UUID: WorkspaceWorktree]()

    init(dispatch: WorkspaceDispatch) async throws {
        guard let repository = try await WorkspaceRepository.inspect(dispatch.project.directory) else {
            throw WorkspaceGitError.invalidWorktree
        }
        self.repository = repository
        let batch = UUID().uuidString.prefix(8).lowercased()
        var names = [UUID: String]()
        for (offset, recipient) in dispatch.recipients.enumerated() {
            guard recipient.tree == nil, names[recipient.id] == nil else { throw WorkspaceGitError.invalidWorktree }
            names[recipient.id] = "agent/\(batch)-\(offset + 1)"
        }
        self.names = names
    }

    func branch(for recipient: WorkspaceDispatch.Recipient) -> String? { names[recipient.id] }

    func provision(_ dispatch: WorkspaceDispatch, in catalog: WorkspaceCatalog) async throws -> WorkspaceDispatch {
        guard dispatch.project.directory == repository.directory, dispatch.recipients.count == names.count else {
            throw WorkspaceGitError.repositoryChanged
        }
        for recipient in dispatch.recipients {
            try Task.checkCancellation()
            try dispatch.check(in: catalog)
            guard let name = names[recipient.id] else { throw WorkspaceGitError.repositoryChanged }
            if created[recipient.id] == nil {
                created[recipient.id] = try await repository.create(branch: name, sessionDirectory: repository.directory)
            }
        }
        var result = try dispatch.isolated(in: created, branches: names, commit: repository.commit)
        try await result.captureBases()
        try await result.validateLaunch(in: catalog)
        return result
    }
}

extension WorkspaceDispatch {
    /// Check the whole batch both at provisioning and after the sheet detaches.
    @MainActor
    func validateLaunch(in catalog: WorkspaceCatalog) async throws {
        try check(in: catalog)
        for task in recipients {
            guard let isolation = task.isolation else {
                if servicePrivacyGeneration != nil { try await task.tree?.validateGit(for: project.directory) }
                continue
            }
            guard let base = try bases[task.root]?.get(), base.root.path == task.root.directory.path,
                  base.commit == isolation.commit else { throw WorkspaceGitError.repositoryChanged }
            try await isolation.validate(in: task.root.directory)
        }
        try Task.checkCancellation()
        try check(in: catalog)
    }
}

/// Only freshly provisioned assignments require a clean tree at the previewed
/// commit. Reuse the same read-only Git probes in the app and the PTY.
struct WorkspaceIsolationCheck: Codable, Sendable {
    let project: URL
    let tree: WorkspaceWorktree
    let branch: String
    let commit: String

    func validate(in directory: URL) async throws {
        guard directory.path == tree.directory.path else { throw WorkspaceGitError.invalidWorktree }
        try await tree.validateGit(for: project)
        let snapshot = try await WorkspaceGitChanges.snapshot(in: directory)
        guard snapshot.root.path == directory.path, snapshot.branch == branch, snapshot.head == commit,
              snapshot.files.isEmpty else {
            throw WorkspaceGitError.gitMessage("A new worktree changed before launch. Check its branch and files.")
        }
        try tree.validate(for: project)
    }

    static let key = "GHOSTTY_WORKSPACE_ISOLATION"

    func encoded() throws -> String {
        guard let payload = String(data: try JSONEncoder().encode(self), encoding: .utf8) else {
            throw WorkspaceLaunchError.invalidConfiguration
        }
        return payload
    }

    /// The login shell may change Git state after tab creation. Run before
    /// AppKit starts and report only an exit code to the launch wrapper.
    static func verifyBeforeLaunch() -> Never {
        Task.detached {
            do {
                guard let payload = ProcessInfo.processInfo.environment[key] else { exit(EXIT_FAILURE) }
                let expected = try JSONDecoder().decode(Self.self, from: Data(payload.utf8))
                let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                try await expected.validate(in: directory.resolvingSymlinksInPath())
                exit(EXIT_SUCCESS)
            } catch {
                exit(EXIT_FAILURE)
            }
        }
        dispatchMain()
    }
}
