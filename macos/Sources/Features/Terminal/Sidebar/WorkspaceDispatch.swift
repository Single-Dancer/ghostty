import AppKit

/// Native tab undo retains a copy of the launch configuration. Share one
/// consumable prompt so redo can open a terminal but never repeat a task.
@MainActor
final class WorkspaceAssignment {
    let root: WorkspaceFilesRoot
    private var prompt: String?

    private(set) var base: Result<WorkspaceReviewBase, Error>?
    private(set) var isolation: WorkspaceIsolationCheck?

    init(
        _ prompt: String, root: WorkspaceFilesRoot, base: Result<WorkspaceReviewBase, Error>? = nil,
        isolation: WorkspaceIsolationCheck? = nil
    ) {
        self.root = root
        self.prompt = prompt
        self.base = base
        self.isolation = isolation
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
    let id = UUID()
    var tool: WorkspaceAgent = .codex
    var name = ""
    var instruction = ""
    var checkout: URL? {
        didSet {
            if checkout != oldValue { workingDirectory = nil }
        }
    }
    // A rework draft keeps the exact launch directory until the user
    // explicitly selects a different checkout.
    var workingDirectory: WorkspaceFilesRoot?
}

enum WorkspaceDispatchError: LocalizedError {
    case missingInstruction, invalidPrompt

    var errorDescription: String? {
        switch self {
        case .missingInstruction: return localized("Enter an instruction for each agent.")
        case .invalidPrompt: return localized("Each task must fit in 32 KiB including context and contain no null characters.")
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
    }

    let project: WorkspaceProject
    let groupID: UUID?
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
        context: String
    ) throws {
        guard !drafts.isEmpty else { throw WorkspaceLaunchError.invalidConfiguration }
        self.project = project
        self.groupID = groupID
        recipients = try drafts.enumerated().map { index, draft in
            let text = draft.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw WorkspaceDispatchError.missingInstruction }
            let title = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = context.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = notes.isEmpty ? text : text + "\n\n" + localized("Shared Context") + "\n" + notes
            guard prompt.utf8.count <= 32_768, !prompt.contains("\0"), !title.contains("\0") else {
                throw WorkspaceDispatchError.invalidPrompt
            }
            let tree = trees.first { $0.directory == draft.checkout }
            guard tree?.directory == draft.checkout else { throw WorkspaceGitError.invalidWorktree }
            let root = try draft.workingDirectory ?? WorkspaceFilesRoot(tree?.directory ?? project.directory)
            return Recipient(id: draft.id, tool: draft.tool,
                             name: title.isEmpty ? "\(draft.tool.rawValue) \(index + 1)" : title,
                             prompt: prompt, tree: tree, root: root)
        }
    }

    func isolated(in trees: [UUID: WorkspaceWorktree], branches: [UUID: String], commit: String) throws -> Self {
        var result = self
        result.bases = [:]
        result.recipients = try recipients.map { task in
            guard let tree = trees[task.id], let branch = branches[task.id] else { throw WorkspaceGitError.invalidWorktree }
            let isolation = WorkspaceIsolationCheck(project: project.directory, tree: tree, branch: branch, commit: commit)
            return Recipient(id: task.id, tool: task.tool, name: task.name, prompt: task.prompt,
                             tree: tree, root: try WorkspaceFilesRoot(tree.directory), isolation: isolation)
        }
        guard !result.sharesDirectory else { throw WorkspaceGitError.invalidWorktree }
        return result
    }

    @MainActor
    func check(in catalog: WorkspaceCatalog) throws {
        guard let current = catalog.projects.first(where: { $0.id == project.id }),
              current.group(groupID)?.id == groupID else { throw WorkspaceGroupError.changed }
        for recipient in recipients {
            let target = try project.sessionDirectory(recipient.root.directory, in: catalog, worktree: recipient.tree)
            guard try WorkspaceFilesRoot(target) == recipient.root else { throw WorkspaceLaunchError.directoryChanged }
        }
    }
}

extension TerminalSidebarModel {
    func dispatchTrees(in project: WorkspaceProject) -> [WorkspaceWorktree] {
        let live = windowTabs.flatMap { tab in
            tab.window?.terminalController?.surfaceTree.compactMap { surface -> WorkspaceWorktree? in
                guard let checkout = surface.workspaceCheckout, checkout.projectID == project.id else { return nil }
                return checkout.worktree
            } ?? []
        }
        let history = (project.conversations ?? []).compactMap(\.worktree)
        var seen = Set<URL>()
        return (live + history).filter { tree in
            tree.hasRecordedIdentity && seen.insert(tree.directory).inserted
        }
    }

    /// AppKit will not reliably select a new tab until the sending sheet detaches.
    func finishDispatch() {
        guard let dispatch = pendingDispatch else { return }
        pendingDispatch = nil
        Task { await launchDispatch(dispatch) }
    }

    private func launchDispatch(_ dispatch: WorkspaceDispatch) async {
        var opened = 0
        do {
            try await dispatch.validateLaunch(in: .shared)
            var source = self
            for task in dispatch.recipients {
                let tab = try source.newSession(
                    in: dispatch.project, agent: task.tool, name: task.name, directory: task.root.directory,
                    groupID: dispatch.groupID, worktree: task.tree,
                    assignment: WorkspaceAssignment(
                        task.prompt, root: task.root, base: dispatch.bases[task.root], isolation: task.isolation
                    )
                )
                guard let tab, tab.window != nil else { throw WorkspaceLaunchError.cannotCreateTab }
                source = tab.sidebar
                opened += 1
            }
        } catch {
            guard let window = current.window?.tabGroup?.selectedWindow ?? current.window else { return }
            let count = opened
            _ = await LocalizedAlert(
                message: localized("Opened \(count) of \(dispatch.recipients.count) agent tabs."),
                detail: error.localizedDescription
            ).beginSheetModal(for: window)
        }
    }
}
