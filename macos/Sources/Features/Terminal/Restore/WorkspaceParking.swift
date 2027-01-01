import Foundation

extension WorkspaceManifest {
    // Earlier manifests parked whole projects. Freeze the exact positions
    // before a newly created session can join a previously parked project.
    var parkedPositions: Set<UUID> {
        if let parkedPanes { return parkedPanes }
        guard !parked.isEmpty else { return [] }
        return Set(groups.flatMap(\.tabs).flatMap { tab in
            tab.state.surfaceTree.filter { $0.workspaceSession?.projectID.map(parked.contains) == true }.map(\.id)
        })
    }

    mutating func park(_ project: UUID, panes: Set<UUID>) throws {
        let index = try ownership()
        guard !panes.isEmpty, panes.allSatisfy({ index.locations[$0]?.project == project }) else {
            throw WorkspaceRestoreError.stale
        }
        parkedPanes = parkedPositions.union(panes)
        parked.insert(project)
    }

    mutating func takeBack(_ project: UUID, liveGroups: Set<UUID>? = nil) throws -> Set<UUID> {
        guard parked.contains(project) else { return [] }
        let index = try ownership()
        let returned = parkedPositions.filter { index.locations[$0]?.project == project }
        parkedPanes = parkedPositions.subtracting(returned)
        parked.remove(project)
        if parked.isEmpty { parkedPanes = nil }
        if let liveGroups {
            // Keep a missing native callback's siblings dormant. The returned
            // panes can move to a new window but must not adopt the old group.
            for index in groups.indices where !liveGroups.contains(groups[index].id) {
                let original = groups[index]
                guard let remaining = original.keeping({ !returned.contains($0.id) }),
                      let taken = original.keeping({ returned.contains($0.id) }) else { continue }
                groups[index] = remaining
                let tabs = taken.tabs.map { Tab(id: UUID(), state: $0.state) }
                let selected = taken.tabs.firstIndex { $0.id == taken.selected } ?? 0
                groups.append(Group(id: UUID(), tabs: tabs, selected: tabs[selected].id,
                                    frame: taken.frame, screen: taken.screen, display: taken.display,
                                    canvas: taken.canvas, browsing: false))
            }
        }
        return returned
    }

    mutating func merge(_ live: [Group], managed: Set<UUID>) {
        let hidden = parkedPositions
        var result = live
        let tabIDs = Set(live.flatMap(\.tabs).map(\.id))
        for previous in groups {
            guard let index = result.firstIndex(where: { $0.id == previous.id }) else {
                if !managed.contains(previous.id) {
                    result.append(previous)
                } else if !hidden.isEmpty, var parked = previous.keeping({ hidden.contains($0.id) }) {
                    parked.avoidCollisions(with: tabIDs)
                    result.append(parked)
                }
                continue
            }
            if !hidden.isEmpty {
                result[index].keepParked(from: previous, hidden: hidden, tabIDs: tabIDs)
            }
        }
        groups = result
    }
}

private extension WorkspaceManifest.Group {
    mutating func avoidCollisions(with tabIDs: Set<UUID>) {
        for index in tabs.indices where tabIDs.contains(tabs[index].id) {
            let tab = tabs[index]
            let replacement = UUID()
            if selected == tab.id { selected = replacement }
            tabs[index] = .init(id: replacement, state: tab.state)
        }
    }

    mutating func keepParked(from saved: Self, hidden: Set<UUID>, tabIDs: Set<UUID>) {
        guard let parked = saved.keeping({ hidden.contains($0.id) }) else { return }
        let visible = saved.keeping { !hidden.contains($0.id) }
        for tab in parked.tabs {
            guard let original = saved.tabs.first(where: { $0.id == tab.id }) else { continue }
            if let index = tabs.firstIndex(where: { $0.id == tab.id }),
               let old = visible?.tabs.first(where: { $0.id == tab.id }),
               tabs[index].restoreSiblings(from: original, matching: old) { continue }
            // When the old slot changed or moved, do not replace its new contents.
            if tabIDs.contains(tab.id) {
                tabs.append(.init(id: UUID(), state: tab.state))
            } else {
                let before = saved.tabs.prefix { $0.id != tab.id }.map(\.id)
                let position = tabs.lastIndex { before.contains($0.id) }.map { $0 + 1 } ?? 0
                tabs.insert(tab, at: position)
            }
        }
        guard let board = saved.canvas else { return }
        let notes = Set(parked.tabs.flatMap { $0.state.surfaceTree.compactMap { $0.workspaceSession?.groupID } })
        var combined = canvas ?? board
        for (id, frame) in board.frames where hidden.contains(id) || notes.contains(id) {
            if combined.frames[id] == nil {
                combined.frames[id] = frame
                if board.resized.contains(id) { combined.resized.insert(id) }
            }
        }
        canvas = combined
    }
}

private extension WorkspaceManifest.Tab {
    mutating func restoreSiblings(from original: Self, matching visible: Self) -> Bool {
        var fresh = [UUID: WorkspacePaneRecord]()
        for pane in state.surfaceTree { fresh[pane.id] = pane }
        // Compare the projected topology using the live objects. This includes
        // divider edits, but ignores a new title, directory or focused sibling.
        let projected = visible.state.surfaceTree.mappingLeaves { fresh[$0.id] ?? $0 }
        guard projected.root == state.surfaceTree.root, projected.zoomed == state.surfaceTree.zoomed else { return false }
        state.surfaceTree = original.state.surfaceTree.mappingLeaves { fresh[$0.id] ?? $0 }
        return true
    }
}
