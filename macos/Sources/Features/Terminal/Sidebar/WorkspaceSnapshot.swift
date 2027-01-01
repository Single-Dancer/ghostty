import AppKit
import Combine

/// Decoding a native SurfaceView starts a PTY. Snapshot data must be safe to
/// list, inspect and discard without starting processes or replaying input.
struct WorkspaceSnapshot: Codable, Identifiable {
    typealias Tree = SplitTree<Ghostty.SurfaceView>

    let id: UUID
    let name: String
    let created: Date
    let selectedTab: Int
    let tabs: [Tab]
    let projects: [Project]
    let repositories: [String: Repository]
    var canvas: WorkspaceCanvasLayout?

    struct Project: Codable {
        let id: UUID
        let directory: URL
        let name: String
        let groups: [WorkspaceTaskGroup]
    }

    struct Repository: Codable, Equatable {
        let root: URL
        let identity: WorkspaceCheckoutIdentity
        let head: String
    }

    struct Tab: Codable {
        let title: String?
        let color: TerminalTabColor
        let root: Node
        let focused: UUID
        let zoomed: Tree.Path?
    }

    indirect enum Node: Codable {
        case pane(Pane)
        case split(Tree.Direction, Double, Node, Node)

        var panes: [Pane] {
            switch self {
            case .pane(let pane): return [pane]
            case .split(_, _, let left, let right): return left.panes + right.panes
            }
        }

        func validate() throws {
            guard case .split(_, let ratio, let left, let right) = self else { return }
            guard ratio > 0, ratio < 1 else { throw WorkspaceSnapshotError.invalid }
            try left.validate()
            try right.validate()
        }
    }

    struct Pane: Codable, Identifiable {
        let id: UUID
        let title: String?
        let directory: URL
        let session: WorkspaceSession
        let checkout: WorkspaceCheckout?
        let agent: Agent?
        var persistent: WorkspacePersistentSession?
        var deferred: DeferredReference?
    }

    // A copy of an unstarted external session must still go through the
    // workspace checks. Never copy the original pane's execution binding.
    struct DeferredReference: Codable {
        let conversation: UUID?
        let proof: WorkspacePersistentProof?
        let directory: WorkspaceRestoreDirectory?
    }

    struct Agent: Codable {
        let tool: WorkspaceAgent
        let projectID: UUID?
        let groupID: UUID?
        let sessionID: UUID?
    }

    var panes: [Pane] { tabs.flatMap { $0.root.panes } }

    func validate() throws {
        guard tabs.indices.contains(selectedTab), Set(panes.map(\.id)).count == panes.count,
              Set(projects.map(\.id)).count == projects.count else { throw WorkspaceSnapshotError.invalid }
        let saved = panes.compactMap(\.persistent)
        guard Set(saved.map(\.id)).count == saved.count,
              panes.allSatisfy({ $0.agent == nil || $0.persistent == nil }) else { throw WorkspaceSnapshotError.invalid }
        for tab in tabs {
            try tab.root.validate()
            guard tab.root.panes.contains(where: { $0.id == tab.focused }) else { throw WorkspaceSnapshotError.invalid }
        }
    }

    // Other windows share the live catalog. Never revert their names, groups,
    // sort order or conversation history to values from an earlier snapshot.
    @MainActor
    func merging(into current: [WorkspaceProject]) throws -> [WorkspaceProject] {
        var result = current
        for saved in projects {
            guard let index = result.firstIndex(where: { $0.id == saved.id }) else {
                guard !result.contains(where: { $0.directory.path == saved.directory.path }) else {
                    throw WorkspaceCatalog.DirectoryError.duplicate
                }
                let directory = try WorkspaceCatalog.checkedDirectory(saved.directory)
                guard directory.path == saved.directory.path else { throw WorkspaceLaunchError.directoryChanged }
                result.append(WorkspaceProject(id: saved.id, directory: directory, name: saved.name, groups: saved.groups))
                continue
            }
            guard result[index].directory.path == saved.directory.path else { throw WorkspaceLaunchError.directoryChanged }
            var groups = result[index].groups ?? []
            for group in saved.groups where !groups.contains(where: { $0.id == group.id }) {
                guard !groups.contains(where: { $0.name.caseInsensitiveCompare(group.name) == .orderedSame }) else {
                    throw WorkspaceGroupError.duplicate
                }
                groups.append(group)
                result[index].groups = groups
            }
        }
        return result
    }
}

enum WorkspaceSnapshotError: LocalizedError {
    case duplicate, invalid, missingDirectory, windowUnavailable, partialRestore, storageUnavailable

    var errorDescription: String? {
        switch self {
        case .duplicate: return localized("Choose a different snapshot name.")
        case .invalid: return localized("The saved workspace layout cannot be restored.")
        case .missingDirectory: return localized("A terminal has not reported its directory. Check the sessions in this window and try again.")
        case .windowUnavailable: return localized("The original window is no longer available.")
        case .partialRestore: return localized("Could not restore all tabs. Check the windows that opened before trying again.")
        case .storageUnavailable: return localized("Cannot read workspace snapshots. The original data was preserved.")
        }
    }
}

@MainActor
final class WorkspaceSnapshotStore: ObservableObject {
    static let shared = WorkspaceSnapshotStore(defaults: .standard)
    static let key = "TerminalWorkspaceSnapshots"
    private let defaults: UserDefaults
    @Published private(set) var snapshots: [WorkspaceSnapshot] = []
    private(set) var unreadable = false

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let value = defaults.object(forKey: Self.key) else { return }
        guard let data = value as? Data,
              let decoded = try? PropertyListDecoder().decode([WorkspaceSnapshot].self, from: data),
              Set(decoded.map(\.id)).count == decoded.count else {
            unreadable = true
            return
        }
        snapshots = decoded
    }

    func insert(_ snapshot: WorkspaceSnapshot) throws {
        try snapshot.validate()
        guard !snapshot.name.isEmpty,
              !snapshots.contains(where: { $0.id == snapshot.id || $0.name.caseInsensitiveCompare(snapshot.name) == .orderedSame })
        else { throw WorkspaceSnapshotError.duplicate }
        try save([snapshot] + snapshots)
    }

    func remove(_ id: UUID) throws {
        try save(snapshots.filter { $0.id != id })
    }

    private func save(_ values: [WorkspaceSnapshot]) throws {
        guard !unreadable else { throw WorkspaceSnapshotError.storageUnavailable }
        defaults.set(try PropertyListEncoder().encode(values), forKey: Self.key)
        snapshots = values
    }
}
