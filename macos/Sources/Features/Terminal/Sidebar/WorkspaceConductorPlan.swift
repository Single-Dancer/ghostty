import Foundation

/// The plan describes new, local Agent tabs. No existing session, executable,
/// command line, approval, or result can be supplied as a destination.
struct WorkspaceConductorPlan: Codable, Equatable {
    struct Work: Codable, Equatable, Identifiable {
        let id: UUID
        let name: String
        let tool: WorkspaceAgent
        let directory: String
        let worktree: String?
        let instruction: String
        let success: String
        let prerequisites: [UUID]
    }

    let batch: UUID
    let revision: Int
    let tasks: [Work]

    static func parse(_ data: Data) throws -> Self {
        guard data.count <= 65_536, let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(body.keys) == ["batch", "revision", "tasks"], let rows = body["tasks"] as? [[String: Any]],
              (1...16).contains(rows.count), rows.allSatisfy({
                  Set($0.keys).isSubset(of: ["id", "name", "tool", "directory", "worktree", "instruction", "success", "prerequisites"])
              }) else { throw WorkspaceLaunchError.invalidConfiguration }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    @MainActor
    static func owns(
        _ directory: URL, in root: URL, project: WorkspaceProject, catalog: WorkspaceCatalog
    ) -> Bool {
        !catalog.projects.contains { other in
            other.id != project.id && other.directory.pathComponents.starts(with: root.pathComponents)
                && directory.pathComponents.starts(with: other.directory.pathComponents)
        }
    }

    @MainActor
    func prepare(
        project: WorkspaceProject, catalog: WorkspaceCatalog, trees: [WorkspaceWorktree], excluding: Set<UUID>
    ) throws -> WorkspaceDispatch {
        guard (1...16).contains(tasks.count) else { throw WorkspaceLaunchError.invalidConfiguration }
        let drafts = try tasks.map { task in
            guard !excluding.contains(task.id), task.name.utf8.count <= 128,
                  !task.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !task.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !task.success.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !Ghostty.Shell.containsControlCharacters(task.name),
                  !Ghostty.Shell.containsControlCharacters(task.instruction.replacingOccurrences(of: "\n", with: "")),
                  !Ghostty.Shell.containsControlCharacters(task.success.replacingOccurrences(of: "\n", with: "")),
                  Set(task.prerequisites).count == task.prerequisites.count,
                  !task.directory.isEmpty, !task.directory.contains("\0"),
                  !task.directory.split(separator: "/").contains("..")
            else { throw WorkspaceLaunchError.invalidConfiguration }
            let tree = trees.first { $0.directory.path == task.worktree }
            guard tree?.directory.path == task.worktree else { throw WorkspaceGitError.invalidWorktree }
            let root = tree?.directory ?? project.directory
            let child = task.directory == "." ? root : URL(fileURLWithPath: task.directory, isDirectory: true, relativeTo: root).absoluteURL
            let directory = try project.sessionDirectory(child, in: catalog, worktree: tree)
            guard Self.owns(directory, in: root, project: project, catalog: catalog) else {
                throw WorkspaceLaunchError.outsideProject
            }
            let prompt = task.instruction + "\n\n" + localized("Success Criteria") + "\n" + task.success
            return WorkspaceTaskDraft(
                id: task.id, tool: task.tool, name: task.name, instruction: prompt, checkout: tree?.directory,
                workingDirectory: try WorkspaceFilesRoot(directory), prerequisites: Set(task.prerequisites)
            )
        }
        return try WorkspaceDispatch(project: project, groupID: nil, trees: trees, drafts: drafts, context: "")
    }

    func allowsReplacing(_ previous: Self?, launched: Set<UUID>) -> Bool {
        guard let previous else { return launched.isEmpty }
        return launched.allSatisfy { id in
            guard let original = previous.tasks.first(where: { $0.id == id }) else { return false }
            return tasks.first(where: { $0.id == id }) == original
        }
    }
}
