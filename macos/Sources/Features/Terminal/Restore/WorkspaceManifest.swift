import AppKit

struct WorkspaceManifest: Codable {
    typealias State = TerminalRestorableState.InternalState<WorkspacePaneRecord>

    struct Tab: Codable, Identifiable {
        let id: UUID
        var state: State
    }

    struct Group: Codable, Identifiable {
        let id: UUID
        var tabs: [Tab]
        var selected: UUID
        var frame: CGRect
        var screen: CGRect
        var display: UInt32?
        var canvas: WorkspaceCanvasLayout?
        var browsing: Bool
        var target: UUID?
        var light: Bool?

        func placement(on visible: CGRect, sameDisplay: Bool) -> CGRect {
            guard !visible.isEmpty else { return frame }
            let width = min(visible.width, max(320, frame.width))
            let height = min(visible.height, max(160, frame.height))
            var origin = frame.origin
            if !sameDisplay, !screen.isEmpty {
                origin.x = visible.minX + (frame.midX - screen.minX) / screen.width * visible.width - width / 2
                origin.y = visible.minY + (frame.midY - screen.minY) / screen.height * visible.height - height / 2
            }
            return CGRect(x: max(visible.minX, min(visible.maxX - width, origin.x)),
                          y: max(visible.minY, min(visible.maxY - height, origin.y)), width: width, height: height)
        }

        func keeping(_ include: (WorkspacePaneRecord) -> Bool) -> Self? {
            var copy = self
            copy.tabs = tabs.compactMap { original in
                var tab = original
                for pane in original.state.surfaceTree where !include(pane) {
                    tab.state.surfaceTree = tab.state.surfaceTree.removing(.leaf(view: pane))
                }
                guard let first = tab.state.surfaceTree.first else { return nil }
                if !tab.state.surfaceTree.contains(where: { $0.id.uuidString == tab.state.focusedSurface }) {
                    tab.state.focusedSurface = first.id.uuidString
                }
                return tab
            }
            guard let first = copy.tabs.first else { return nil }
            if !copy.tabs.contains(where: { $0.id == selected }) { copy.selected = first.id }
            return copy
        }
    }

    /// A separate checksum protects membership even if the most recent layout
    /// is unreadable. Missing IDs are explicit closures, never candidates for replay.
    struct Ownership: Codable, Equatable {
        struct Location: Codable, Equatable {
            let group: UUID
            let tab: UUID
            let binding: UUID
            let project: UUID?
        }
        var locations = [UUID: Location]()
        var parked = Set<UUID>()
        var parkedPanes: Set<UUID>?
        var eligible = true
    }

    var groups = [Group]()
    var parked = Set<UUID>()
    var parkedPanes: Set<UUID>?
    var eligible = true
    var front: UUID?

    mutating func invalidateAutomaticOpening() {
        eligible = false
        front = nil
        // A later switch back to "always" must not revive old windows.
        let parkedIDs = parkedPositions
        groups = groups.compactMap { group in group.keeping { parkedIDs.contains($0.id) } }
    }

    var visible: [Group] {
        let hidden = parkedPositions
        guard !hidden.isEmpty else { return groups }
        return groups.compactMap { group in group.keeping { !hidden.contains($0.id) } }
    }

    func ownership() throws -> Ownership {
        var index = Ownership(parked: parked, parkedPanes: parkedPanes, eligible: eligible)
        var ids = Set<UUID>()
        var bindings = Set<UUID>()
        for group in groups {
            guard ids.insert(group.id).inserted, group.tabs.contains(where: { $0.id == group.selected }) else {
                throw WorkspaceRestoreError.invalid
            }
            for tab in group.tabs {
                let state = tab.state
                guard ids.insert(tab.id).inserted, state.sidebarMode == .workspace,
                      let root = state.surfaceTree.root, state.canvas == nil,
                      state.surfaceTree.contains(where: { $0.id.uuidString == state.focusedSurface }) else {
                    throw WorkspaceRestoreError.invalid
                }
                try root.validateRestore(ids: &ids)
                for pane in state.surfaceTree {
                    guard let binding = pane.binding, bindings.insert(binding).inserted, let kind = pane.kind,
                          (kind == .agent) == (pane.agent != nil),
                          (kind == .persistent) == (pane.workspacePersistent != nil),
                          pane.directory == nil || pane.directory?.path == pane.pwd else {
                        throw WorkspaceRestoreError.invalid
                    }
                    index.locations[pane.id] = .init(group: group.id, tab: tab.id, binding: binding,
                                                     project: pane.workspaceSession?.projectID)
                }
            }
        }
        let positions = parkedPositions
        guard positions.isSubset(of: Set(index.locations.keys)),
              Set(positions.compactMap { index.locations[$0]?.project }) == parked,
              positions.allSatisfy({ index.locations[$0]?.project != nil }),
              front == nil || groups.contains(where: { $0.id == front }) else { throw WorkspaceRestoreError.invalid }
        return index
    }

    // Codable represents UUID-keyed dictionaries and sets as arrays. A
    // decode changes their iteration order even if no card or pane moved.
    func matches(_ previous: Self, encoded: Data, using encoder: PropertyListEncoder) throws -> Bool {
        guard previous.parked == parked, previous.parkedPanes == parkedPanes,
              previous.groups.count == groups.count else { return false }
        var comparable = previous
        comparable.parked = parked
        comparable.parkedPanes = parkedPanes
        for index in groups.indices {
            guard previous.groups[index].canvas == groups[index].canvas else { return false }
            comparable.groups[index].canvas = groups[index].canvas
        }
        return try encoder.encode(comparable) == encoded
    }

    func fallback(to current: Ownership) throws -> Self {
        let old = try ownership()
        var copy = self
        copy.groups = groups.compactMap { group in
            guard var retained = group.keeping({ current.locations[$0.id] == old.locations[$0.id] }) else { return nil }
            // A later save must not turn an older directory or tmux proof
            // back into launch authority when the latest layout was damaged.
            for index in retained.tabs.indices {
                let tree = retained.tabs[index].state.surfaceTree
                retained.tabs[index].state.surfaceTree = tree.mappingLeaves {
                    WorkspacePaneRecord(layoutOf: $0, binding: $0.binding)
                }
            }
            return retained
        }
        copy.parked = current.parked
        copy.parkedPanes = current.parkedPanes
        let retained = Set(copy.groups.flatMap(\.tabs).flatMap { $0.state.surfaceTree.map(\.id) })
        copy.parkedPanes = copy.parkedPositions.intersection(retained)
        copy.parked = Set(copy.parkedPositions.compactMap { current.locations[$0]?.project })
        copy.eligible = current.eligible
        if !copy.groups.contains(where: { $0.id == front }) { copy.front = nil }
        return copy
    }
}

enum WorkspaceRestoreError: LocalizedError {
    case invalid, unavailable, incompatible, stale, uncertain

    var errorDescription: String? {
        switch self {
        case .invalid, .incompatible, .stale: return localized("The saved workspace layout cannot be restored.")
        case .unavailable: return localized("Could not start this session safely.")
        case .uncertain: return localized("The previous launch could not be verified. It will not be repeated.")
        }
    }
}

extension WorkspaceManifest.Tab {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        state = try container.decode(WorkspaceManifest.State.self, forKey: .state)
        state.surfaceTree = state.surfaceTree.sanitizingRestoreGeometry()
    }
}
