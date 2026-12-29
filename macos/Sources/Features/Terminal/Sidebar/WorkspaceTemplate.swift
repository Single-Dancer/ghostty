import Combine
import Foundation

/// Templates copy only the selected project's layout. Conversation IDs, commands
/// and terminal input do not belong in a reusable launch configuration.
struct WorkspaceTemplate: Codable, Identifiable {
    let id: UUID
    let name: String
    let projectID: UUID
    let directory: URL
    let layout: WorkspaceSnapshot
    let agents: [UUID: WorkspaceAgent]
    let serviceIDs: [UUID]
    let dependencies: [UUID: [UUID]]?
    private let projectIdentity: String
    private let paneIdentities: [UUID: String]

    @MainActor
    init(draft: WorkspaceTemplateDraft, project: WorkspaceProject, catalog: WorkspaceCatalog) throws {
        id = UUID()
        name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        projectID = project.id
        directory = project.directory
        layout = draft.layout
        agents = draft.agents
        serviceIDs = draft.services
        dependencies = draft.dependencies.isEmpty ? nil : draft.dependencies
        projectIdentity = try WorkspaceFilesRoot(directory).persistentIdentity
        var identities = [UUID: String]()
        for pane in layout.panes {
            identities[pane.id] = try WorkspaceFilesRoot(pane.directory).persistentIdentity
        }
        paneIdentities = identities
        _ = try orderedServices()
        _ = try checkedRoot(in: catalog)
    }

    @MainActor
    func checkedRoot(in catalog: WorkspaceCatalog) throws -> WorkspaceFilesRoot {
        try layout.validate()
        let panes = layout.panes
        guard !name.isEmpty, !Ghostty.Shell.containsControlCharacters(name),
              Set(serviceIDs).count == serviceIDs.count, Set(agents.keys).isSubset(of: Set(panes.map(\.id))),
              layout.projects.isEmpty else { throw WorkspaceTemplateError.invalid }
        guard catalog.storageError == nil else { throw WorkspaceCatalog.DirectoryError.storageUnavailable }
        guard let project = catalog.projects.first(where: { $0.id == projectID }),
              project.directory.path == directory.path else { throw WorkspaceLaunchError.directoryChanged }
        let root = try WorkspaceFilesRoot(project.sessionDirectory(nil))
        try Self.validate(root, saved: projectIdentity)
        for pane in panes {
            guard pane.session.projectID == project.id, pane.agent == nil,
                  project.group(pane.session.groupID)?.id == pane.session.groupID,
                  pane.checkout == nil || (pane.checkout?.projectID == project.id &&
                      pane.checkout?.projectDirectory.path == directory.path) else { throw WorkspaceTemplateError.invalid }
            let target = try project.sessionDirectory(pane.directory, worktree: pane.checkout?.worktree)
            try Self.validate(WorkspaceFilesRoot(target), saved: paneIdentities[pane.id])
        }
        return root
    }

    private static func validate(_ root: WorkspaceFilesRoot, saved: String?) throws {
        // Older templates saved the full device-based identity. Only accept
        // an exact match, since they have no volume UUID to check after a move.
        if saved == root.statIdentity { return }
        guard try root.persistentIdentity == saved else { throw WorkspaceLaunchError.directoryChanged }
    }
}

struct WorkspaceTemplateDraft {
    var name = ""
    var services: [UUID] = []
    var dependencies = [UUID: [UUID]]()
    private(set) var source: UUID?
    private(set) var layout: WorkspaceSnapshot
    var agents = [UUID: WorkspaceAgent]()

