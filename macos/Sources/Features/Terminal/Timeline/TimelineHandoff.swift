import Foundation

/// Keep the original execution and checkout bound to the editable dispatch
/// sheet. Explicit edits are allowed, implicit retargeting is not.
@MainActor
struct TimelineHandoff {
    @MainActor
    struct Target {
        let project: WorkspaceProject
        let checkout: WorkspaceCheckout?
        let root: WorkspaceFilesRoot
        let treeRoot: WorkspaceFilesRoot?

        init(_ view: Ghostty.SurfaceView) throws {
            guard let project = view.resolveWorkspaceProject(in: .shared) else {
                throw WorkspaceLaunchError.outsideProject
            }
            self.project = project
            checkout = view.workspaceCheckout
            root = try WorkspaceFilesRoot(project.directory)
            treeRoot = try checkout.map { try WorkspaceFilesRoot($0.worktree.directory) }
        }

        func matches(_ view: Ghostty.SurfaceView) -> Bool {
            guard view.workspaceCheckout == checkout, let current = view.resolveWorkspaceProject(in: .shared),
                  current.id == project.id, current.directory == project.directory,
                  root.isCurrent, treeRoot?.isCurrent != false else { return false }
            return checkout == nil || (checkout?.projectID == project.id && checkout?.projectDirectory == project.directory)
        }
    }

    private let source: CommandTimelineSource
    private let execution: UInt64
    private let target: Target
    var project: WorkspaceProject { target.project }
    var checkout: WorkspaceCheckout? { target.checkout }
    let privacyGeneration: UInt64
    let context: String
    let draft: WorkspaceTaskDraft
    let truncated: Bool

    init(source: CommandTimelineSource, record: TimelineRecord, output: TimelineOutput, generation: UInt64) throws {
        guard let target = try source.target?.get(), let view = source.view else {
            throw WorkspaceLaunchError.outsideProject
        }
        guard target.matches(view) else { throw WorkspaceLaunchError.directoryChanged }
        guard WorkspaceServices.shared.outputAllowed(since: generation) else { throw WorkspaceServiceError.privateOutput }
        self.source = source
        execution = record.id
        self.target = target
        privacyGeneration = generation
        let tree = target.checkout?.worktree
        let directory = try target.project.sessionDirectory(record.cwd.map { URL(fileURLWithPath: $0) },
                                                            in: .shared, worktree: tree)
        let block = WorkspaceCommandBlock(command: record.command, output: output.text)
        var task = block.defaultAgentDraft(exitCode: record.exitCode, checkout: tree?.directory)
        task.workingDirectory = try WorkspaceFilesRoot(directory)
        draft = task
        let status = record.exitCode == nil ? record.status + "\n" : ""
        let budget = 24_576 - status.utf8.count
        // Leave room for the directory, result and output even for a very long script.
        let command = WorkspaceCommandBlock.tailTruncated(record.command, maxBytes: 16_384)
        let excerpt = WorkspaceCommandBlock(command: command, output: output.text)
        context = status + excerpt.agentContext(cwd: record.cwd, exitCode: record.exitCode,
                                                 duration: record.duration, maxBytes: budget)
        truncated = record.incomplete || output.truncated || command != record.command ||
            context != status + block.agentContext(cwd: record.cwd, exitCode: record.exitCode,
                                                   duration: record.duration, maxBytes: .max)
        try check()
    }

    var isCurrent: Bool {
        guard let view = source.view, source.status(execution)?.valid == true else { return false }
        return target.matches(view) && draft.workingDirectory?.isCurrent == true
    }

    func check() throws {
        guard isCurrent else { throw WorkspaceLaunchError.directoryChanged }
        guard WorkspaceServices.shared.outputAllowed(since: privacyGeneration) else {
            throw WorkspaceServiceError.privateOutput
        }
        try checkout?.worktree.validate(for: project.directory)
    }
}
