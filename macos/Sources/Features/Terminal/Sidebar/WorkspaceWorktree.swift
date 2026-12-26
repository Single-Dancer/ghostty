import Darwin
import Foundation

/// Only an explicitly created sibling checkout may extend a project's directory boundary.
struct WorkspaceWorktree: Codable, Equatable, Sendable {
    let directory: URL
    let gitDirectory: URL

    private let identity: WorkspaceCheckoutIdentity?

    var hasRecordedIdentity: Bool { identity != nil }

    init(directory: URL, gitDirectory: URL, identity: WorkspaceCheckoutIdentity? = nil) {
        self.directory = directory
        self.gitDirectory = gitDirectory
        self.identity = identity
    }

    /// Rebind only the checkout path. A Git move keeps the original registration.
    func relocated(to directory: URL, for project: URL) throws -> WorkspaceWorktree {
        let candidate = WorkspaceWorktree(directory: directory, gitDirectory: gitDirectory, identity: identity)
        try candidate.validate(for: project)
        return candidate
    }

    func validate(for project: URL) throws {
        _ = try checkedIdentities(for: project)
    }

    /// Confirm both roots with Git, then recheck identity after the asynchronous probes.
    func validateGit(for project: URL) async throws {
        let checked = try checkedIdentities(for: project)
        try await checked.project.verifyGit(at: project)
        try await checked.tree.verifyGit(at: directory)
        try validate(for: project)
    }

    private func checkedIdentities(for project: URL) throws -> (project: WorkspaceCheckoutIdentity, tree: WorkspaceCheckoutIdentity) {
        guard let identity else { throw WorkspaceGitError.unverifiedWorktree }
        guard directory.path != project.path,
              directory.deletingLastPathComponent().path == project.deletingLastPathComponent().path,
              gitDirectory.path == identity.gitDirectory.path,
              gitDirectory.path != identity.commonDirectory.path,
              let source = try? WorkspaceCheckoutIdentity(project),
              source.commonDirectory.path == identity.commonDirectory.path,
              try WorkspaceCheckoutIdentity(directory) == identity else {
            throw WorkspaceGitError.invalidWorktree
        }
        return (source, identity)
    }
}

enum WorkspaceGitError: LocalizedError {
    case invalidWorktree, invalidBranch, branchExists, destinationExists, unavailable, untracked, noCommit
    case unverifiedWorktree, repositoryChanged, destinationRegistered
    case git(String), incomplete(String)

    var errorDescription: String? {
        switch self {
        case .invalidWorktree: return "工作树路径、Git 登记或检出根不匹配，请核对后重试。"
        case .unverifiedWorktree: return "旧记录缺少工作树身份，无法安全恢复。请核对工作树后手动打开。"
        case .repositoryChanged: return "项目或 Git 仓库已变更。请重新确认工作树预览。"
        case .invalidBranch: return "请输入有效的新分支名。"
        case .branchExists: return "分支已存在或已被使用，请换一个新分支名。"
        case .destinationExists: return "工作树目录已存在，请换一个新分支名。"
        case .destinationRegistered: return "Git 已登记这个工作树路径。请检查原工作树，或换一个新分支名。"
        case .incomplete(let details): return "未能完成工作树创建。\(details)"
        case .unavailable: return "无法写入项目的上级目录，请检查权限。"
        case .untracked: return "基准提交中没有这个子目录，请重新选择。"
        case .noCommit: return "请先在仓库中创建首个提交。"
        case .git(let message): return "Git 操作失败。\(message)"
        }
    }
}

/// A frozen preview. A background commit must not change what the user confirmed.
struct WorkspaceRepository: Sendable {
    let directory: URL
    let commit: String
    let branch: String
    private let identity: WorkspaceCheckoutIdentity