    init(project: WorkspaceProject, snapshot: WorkspaceSnapshot? = nil) {
        source = snapshot?.id
        var tabs: [WorkspaceSnapshot.Tab] = []
        var selected = 0
        if let snapshot {
            for (index, tab) in snapshot.tabs.enumerated() {
                guard let root = tab.root.scoped(to: project.id, agents: &agents),
                      let first = root.panes.first else { continue }
                if index == snapshot.selectedTab { selected = tabs.count }
                let focused = root.panes.contains { $0.id == tab.focused } ? tab.focused : first.id
                let complete = root.panes.count == tab.root.panes.count
                tabs.append(.init(title: complete ? tab.title : nil, color: tab.color, root: root,
                                  focused: focused, zoomed: complete ? tab.zoomed : nil))
            }
        } else {
            let pane = WorkspaceSnapshot.Pane(id: UUID(), title: nil, directory: project.directory,
                                              session: .init(projectID: project.id), checkout: nil, agent: nil)
            tabs = [.init(title: nil, color: .none, root: .pane(pane), focused: pane.id, zoomed: nil)]
        }
        let paths = Set(tabs.flatMap { $0.root.panes.map { $0.directory.path } })
        layout = WorkspaceSnapshot(id: UUID(), name: snapshot?.name ?? "", created: Date(),
                                   selectedTab: selected, tabs: tabs, projects: [],
                                   repositories: snapshot?.repositories.filter { paths.contains($0.key) } ?? [:])
    }
}

private extension WorkspaceSnapshot.Node {
    func scoped(to project: UUID, agents: inout [UUID: WorkspaceAgent]) -> Self? {
        switch self {
        case .pane(let pane):
            guard pane.session.projectID == project else { return nil }
            if pane.agent?.projectID == project { agents[pane.id] = pane.agent?.tool }
            return .pane(.init(id: pane.id, title: pane.title, directory: pane.directory,
                               session: pane.session, checkout: pane.checkout, agent: nil))
        case .split(let direction, let ratio, let left, let right):
            let first = left.scoped(to: project, agents: &agents)
            let second = right.scoped(to: project, agents: &agents)
            if let first, let second { return .split(direction, ratio, first, second) }
            return first ?? second
        }
    }
}

enum WorkspaceTemplateError: LocalizedError {
    case duplicate, invalid, storage, changed
    case partial(Int, String, Error)

    var errorDescription: String? {
        switch self {
        case .duplicate: return localized("Choose a different template name.")
        case .invalid: return localized("Check the template name, project and task groups.")
        case .storage: return localized("Cannot read launch templates. The original data was preserved.")
        case .changed: return localized("The launch plan is no longer valid. Review the template again.")
        case .partial(let count, let name, let error):
            return localized("Window opened. Started \(count) services before “\(name)” failed. Check Project Commands.") +
                "\n" + error.localizedDescription
        }
    }
}

@MainActor
final class WorkspaceTemplateStore: ObservableObject {
    static let shared = WorkspaceTemplateStore(defaults: .standard)
    static let key = "TerminalWorkspaceTemplates"
    private let defaults: UserDefaults
    private(set) var unreadable = false
    @Published private(set) var templates: [WorkspaceTemplate] = []

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let value = defaults.object(forKey: Self.key) else { return }
        guard let data = value as? Data,
              let saved = try? PropertyListDecoder().decode([WorkspaceTemplate].self, from: data),
              Set(saved.map(\.id)).count == saved.count,
              saved.allSatisfy({ (try? $0.orderedServices()) != nil }) else {
            unreadable = true
            return
        }
        templates = saved
    }

    func insert(_ template: WorkspaceTemplate) throws {
        guard !templates.contains(where: {
            $0.id == template.id || ($0.projectID == template.projectID &&
                $0.name.caseInsensitiveCompare(template.name) == .orderedSame)
        }) else { throw WorkspaceTemplateError.duplicate }
        try save([template] + templates)
    }

    func remove(_ id: UUID) throws {
        try save(templates.filter { $0.id != id })
    }

    private func save(_ updated: [WorkspaceTemplate]) throws {
        guard !unreadable else { throw WorkspaceTemplateError.storage }
        defaults.set(try PropertyListEncoder().encode(updated), forKey: Self.key)
        templates = updated
    }
}
