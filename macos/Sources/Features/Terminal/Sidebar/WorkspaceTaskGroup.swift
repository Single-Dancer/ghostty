import Foundation

struct WorkspaceTaskGroup: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var isCollapsed = false
    var note: String?
}

enum WorkspaceGroupError: LocalizedError {
    case empty, duplicate, changed

    var errorDescription: String? {
        switch self {
        case .empty: return localized("Enter a task group name.")
        case .duplicate: return localized("A task group with this name already exists in the project. Choose a different name.")
        case .changed: return localized("The project or task group changed. Select it again.")
        }
    }
}

struct WorkspaceGroupRequest: Identifiable {
    let id = UUID()
    let project: WorkspaceProject
    var group: WorkspaceTaskGroup?
    var selected: Set<UUID> = []
}

struct WorkspaceSessionRequest: Identifiable {
    let id = UUID()
    let project: WorkspaceProject
    var groupID: UUID?
    var separateWorktree = false
    var persistent = false
}

extension WorkspaceSection {
    /// Undo can bring back a surface after its group was dissolved in another window.
    @MainActor
    func groupedEntries() -> [UUID?: [Entry]] {
        let ids = Set(project?.groups?.map(\.id) ?? [])
        return Dictionary(grouping: entries) { entry in
            entry.surface.workspaceSession.groupID.flatMap { ids.contains($0) ? $0 : nil }
        }
    }

    /// Orders are local to each group. Append incoming members in the order
    /// shown in the sidebar, including rows with no explicit order yet.
    @MainActor
    @discardableResult
    func moveMembers(_ ids: Set<UUID>, to groupID: UUID?) -> [Ghostty.SurfaceView] {
        guard !ids.isEmpty, let project, project.group(groupID)?.id == groupID else { return [] }
        let grouped = groupedEntries()
        let sources: [UUID?] = (project.groups ?? []).map(\.id) + [nil]
        let incoming = sources.filter { $0 != groupID }
            .flatMap { grouped[$0] ?? [] }
            .filter { ids.contains($0.id) }
            .map(\.surface)
        guard !incoming.isEmpty else { return [] }
        let existing = grouped[groupID] ?? []
        for (order, entry) in existing.enumerated() {
            entry.surface.workspaceSession.order = order
        }
        for (index, surface) in incoming.enumerated() {
            var session = surface.workspaceSession
            session.groupID = groupID
            session.order = existing.count + index
            surface.workspaceSession = session
        }
        return incoming
    }
}

extension TerminalSidebarModel {
    func saveGroup(_ request: WorkspaceGroupRequest, name: String, selected: Set<UUID>) throws {
        let catalog = WorkspaceCatalog.shared
        let projectID = request.project.id
        let id = try catalog.saveGroup(in: projectID, name: name, editing: request.group)
        if let section = workspaceSections(in: catalog).first(where: { $0.id == projectID }) {
            let members = section.entries.filter { $0.surface.workspaceSession.groupID == id }
            let removed = Set(members.map(\.id)).subtracting(selected)
            let changed = section.moveMembers(removed, to: nil) + section.moveMembers(selected, to: id)
            for surface in changed { surface.updateLaunchGroup(in: catalog) }
            if !changed.isEmpty { objectWillChange.send() }
        }
        catalog.setCollapsed(false, for: projectID)
        catalog.setGroupCollapsed(false, in: projectID, groupID: id)
    }

    func assignGroup(_ surface: Ghostty.SurfaceView, to groupID: UUID?) {
        let catalog = WorkspaceCatalog.shared
        guard let projectID = surface.workspaceSession.projectID,
              let section = workspaceSections(in: catalog).first(where: { $0.id == projectID }),
              !section.moveMembers([surface.id], to: groupID).isEmpty else { return }
        surface.updateLaunchGroup(in: catalog)
        if let groupID { catalog.setGroupCollapsed(false, in: projectID, groupID: groupID) }
        objectWillChange.send()
    }

    func dissolveGroup(_ group: WorkspaceTaskGroup, in project: WorkspaceProject) {
        // A hidden sidebar has no visible tabs. Use AppKit's native order once
        // per window, so two windows never share the same ordering counter.
        let catalog = WorkspaceCatalog.shared
        for controller in TerminalController.all {
            let tabs = controller.window?.tabGroup?.windows.compactMap {
                ($0.windowController as? TerminalController)?.sidebar.current
            } ?? [controller.sidebar.current]
            guard tabs.first === controller.sidebar.current,
                  let section = workspaceSections(in: catalog, tabs: tabs).first(where: { $0.id == project.id })
            else { continue }
            let members = section.entries.filter { $0.surface.workspaceSession.groupID == group.id }
            section.moveMembers(Set(members.map(\.id)), to: nil)
        }
        catalog.dissolveGroup(in: project.id, groupID: group.id)
    }
}
