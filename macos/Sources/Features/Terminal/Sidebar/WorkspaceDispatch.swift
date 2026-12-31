import AppKit

struct WorkspaceServiceLogHandoff {
    let tree: WorkspaceWorktree?
    let privacyGeneration: UInt64
}

/// Native tab undo retains a copy of the launch configuration. Share one
/// consumable prompt so redo can open a terminal but never repeat a task.
@MainActor
final class WorkspaceAssignment {
    let root: WorkspaceFilesRoot
    private var prompt: String?
    private(set) var delivered = false
    private var cancelled = false
    var canStart: (@MainActor () -> Bool)?
    private let servicePrivacyGeneration: UInt64?

    private(set) var base: Result<WorkspaceReviewBase, Error>?
    private(set) var isolation: WorkspaceIsolationCheck?

    init(
        _ prompt: String, root: WorkspaceFilesRoot, base: Result<WorkspaceReviewBase, Error>? = nil,
        isolation: WorkspaceIsolationCheck? = nil, servicePrivacyGeneration: UInt64? = nil
    ) {
        self.root = root
        self.prompt = prompt
        self.base = base
        self.isolation = isolation
        self.servicePrivacyGeneration = servicePrivacyGeneration
    }

    // A tab can be restored from a pending launch after the review sheet closed.
    // Discard a revoked prompt permanently, including from native redo.
    func takeForLaunch() throws -> String? {
        guard !cancelled else { throw WorkspaceLaunchError.invalidConfiguration }
        let text = take()
        defer { canStart = nil }
        if text != nil, canStart?() == false { throw WorkspaceLaunchError.invalidConfiguration }
        if text != nil, let servicePrivacyGeneration,
           !WorkspaceServices.shared.outputAllowed(since: servicePrivacyGeneration) {
            throw WorkspaceServiceError.privateOutput
        }
        if text != nil { delivered = true }
        return text
    }

    // The placeholder and every undo copy share this object. Invalidate
    // them together before returning the task to a revised plan.
    func cancelBeforeLaunch() {
        guard !delivered else { return }
        cancelled = true
        canStart = nil
        _ = take()
    }

    func take() -> String? {
        defer {
            prompt = nil
            base = nil
            isolation = nil
        }
        return prompt
    }
}

struct WorkspaceTaskDraft: Identifiable {
    var id = UUID()
    var tool: WorkspaceAgent = .codex
    var name = ""
    var instruction = ""
    var checkout: URL? {
        didSet {
            if checkout != oldValue {
                workingDirectory = nil
                replacingSessionID = nil
            }
        }
    }
    // A rework draft keeps the exact launch directory until the user
    // explicitly selects a different checkout.
    var workingDirectory: WorkspaceFilesRoot?
    var replacingSessionID: UUID?
    var prerequisites = Set<UUID>()

    func displayName(at index: Int) -> String {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "\(tool.rawValue) \(index + 1)" : title
    }
}

extension TerminalSidebarMode {
    var canDispatchAgentTasks: Bool { self == .workspace }
}

enum WorkspaceDispatchError: LocalizedError {
    case workspaceRequired
    case missingInstruction, invalidPrompt, invalidDependencies

    var errorDescription: String? {
        switch self {
        case .workspaceRequired: return localized("Switch to workspace mode before assigning agent tasks.")
        case .missingInstruction: return localized("Enter an instruction for each agent.")
        case .invalidPrompt: return localized("Each task must fit in 32 KiB including context and contain no null characters.")
        case .invalidDependencies: return localized("Choose tasks in this batch without creating a dependency cycle.")
        }
    }
}

struct WorkspaceDispatch {
    struct Recipient: Identifiable {
        let id: UUID
        let tool: WorkspaceAgent
        let name: String
        let prompt: String
        let tree: WorkspaceWorktree?
        let root: WorkspaceFilesRoot
        var isolation: WorkspaceIsolationCheck?
        var replacingSessionID: UUID?
        var prerequisites = Set<UUID>()
    }

    let project: WorkspaceProject
    let groupID: UUID?
    let servicePrivacyGeneration: UInt64?
    private let projectRoot: WorkspaceFilesRoot
    var canStart: (@MainActor () -> Bool)?
    private(set) var recipients: [Recipient]

    private(set) var bases: [WorkspaceFilesRoot: Result<WorkspaceReviewBase, Error>] = [:]

