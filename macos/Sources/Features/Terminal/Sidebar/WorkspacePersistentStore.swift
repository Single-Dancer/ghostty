import AppKit
import Combine
import GhosttyKit

extension WorkspacePersistentSession {
    /// A peer can finish preflight before the first tmux client is attached.
    /// Check the live split trees on the main actor just before creating views.
    @MainActor
    func requireNoLocalClient() throws {
        for owner in TerminalController.all where owner.window?.contentView != nil {
            if owner.surfaceTree.contains(where: {
                $0.workspacePersistent == self && ($0.isCheckingWorkspace || !$0.processExited)
            }) {
                throw WorkspacePersistentError.occupied
            }
        }
    }
}

struct WorkspacePersistentRecord: Codable, Equatable, Identifiable {
    let session: WorkspacePersistentSession
    let projectID: UUID
    var groupID: UUID?
    let directory: URL
    let worktree: WorkspaceWorktree?
    var title: String?

    var id: UUID { session.id }
    var label: String { title ?? directory.lastPathComponent }

    @MainActor
    func open(in model: TerminalSidebarModel, splitRight: Bool = false) throws {
        guard model.mode == .workspace, let window = model.current.window, let owner = window.terminalController,
              let project = WorkspaceCatalog.shared.projects.first(where: { $0.id == projectID }) else {
            throw WorkspaceLaunchError.cannotCreateTab
        }
        try session.requireNoLocalClient()
        var config = Ghostty.SurfaceConfiguration()
        config.context = splitRight ? GHOSTTY_SURFACE_CONTEXT_SPLIT : GHOSTTY_SURFACE_CONTEXT_TAB
        config.workspaceSession = .init(projectID: projectID, groupID: project.group(groupID)?.id)
        config.workingDirectory = try project.sessionDirectory(directory, worktree: worktree).path
        config.workspaceProjectDirectory = project.directory
        config.workspaceWorktree = worktree
        config.workspaceTitle = title
        config.workspacePersistent = session
        config.connectPersistent = true
        config.initialInput = ""
        if splitRight {
            guard let focus = model.focusedSession,
                  owner.newSplit(at: focus, direction: .right, baseConfig: config) != nil else {
                throw WorkspaceLaunchError.cannotCreateTab
            }
        } else if TerminalController.newTab(owner.ghostty, from: window, withBaseConfig: config, projectID: projectID) == nil {
            throw WorkspaceLaunchError.cannotCreateTab
        }
    }
}

@MainActor
final class WorkspacePersistentStore: ObservableObject {
    static let shared = WorkspacePersistentStore(defaults: .standard)
    private static let key = "TerminalWorkspacePersistentSessions"
    private let defaults: UserDefaults
    private(set) var unreadable = false
    @Published private(set) var records: [WorkspacePersistentRecord] = []

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let value = defaults.object(forKey: Self.key) else { return }
        guard let data = value as? Data,
              let saved = try? PropertyListDecoder().decode([WorkspacePersistentRecord].self, from: data),
              Set(saved.map(\.id)).count == saved.count else {
            unreadable = true
            return
        }
        records = saved
    }

    private func save(_ next: [WorkspacePersistentRecord]) throws {
        guard !unreadable else { throw WorkspacePersistentError.storage }
        defaults.set(try PropertyListEncoder().encode(next), forKey: Self.key)
        records = next
    }

    /// A restored pane can have older metadata. Only apply the field the
    /// user edited, and never transfer ownership to a different project.
    func updateMetadata(
        for session: WorkspacePersistentSession, in projectID: UUID?,
        _ update: (inout WorkspacePersistentRecord) -> Void
    ) {
        guard let index = records.firstIndex(where: { $0.session == session && $0.projectID == projectID }) else { return }
        var next = records
        update(&next[index])
        guard next[index] != records[index] else { return }
        do {
            try save(next)
        } catch {
            Ghostty.logger.error("Could not save persistent session metadata: \(error.localizedDescription, privacy: .private)")
        }
    }

    func create(
        project: WorkspaceProject, group: UUID?, directory: URL, worktree: WorkspaceWorktree?,
        name: String, using tool: WorkspacePersistentTool
    ) async throws -> WorkspacePersistentRecord {
        guard !unreadable else { throw WorkspacePersistentError.storage }
        try await worktree?.validateGit(for: project.directory)
        let destination = try project.sessionDirectory(directory, in: .shared, worktree: worktree)
        if let group, WorkspaceCatalog.shared.projects.first(where: { $0.id == project.id })?.group(group) == nil {
            throw WorkspaceGroupError.changed
        }
        let session = try await WorkspacePersistentSession.create(in: destination, using: tool)
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = WorkspacePersistentRecord(session: session, projectID: project.id, groupID: group,
                                               directory: destination, worktree: worktree, title: title.isEmpty ? nil : title)
        // Save the reference before opening a tab. A failed presentation can
        // then be recovered without ever running new-session a second time.
        try save([record] + records)
        return record
    }

    func end(_ record: WorkspacePersistentRecord, using tool: WorkspacePersistentTool) async throws {
        guard records.contains(record) else { throw WorkspacePersistentError.changed }
        try await record.session.end(using: tool)
        try save(records.filter { $0.id != record.id })
    }
}
