import Combine
import Foundation

struct WorkspaceProject: Identifiable, Codable, Equatable {
    let id: UUID
    var directory: URL
    var name: String
    var isCollapsed = false
    var conversations: [WorkspaceConversation]?
    var groups: [WorkspaceTaskGroup]?

    func group(_ id: UUID?) -> WorkspaceTaskGroup? {
        guard let id else { return nil }
        return groups?.first { $0.id == id }
    }
}

/// Stored with the native surface, so moving a split or undoing a close keeps
/// its membership. A shell changing directories never reassigns a session.
struct WorkspaceSession: Codable, Equatable {
    var projectID: UUID?
    var groupID: UUID?
    var order: Int?
    var lastFocused: Date?
}

/// Projects are shared between windows. Live terminals belong exclusively to
/// their native tab groups and are never retained in the catalog.
@MainActor
final class WorkspaceCatalog: ObservableObject {
    static let shared = WorkspaceCatalog(defaults: .standard)

    enum DirectoryError: LocalizedError {
        case unavailable, duplicate, storageUnavailable

        var errorDescription: String? {
            switch self {
            case .unavailable: return localized("Cannot access the project directory. Check the disk connection and directory permissions.")
            case .duplicate: return localized("This directory already belongs to another project.")
            case .storageUnavailable: return localized("Cannot write the project list.")
            }
        }
    }

    private enum StorageFailure {
        case write(Error), invalidFormat, read(Error)
    }

    var storageError: String? {
        switch storageFailure {
        case .write(let error): return localized("Cannot save the project list. \(error.localizedDescription)")
        case .invalidFormat: return localized("The project list has an invalid format. The original data was preserved.")
        case .read(let error): return localized("Cannot read the project list. The original data was preserved. \(error.localizedDescription)")
        case nil: return nil
        }
    }

    private let defaults: UserDefaults
    private let key = "TerminalWorkspaceProjects"
    private var writingCanvasNote = false

    // Note saves still notify other editors, but cannot change a service's
    // definition or owner. Do not restart the OS listener scan for them.
    var serviceChanges: AnyPublisher<Void, Never> {
        objectWillChange.filter { [weak self] in self?.writingCanvasNote == false }.eraseToAnyPublisher()
    }

    @Published private var storageFailure: StorageFailure?
    @Published private(set) var projects: [WorkspaceProject] = [] {
        didSet {
            guard storageFailure == nil else { return }
            do {
                defaults.set(try PropertyListEncoder().encode(projects), forKey: key)
            } catch {
                storageFailure = .write(error)
            }
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let stored = defaults.object(forKey: key) else { return }
        guard let data = stored as? Data else {
            storageFailure = .invalidFormat
            return
        }
        do {
            let decoded = try PropertyListDecoder().decode([WorkspaceProject].self, from: data)
            guard Set(decoded.map(\.id)).count == decoded.count else {
                storageFailure = .invalidFormat
                return
            }
            projects = decoded
        } catch {
            // Never replace an unreadable catalog with an empty list.
            storageFailure = .read(error)
        }
    }

    static func checkedDirectory(_ url: URL) throws -> URL {
        let directory = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        let files = FileManager.default
        guard url.isFileURL,
              files.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, files.isExecutableFile(atPath: directory.path) else {
            throw DirectoryError.unavailable
        }
        return directory
    }

    @discardableResult
    func add(_ url: URL) throws -> WorkspaceProject {
        guard storageFailure == nil else { throw DirectoryError.storageUnavailable }
        let directory = try Self.checkedDirectory(url)
        if let existing = projects.first(where: { $0.directory.path == directory.path }) {
            return existing
        }
        let project = WorkspaceProject(id: UUID(), directory: directory, name: directory.lastPathComponent)
        projects.append(project)
        return project
    }

    func relocate(_ id: UUID, to url: URL) throws {
        let directory = try Self.checkedDirectory(url)
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        guard !projects.contains(where: { $0.id != id && $0.directory.path == directory.path }) else {
            throw DirectoryError.duplicate
        }
        projects[index].directory = directory
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[index].name = trimmed
    }

    func setCollapsed(_ collapsed: Bool, for id: UUID) {
        guard let index = projects.firstIndex(where: { $0.id == id }),
              projects[index].isCollapsed != collapsed else { return }
        projects[index].isCollapsed = collapsed
    }

    /// Queued clicks can share a rendered header. Toggle the current value
    /// even when SwiftUI hasn't drawn the preceding click yet.
    func toggleCollapsed(for projectID: UUID, groupID: UUID? = nil) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        if let groupID {
            guard let position = projects[index].groups?.firstIndex(where: { $0.id == groupID }) else { return }
            projects[index].groups?[position].isCollapsed.toggle()
        } else {
            projects[index].isCollapsed.toggle()
        }
    }

    func move(_ id: UUID, by offset: Int) {
        guard let index = projects.firstIndex(where: { $0.id == id }),
              projects.indices.contains(index + offset) else { return }
        projects.swapAt(index, index + offset)
    }

    func remove(_ id: UUID) {
        projects.removeAll { $0.id == id }
        if self === Self.shared { WorkspaceRestore.shared?.refreshUnopened() }
    }

