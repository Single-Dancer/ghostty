import AppKit
import GhosttyKit

/// The leaf keys are also the on-disk v5/v7 SurfaceView keys. Decoding this
/// type has no dependency on NSApp, a mounted volume or a running terminal.
final class WorkspacePaneRecord: Codable, Identifiable {
    enum Kind: String, Codable { case shell, layout, agent, persistent }

    let uuid: UUID
    var id: UUID { uuid }
    let pwd: String?
    let title: String?
    let isUserSetTitle: Bool?
    let workspaceSession: WorkspaceSession?
    let workspaceCheckout: WorkspaceCheckout?
    let workspacePersistent: WorkspacePersistentSession?
    let persistentProof: WorkspacePersistentProof?
    let agent: WorkspaceSnapshot.Agent?
    let kind: Kind?
    let directory: WorkspaceRestoreDirectory?
    let binding: UUID?

    // AppKit archives predate persistent ownership. They can describe a
    // position, but cannot authorize an action, even when extra keys exist.
    init(layoutOf pane: WorkspacePaneRecord, binding: UUID? = nil) {
        uuid = pane.id
        pwd = pane.pwd
        // Older tmux records encoded only overrides and omitted the title flag.
        isUserSetTitle = pane.isUserSetTitle ?? (pane.workspacePersistent != nil && pane.title != nil)
        title = isUserSetTitle == true ? pane.title : nil
        workspaceSession = pane.workspaceSession
        workspaceCheckout = pane.workspaceCheckout
        workspacePersistent = pane.workspacePersistent
        persistentProof = nil
        agent = nil
        kind = workspacePersistent == nil ? .layout : .persistent
        directory = nil
        self.binding = binding
    }

    @MainActor
    init(_ surface: Ghostty.SurfaceView, workspace: Bool) {
        uuid = surface.id
        let active = surface.workspaceAgent
        let reported = workspace ? active?.directory.path ?? surface.pwd : surface.pwd
        let evidence = surface.pendingWorkspaceLaunch?.restoration?.directory ?? surface.restoreDirectory
        if workspace, let reported, let evidence, evidence.path == WorkspaceRestoreDirectory.physicalPath(reported) {
            pwd = evidence.path
            directory = evidence
        } else {
            pwd = reported
            directory = nil
        }
        workspaceSession = surface.workspaceSession == WorkspaceSession() ? nil : surface.workspaceSession
        workspaceCheckout = surface.workspaceCheckout
        workspacePersistent = surface.workspacePersistent
        title = workspace || workspacePersistent != nil ? surface.titleOverride : surface.title
        isUserSetTitle = surface.titleOverride != nil
        let previous = surface.pendingWorkspaceLaunch?.restoration
        persistentProof = workspace ? surface.persistentTTY?.proof ?? previous?.persistentProof : nil
        let pending = surface.pendingWorkspaceLaunch
        if !workspace {
            // AppKit needs only the pre-existing layout fields. Conversation
            // references and process proof belong to the workspace store.
            agent = nil
        } else if let tool = active?.tool ?? pending?.workspaceAgent {
            agent = .init(tool: tool, projectID: active?.launchProjectID ?? pending?.workspaceSession.projectID,
                          groupID: active?.launchGroupID ?? pending?.workspaceSession.groupID,
                          sessionID: active == nil ? pending?.workspaceResumeID : active?.resumableID)
        } else {
            agent = previous?.agent
        }
        binding = workspace ? surface.restoreBinding : nil
        if !workspace {
            kind = nil
        } else if workspacePersistent != nil {
            kind = .persistent
        } else if agent != nil {
            kind = .agent
        } else if let previous {
            kind = previous.kind ?? .layout
        } else {
            kind = surface.hasCustomCommand || !surface.isStandardShell ? .layout : .shell
        }
    }

    init(copying pane: WorkspaceSnapshot.Pane, reference: WorkspaceSnapshot.DeferredReference) {
        uuid = UUID()
        binding = UUID()
        title = pane.title
        isUserSetTitle = title != nil
        workspaceSession = pane.session
        workspaceCheckout = pane.checkout
        workspacePersistent = pane.persistent
        persistentProof = reference.proof
        directory = reference.directory
        pwd = reference.directory?.path ?? pane.directory.path
        agent = pane.agent.map {
            .init(tool: $0.tool, projectID: $0.projectID, groupID: $0.groupID, sessionID: reference.conversation)
        }
        kind = workspacePersistent == nil ? .agent : .persistent
    }