    // Freeze all roots before launching the first agent. A project without
    // Git still accepts assignments and reports that limitation in Results.
    mutating func captureBases() async throws {
        for task in recipients where bases[task.root] == nil {
            try Task.checkCancellation()
            do {
                bases[task.root] = .success(try await WorkspaceReviewBase.capture(in: task.root.directory))
            } catch {
                bases[task.root] = .failure(error)
            }
        }
        try Task.checkCancellation()
    }

    var sharesDirectory: Bool {
        Set(recipients.map { $0.tree?.directory.path ?? project.directory.path }).count < recipients.count
    }

    init(
        project: WorkspaceProject,
        groupID: UUID?,
        trees: [WorkspaceWorktree],
        drafts: [WorkspaceTaskDraft],
        context: String,
        servicePrivacyGeneration: UInt64? = nil
    ) throws {
        guard !drafts.isEmpty else { throw WorkspaceLaunchError.invalidConfiguration }
        try WorkspaceDependencyGraph.validate(drafts)
        self.project = project
        self.groupID = groupID
        self.servicePrivacyGeneration = servicePrivacyGeneration
        projectRoot = try WorkspaceFilesRoot(project.directory)
        recipients = try drafts.enumerated().map { index, draft in
            let text = draft.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw WorkspaceDispatchError.missingInstruction }
            let title = draft.displayName(at: index)
            let notes = context.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = notes.isEmpty ? text : text + "\n\n" + localized("Shared Context") + "\n" + notes
            guard prompt.utf8.count <= 32_768, !prompt.contains("\0"), !title.contains("\0") else {
                throw WorkspaceDispatchError.invalidPrompt
            }
            if !draft.prerequisites.isEmpty {
                // Reject an oversized handoff before creating any worktrees.
                // Git references are unavailable until approval, so check again then.
                let minimum = drafts.enumerated().compactMap { offset, source -> WorkspaceDependencyResult? in
                    guard draft.prerequisites.contains(source.id) else { return nil }
                    return .init(task: source.displayName(at: offset), review: nil)
                }
                _ = try WorkspaceDependencyResult.prompt(prompt, results: minimum)
            }
            let tree = trees.first { $0.directory == draft.checkout }
            guard tree?.directory == draft.checkout else { throw WorkspaceGitError.invalidWorktree }
            let root = try draft.workingDirectory ?? WorkspaceFilesRoot(tree?.directory ?? project.directory)
            return Recipient(id: draft.id, tool: draft.tool, name: title, prompt: prompt, tree: tree, root: root,
                             replacingSessionID: draft.replacingSessionID, prerequisites: draft.prerequisites)
        }
    }

    func isolated(in trees: [UUID: WorkspaceWorktree], branches: [UUID: String], commit: String) throws -> Self {
        var result = self
        result.bases = [:]
        result.recipients = try recipients.map { task in
            guard let tree = trees[task.id], let branch = branches[task.id] else { throw WorkspaceGitError.invalidWorktree }
            let isolation = WorkspaceIsolationCheck(project: project.directory, tree: tree, branch: branch, commit: commit)
            return Recipient(id: task.id, tool: task.tool, name: task.name, prompt: task.prompt,
                             tree: tree, root: try WorkspaceFilesRoot(tree.directory), isolation: isolation,
                             prerequisites: task.prerequisites)
        }
        guard !result.sharesDirectory else { throw WorkspaceGitError.invalidWorktree }
        return result
    }

    @MainActor
    func checkServicePrivacy() throws {
        if let servicePrivacyGeneration, !WorkspaceServices.shared.outputAllowed(since: servicePrivacyGeneration) {
            throw WorkspaceServiceError.privateOutput
        }
    }

    @MainActor
    func check(in catalog: WorkspaceCatalog) throws {
        try checkServicePrivacy()
        guard canStart?() != false else { throw WorkspaceLaunchError.invalidConfiguration }
        guard projectRoot.isCurrent else { throw WorkspaceLaunchError.directoryChanged }
        guard let current = catalog.projects.first(where: { $0.id == project.id }),
              current.group(groupID)?.id == groupID else { throw WorkspaceGroupError.changed }
        for recipient in recipients {
            let target = try project.sessionDirectory(recipient.root.directory, in: catalog, worktree: recipient.tree)
            guard try WorkspaceFilesRoot(target) == recipient.root else { throw WorkspaceLaunchError.directoryChanged }
        }
    }

    func selecting(_ matches: (Recipient) -> Bool) -> Self {
        var result = self
        result.recipients = recipients.filter(matches)
        return result
    }

    /// Shared checkouts can gain commits while queued. Count only commits made
    /// after this wave starts, without accepting a replacement repository.
    mutating func refreshBases() async throws {
        var refreshed = self
        refreshed.bases.removeAll()
        try await refreshed.captureBases()
        for (root, current) in refreshed.bases {
            guard case .success(let original) = bases[root] else { continue }
            let latest = try current.get()
            guard latest.root.path == original.root.path, latest.identity == original.identity else {
                throw WorkspaceGitError.repositoryChanged
            }
        }
        bases = refreshed.bases
    }
}