    func recordConversation(
        _ id: UUID, tool: WorkspaceAgent, title: String?, projectID: UUID, directory: URL,
        projectDirectory: URL? = nil, groupID: UUID? = nil, worktree: WorkspaceWorktree? = nil
    ) {
        guard storageFailure == nil, let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        let root = (worktree?.directory ?? projectDirectory ?? projects[index].directory).pathComponents
        guard directory.pathComponents.starts(with: root) else { return }
        let record = WorkspaceConversation(
            tool: tool, sessionID: id, name: title,
            subdirectory: directory.pathComponents.dropFirst(root.count).joined(separator: "/"),
            updated: Date(), groupID: projects[index].group(groupID)?.id, worktree: worktree
        )
        // Older entries might have been written under a reassigned sidebar
        // group. Repair only this conversation, in the same preferences write.
        var updated = projects
        for position in updated.indices {
            updated[position].conversations?.removeAll { $0.tool == tool && $0.sessionID == id }
        }
        var recent = updated[index].conversations ?? []
        recent.insert(record, at: 0)
        // Bound the preferences index only. CLI-owned history stays on disk.
        updated[index].conversations = Array(recent.prefix(50))
        projects = updated
    }

    func renameConversation(_ id: UUID, tool: WorkspaceAgent, projectID: UUID, to name: String?) {
        guard storageFailure == nil, let index = projects.firstIndex(where: { $0.id == projectID }),
              let position = projects[index].conversations?.firstIndex(where: { $0.tool == tool && $0.sessionID == id }),
              projects[index].conversations?[position].name != name else { return }
        projects[index].conversations?[position].name = name
    }

    func relocateConversation(
        _ requested: WorkspaceConversation, in project: WorkspaceProject, to directory: URL
    ) async throws -> WorkspaceConversation {
        guard let tree = requested.worktree else { throw WorkspaceLaunchError.directoryChanged }
        let moved = try tree.reselect(directory, in: project.directory)
        try await moved.validateGit(for: project.directory)
        guard storageFailure == nil else { throw DirectoryError.storageUnavailable }
        // The picker can stay open while another window edits or resumes this conversation.
        guard let index = projects.firstIndex(where: { $0.id == project.id && $0.directory == project.directory }),
              let row = projects[index].conversations?.firstIndex(where: { $0.id == requested.id }),
              var current = projects[index].conversations?[row],
              tree == current.worktree, current.subdirectory == requested.subdirectory else {
            throw WorkspaceLaunchError.directoryChanged
        }
        guard current.liveSurface == nil else { throw WorkspaceLaunchError.conversationInUse }
        let selected = try project.sessionDirectory(directory, in: self, worktree: moved)
        // Selecting the new root of a moved tree repairs its address. Selecting
        // a child or the existing root explicitly changes the starting folder.
        if moved.directory.path == tree.directory.path || selected.path != moved.directory.path {
            let relative = selected.pathComponents.dropFirst(moved.directory.pathComponents.count)
            current.subdirectory = relative.joined(separator: "/")
        }
        current.worktree = moved
        projects[index].conversations?[row] = current
        return current
    }
}

extension WorkspaceCatalog {
    func restoreGroups(from snapshot: WorkspaceSnapshot) throws {
        guard storageFailure == nil else { throw DirectoryError.storageUnavailable }
        let merged = try snapshot.merging(into: projects)
        if merged != projects { projects = merged }
        if storageFailure != nil { throw DirectoryError.storageUnavailable }
    }

    @discardableResult
    func saveGroup(in projectID: UUID, name: String, editing group: WorkspaceTaskGroup? = nil) throws -> UUID {
        guard storageFailure == nil else { throw DirectoryError.storageUnavailable }
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { throw WorkspaceGroupError.changed }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw WorkspaceGroupError.empty }
        var groups = projects[index].groups ?? []
        guard !groups.contains(where: { $0.id != group?.id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame })
        else { throw WorkspaceGroupError.duplicate }
        let id = group?.id ?? UUID()
        if let group {
            guard let position = groups.firstIndex(where: { $0.id == group.id && $0.name == group.name }) else {
                throw WorkspaceGroupError.changed
            }
            groups[position].name = trimmed
        } else {
            groups.append(WorkspaceTaskGroup(id: id, name: trimmed))
        }
        projects[index].groups = groups
        return id
    }

    func setCanvasNote(_ note: String, for id: UUID) {
        guard storageError == nil,
              let project = projects.firstIndex(where: { $0.group(id) != nil }),
              let group = projects[project].groups?.firstIndex(where: { $0.id == id }),
              projects[project].groups?[group].note != note else { return }
        writingCanvasNote = true
        defer { writingCanvasNote = false }
        projects[project].groups?[group].note = note
    }

    func setGroupCollapsed(_ collapsed: Bool, in projectID: UUID, groupID: UUID) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }),
              let position = projects[index].groups?.firstIndex(where: { $0.id == groupID }),
              projects[index].groups?[position].isCollapsed != collapsed else { return }
        projects[index].groups?[position].isCollapsed = collapsed
    }

    func dissolveGroup(in projectID: UUID, groupID: UUID) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        var project = projects[index]
        project.groups?.removeAll { $0.id == groupID }
        if var history = project.conversations {
            for position in history.indices where history[position].groupID == groupID {
                history[position].groupID = nil
            }
            project.conversations = history
        }
        projects[index] = project
    }

    func moveConversation(_ id: UUID, tool: WorkspaceAgent, in projectID: UUID, to groupID: UUID?) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }),
              let position = projects[index].conversations?.firstIndex(where: { $0.tool == tool && $0.sessionID == id })
        else { return }
        projects[index].conversations?[position].groupID = projects[index].group(groupID)?.id
    }
}