    @MainActor
    init(replacing view: Ghostty.SurfaceView, directory: WorkspaceRestoreDirectory) {
        uuid = view.id
        pwd = directory.path
        title = view.titleOverride
        isUserSetTitle = title != nil
        workspaceSession = view.workspaceSession
        workspaceCheckout = nil
        workspacePersistent = nil
        persistentProof = nil
        agent = nil
        kind = .shell
        self.directory = directory
        binding = view.restoreBinding
    }

    @MainActor
    func makeView(_ app: ghostty_app_t, deferred: Bool) -> Ghostty.SurfaceView {
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = pwd
        config.workspaceSession = workspaceSession ?? .init()
        if deferred, WorkspaceCatalog.shared.storageError == nil, let projectID = workspaceSession?.projectID {
            let project = WorkspaceCatalog.shared.projects.first { $0.id == projectID }
            config.workspaceSession.projectID = project?.id
            config.workspaceSession.groupID = project?.group(workspaceSession?.groupID)?.id
        }
        config.inheritWorkspaceCheckout(workspaceCheckout)
        config.workspacePersistent = workspacePersistent
        if isUserSetTitle == true || workspacePersistent != nil { config.workspaceTitle = title }
        if deferred { config.restoration = self }
        let view = Ghostty.SurfaceView(app, baseConfig: config, uuid: id)
        if !deferred, isUserSetTitle != true, let title { view.setTitle(title) }
        return view
    }
}

extension SplitTree {
    /// Rebuild both the root and the zoom reference in the same traversal.
    func mappingLeaves<Leaf: AnyObject & Identifiable & Codable>(
        _ transform: (ViewType) throws -> Leaf
    ) rethrows -> SplitTree<Leaf> {
        typealias ResultNode = SplitTree<Leaf>.Node
        var mappedZoom: ResultNode?
        func visit(_ node: Node) throws -> ResultNode {
            let result: ResultNode
            switch node {
            case .leaf(let view):
                result = .leaf(view: try transform(view))
            case .split(let split):
                result = .split(.init(direction: split.direction == .horizontal ? .horizontal : .vertical,
                                      ratio: split.ratio, left: try visit(split.left), right: try visit(split.right)))
            }
            if node == zoomed { mappedZoom = result }
            return result
        }
        let mappedRoot = try root.map(visit)
        return .init(root: mappedRoot, zoomed: mappedZoom)
    }
}

extension SplitTree where ViewType == WorkspacePaneRecord {
    func sanitizingRestoreGeometry() -> Self {
        .init(root: root?.sanitizingRestoreGeometry(), zoomed: zoomed?.sanitizingRestoreGeometry())
    }
}

extension SplitTree.Node where ViewType == WorkspacePaneRecord {
    func sanitizingRestoreGeometry() -> Self {
        guard case .split(let split) = self else { return self }
        var ratio = split.ratio
        if !ratio.isFinite || ratio <= 0 || ratio >= 1 {
            ratio = ratio.isFinite ? Swift.min(0.9, Swift.max(0.1, ratio)) : 0.5
        }
        return .split(.init(direction: split.direction, ratio: ratio,
                            left: split.left.sanitizingRestoreGeometry(),
                            right: split.right.sanitizingRestoreGeometry()))
    }

    func validateRestore(ids: inout Set<UUID>, depth: Int = 0) throws {
        guard depth <= 128, ids.count < 4096 else { throw TerminalRestoreError.stateDecodeFailed }
        switch self {
        case .leaf(let pane):
            guard ids.insert(pane.id).inserted, ids.count < 4096, pane.pwd?.contains("\0") != true,
                  pane.agent == nil || pane.workspacePersistent == nil else {
                throw TerminalRestoreError.stateDecodeFailed
            }
        case .split(let split):
            guard split.ratio > 0, split.ratio < 1 else { throw TerminalRestoreError.stateDecodeFailed }
            try split.left.validateRestore(ids: &ids, depth: depth + 1)
            try split.right.validateRestore(ids: &ids, depth: depth + 1)
        }
    }
}