extension TerminalSidebarModel {
    func dispatchTrees(in project: WorkspaceProject, including source: WorkspaceWorktree? = nil) -> [WorkspaceWorktree] {
        let live = windowTabs.flatMap { tab in
            tab.window?.terminalController?.surfaceTree.compactMap { surface -> WorkspaceWorktree? in
                guard let checkout = surface.workspaceCheckout, checkout.projectID == project.id else { return nil }
                return checkout.worktree
            } ?? []
        }
        let history = (project.conversations ?? []).compactMap(\.worktree)
        var seen = Set<URL>()
        // A managed service can outlive the shell that launched it. Keep its
        // recorded identity ahead of a same-path entry in this window.
        let sourceTrees = source.map { [$0] } ?? []
        return (sourceTrees + live + history).filter { tree in
            tree.hasRecordedIdentity && seen.insert(tree.directory).inserted
        }
    }

    /// AppKit will not reliably select a new tab until the sending sheet detaches.
    func finishDispatch() {
        finishDispatch(fromOverview: false)
    }

    func finishDispatch(fromOverview: Bool) {
        guard let dispatch = pendingDispatch else {
            if !fromOverview, mode == .workspace {
                WorkspaceDependencyQueue.shared.startConfirmed(from: self)
            }
            if fromOverview && mode == .workspace && overviewTarget == nil {
                Task { await WorkspaceDependencyQueue.shared.advance(from: self) }
            }
            return
        }
        pendingDispatch = nil
        Task {
            await WorkspaceDependencyQueue.shared.start(dispatch, from: self) { source, count, error in
                guard let window = source.current.window?.tabGroup?.selectedWindow ?? source.current.window,
                      window.contentView != nil else { return false }
                if !source.mode.canDispatchAgentTasks {
                    _ = await LocalizedAlert(message: WorkspaceDispatchError.workspaceRequired.localizedDescription)
                        .beginSheetModal(for: window)
                    return false
                }
                let response = await LocalizedAlert(
                    message: localized("Opened \(count) of \(dispatch.recipients.count) agent tabs."),
                    detail: error.localizedDescription, buttons: ["Retry Launch", "Cancel Queued Tasks"]
                ).beginSheetModal(for: window)
                return response == .alertFirstButtonReturn
            }
        }
    }

    func openAssignment(
        _ task: WorkspaceDispatch.Recipient, prompt: String, dispatch: WorkspaceDispatch
    ) throws -> (model: TerminalSidebarModel, surface: Ghostty.SurfaceView) {
        guard mode == .workspace, current.window?.contentView != nil else { throw WorkspaceLaunchError.cannotCreateTab }
        let assignment = WorkspaceAssignment(
            prompt, root: task.root, base: dispatch.bases[task.root], isolation: task.isolation,
            servicePrivacyGeneration: dispatch.servicePrivacyGeneration
        )
        assignment.canStart = dispatch.canStart
        let tab = try newSession(
            in: dispatch.project, agent: task.tool, name: task.name, directory: task.root.directory,
            groupID: dispatch.groupID, worktree: task.tree, assignment: assignment
        )
        guard let tab else { throw WorkspaceLaunchError.cannotCreateTab }
        guard tab.window != nil, let surface = tab.surfaceTree.first else {
            // A controller can own a live PTY before AppKit provides its window.
            if dispatch.canStart != nil { throw WorkspaceConductor.LaunchError.unknown }
            throw WorkspaceLaunchError.cannotCreateTab
        }
        return (tab.sidebar, surface)
    }
}