    static func inspect(_ directory: URL) async throws -> WorkspaceRepository? {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) else {
            return nil
        }
        let identity = try WorkspaceCheckoutIdentity(directory)
        try await identity.verifyGit(at: directory)
        let branch = try await WorkspaceGit.read(in: directory, "branch", "--show-current")
        guard let commit = try? await WorkspaceGit.read(in: directory, "rev-parse", "--verify", "HEAD^{commit}"),
              [40, 64].contains(commit.count), commit.allSatisfy(\.isHexDigit) else {
            throw WorkspaceGitError.noCommit
        }
        let repository = WorkspaceRepository(directory: directory, commit: commit, branch: branch, identity: identity)
        try repository.verifyIdentity()
        return repository
    }

    func destination(for name: String) -> URL {
        let suffix = name.replacingOccurrences(of: "/", with: "-")
        return directory.deletingLastPathComponent()
            .appendingPathComponent("\(directory.lastPathComponent)--\(suffix)", isDirectory: true)
    }

    func create(branch name: String, sessionDirectory: URL) async throws -> WorkspaceWorktree {
        try verifyIdentity()
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("\0"),
              (try? await WorkspaceGit.read(in: directory, "check-ref-format", "--branch", name)) == name else {
            throw WorkspaceGitError.invalidBranch
        }
        let target = destination(for: name)
        guard FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) else {
            throw WorkspaceGitError.unavailable
        }
        if try destinationExists(target) { throw WorkspaceGitError.destinationExists }
        if try await registered(target) { throw WorkspaceGitError.destinationRegistered }
        if try await branchExists(name) { throw WorkspaceGitError.branchExists }
        let relative = try relativePath(of: sessionDirectory)
        if !relative.isEmpty, (try? await WorkspaceGit.read(in: directory, "cat-file", "-t", "\(commit):\(relative)")) != "tree" {
            throw WorkspaceGitError.untracked
        }
        // core.worktree can change after preview without replacing any directory.
        do {
            try await identity.verifyGit(at: directory)
        } catch {
            throw WorkspaceGitError.repositoryChanged
        }
        try verifyIdentity()
        do {
            try await WorkspaceGit.write(in: directory, "worktree", "add", "-b", name, "--", target.path, commit)
            guard let created = try await Self.inspect(target), created.branch == name, created.commit == commit else {
                throw WorkspaceGitError.invalidWorktree
            }
            let tree = WorkspaceWorktree(directory: target, gitDirectory: created.identity.gitDirectory,
                                         identity: created.identity)
            try await tree.validateGit(for: directory)
            return tree
        } catch {
            throw await creationFailure(error, branch: name, target: target)
        }
    }

    private func verifyIdentity() throws {
        guard (try? WorkspaceCheckoutIdentity(directory)) == identity else { throw WorkspaceGitError.repositoryChanged }
    }

    private func destinationExists(_ target: URL) throws -> Bool {
        // A dangling symlink also occupies the destination.
        var info = stat()
        if lstat(target.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw WorkspaceGitError.unavailable }
        return false
    }

    private func registered(_ target: URL) async throws -> Bool {
        let list = try await WorkspaceGit.read(in: directory, "worktree", "list", "--porcelain", "-z")
        let prefix = "worktree "
        let parent = target.deletingLastPathComponent()
        let volume = try parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        // Either Git or the volume can consider two spellings the same path.
        var options: String.CompareOptions = .caseInsensitive
        if volume.volumeSupportsCaseSensitiveNames == true {
            let ignoreCase = try await WorkspaceGit.read(in: directory, "config", "--bool", "--default=false", "core.ignorecase")
            if ignoreCase == "false" { options = [] }
        }
        return list.split(separator: "\0").contains { field in
            guard field.hasPrefix(prefix) else { return false }
            let root = URL(fileURLWithPath: String(field.dropFirst(prefix.count)))
            // Resolve the parent only. The registered checkout itself can be missing.
            guard root.lastPathComponent.compare(target.lastPathComponent, options: options) == .orderedSame else {
                return false
            }
            let registeredParent = root.deletingLastPathComponent().resolvingSymlinksInPath()
            return registeredParent.path.compare(parent.path, options: options) == .orderedSame
        }
    }

    private func branchExists(_ name: String) async throws -> Bool {
        let result = try await WorkspaceGit.read(in: directory, "branch", "--list", "--format=%(refname)", "--", name)
        return !result.isEmpty
    }

    // Git can create the branch before it fails to register or populate a
    // checkout. Report what survived without deleting any of the user's data.
    private func creationFailure(_ error: Error, branch name: String, target: URL) async -> WorkspaceGitError {
        guard (try? WorkspaceCheckoutIdentity(directory)) == identity else {
            return .incomplete("仓库已变更，无法确定分支、目录和登记状态。请检查原仓库。")
        }
        let branch = try? await branchExists(name)
        let exists = try? destinationExists(target)
        let registration = try? await registered(target)
        let states = [
            branch.map { $0 ? "分支已存在" : "分支不存在" } ?? "分支状态未知",
            exists.map { $0 ? "目录已存在" : "目录不存在" } ?? "目录状态未知",
            registration.map { $0 ? "工作树已登记" : "工作树未登记" } ?? "登记状态未知",
        ]
        return .incomplete("\(states.joined(separator: "，"))。请核对后再试。\n\(error.localizedDescription)")
    }

    func relativePath(of selection: URL) throws -> String {
        guard selection.pathComponents.starts(with: directory.pathComponents),
              selection.resolvingSymlinksInPath().path == selection.path else {
            throw WorkspaceLaunchError.outsideProject
        }
        return selection.pathComponents.dropFirst(directory.pathComponents.count).joined(separator: "/")
    }
}
