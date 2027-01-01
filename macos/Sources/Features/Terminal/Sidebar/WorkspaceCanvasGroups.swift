import Foundation

extension WorkspaceSection {
    /// The visible rows may omit a collapsed project, its groups, or the whole sidebar.
    @MainActor
    var canvasGroups: [WorkspaceCanvasGroup] {
        let grouped = groupedEntries()
        var result = [WorkspaceCanvasGroup]()
        for group in project?.groups ?? [] {
            guard let entries = grouped[group.id], !entries.isEmpty else { continue }
            result.append(.init(members: entries.map(\.id), note: group.note == nil ? nil : group.id, task: group))
        }
        if let ungrouped = grouped[nil] {
            result.append(.init(members: ungrouped.map(\.id)))
        }
        return result
    }
}

extension WorkspaceCanvasGroup {
    static func movingIDs(_ selection: Set<UUID>, in groups: [Self]) -> Set<UUID> {
        var moving = selection
        for group in groups where group.members.count > 1 {
            guard let note = group.note, selection.isSuperset(of: group.members) else { continue }
            moving.insert(note)
        }
        return moving
    }
}

extension WorkspaceCanvas {
    var movingIDs: Set<UUID> {
        guard selection.count > 1 else { return selection }
        return WorkspaceCanvasGroup.movingIDs(selection, in: sections.flatMap(\.canvasGroups))
    }

    func selectGroup() {
        guard let surface = selected, let section = selectedSection,
              let group = section.project?.group(surface.workspaceSession.groupID),
              let members = section.groupedEntries()[group.id] else { return }
        selection = Set(members.map(\.id))
        if group.note != nil { selection.insert(group.id) }
        endpoint = surface.id
        model?.objectWillChange.send()
        restoreBrowsingFocus()
    }
}
