import AppKit
import Combine

@MainActor
final class WorkspaceDependencyQueue: ObservableObject {
    typealias Tab = (model: TerminalSidebarModel, surface: Ghostty.SurfaceView)
    typealias Open = @MainActor (TerminalSidebarModel, WorkspaceDispatch.Recipient, String, WorkspaceDispatch) throws -> Tab

    static let shared = WorkspaceDependencyQueue(catalog: .shared, decisions: .shared) { model, task, prompt, dispatch in
        try model.openAssignment(task, prompt: prompt, dispatch: dispatch)
    }

    @Published private(set) var batches = [WorkspaceDependencyBatch]()
    private let catalog: WorkspaceCatalog
    private let decisions: WorkspaceAcceptanceStore
    private let open: Open
    private var starting = [UUID: WorkspaceDispatch]()
    private let conductors = NSHashTable<WorkspaceConductor>.weakObjects()
    private var lifecycle: AnyCancellable?

    init(catalog: WorkspaceCatalog, decisions: WorkspaceAcceptanceStore, open: @escaping Open) {
        self.catalog = catalog
        self.decisions = decisions
        self.open = open
    }

    var pendingDirectories: Set<String> {
        var paths = Set<String>()
        let pending = batches.map(\.pending) + starting.values + conductors.allObjects.compactMap { $0.pending?.pending }
        for task in pending.flatMap(\.recipients) {
            paths.insert(task.root.directory.path)
            if let tree = task.tree { paths.insert(tree.directory.path) }
        }
        return paths
    }

    /// A partially opened set may include worktrees that are already dirty.
    /// Retry and revalidate only unsent tasks, preserving the original roots.
    func start(
        _ dispatch: WorkspaceDispatch, from model: TerminalSidebarModel,
        retry: (TerminalSidebarModel, Int, Error) async -> Bool
    ) async {
        let id = UUID()
        starting[id] = dispatch
        defer { starting[id] = nil }
        var opened = [UUID: Ghostty.SurfaceView]()
        var source = model
        while source.current.window?.contentView != nil {
            do {
                // Mode may change while the sheet detaches or Git validates the checkout.
                guard source.mode.canDispatchAgentTasks else { throw WorkspaceDispatchError.workspaceRequired }
                let unsent = dispatch.selecting { opened[$0.id] == nil }
                try await unsent.validateLaunch(in: catalog)
                guard source.mode.canDispatchAgentTasks else { throw WorkspaceDispatchError.workspaceRequired }
                for task in unsent.recipients where task.prerequisites.isEmpty {
                    let tab = try launch(task, from: source, prompt: task.prompt, dispatch: unsent)
                    opened[task.id] = tab.surface
                    source = tab.model
                }
                if opened.count < dispatch.recipients.count { enqueue(dispatch, opened: opened) }
                return
            } catch WorkspaceServiceError.privateOutput {
                model.servicePage.error = WorkspaceServiceError.privateOutput.localizedDescription
                return
            } catch {
                guard !Task.isCancelled, await retry(source, opened.count, error), source.mode.canDispatchAgentTasks else { return }
            }
        }
    }

    private func launch(
        _ task: WorkspaceDispatch.Recipient, from model: TerminalSidebarModel, prompt: String, dispatch: WorkspaceDispatch
    ) throws -> Tab {
        try dispatch.checkServicePrivacy()
        let tab = try open(model, task, prompt, dispatch)
        if let previous = task.replacingSessionID {
            for batch in batches where batch.pending.project.id == dispatch.project.id {
                batch.replace(previous, with: tab.surface, in: task.root)
            }
            objectWillChange.send()
        }
        return tab
    }

    private func enqueue(_ dispatch: WorkspaceDispatch, opened: [UUID: Ghostty.SurfaceView]) {
        let batch = WorkspaceDependencyBatch(dispatch: dispatch, opened: opened)
        guard !batch.pending.recipients.isEmpty else { return }
        batches.append(batch)
        guard lifecycle == nil else { return }
        let closed = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .filter { $0.object is TerminalWindow }.map { _ in () }
        // Undo can retain detached surfaces after a window closes. Inspect
        // ownership only after AppKit has detached or moved the affected tabs.
        lifecycle = WorkspaceConversationRegistry.shared.objectWillChange
            .merge(with: closed)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.removeOrphans() }
    }

    private func removeOrphans() {
        for batch in batches {
            let attached = batch.prerequisites.contains { surface in
                TerminalController.controller(owning: surface)?.window?.contentView != nil
            }
            if !attached { cancel(batch) }
        }
    }

    func cancel(_ batch: WorkspaceDependencyBatch) {
        batches.removeAll { $0 === batch }
        if batches.isEmpty { lifecycle = nil }
    }

    func register(_ conductor: WorkspaceConductor) {
        conductors.add(conductor)
    }

    func startConfirmed(from model: TerminalSidebarModel) {
        for conductor in conductors.allObjects where conductor.confirmationSource === model {
            conductor.confirmationSource = nil
            Task { await conductor.advance(from: model, open: open) }
        }
    }

    /// Only a deliberate return from the overview releases work. Visiting a
    /// review, closing an unrelated sheet or switching to light mode cannot.
    func advance(from model: TerminalSidebarModel) async {
        guard model.mode == .workspace else { return }
        for conductor in conductors.allObjects where conductor.failure == nil {
            await conductor.advance(from: model, open: open)
        }
        guard !batches.isEmpty else { return }
        let visible = model.dependencySessionIDs
        var source = model
        for batch in batches where batch.belongs(to: visible) && !batch.processing {
            guard source.mode == .workspace, batches.contains(where: { $0 === batch }) else { continue }
            batch.processing = true
            defer {
                batch.processing = false
                objectWillChange.send()
            }
            do {
                try batch.pending.checkServicePrivacy()
                guard let release = try await batch.prepare(in: visible, catalog: catalog, decisions: decisions) else { continue }
                let assignments = try await batch.assignments(release, in: catalog, decisions: decisions)
                guard !Task.isCancelled, batches.contains(where: { $0 === batch }), source.canOpenDependencies,
                      source.dependencySessionIDs.isSuperset(of: release.approvals.values.map(\.session.id)) else { continue }
                batch.failure = nil
                for (task, prompt) in assignments {
                    let tab = try launch(task, from: source, prompt: prompt, dispatch: release.dispatch)
                    batch.didLaunch(task, on: tab.surface)
                    source = tab.model
                }
                if batch.pending.recipients.isEmpty { cancel(batch) }
            } catch WorkspaceServiceError.privateOutput {
                model.servicePage.error = WorkspaceServiceError.privateOutput.localizedDescription
                cancel(batch)
            } catch {
                batch.failure = error.localizedDescription
            }
        }
    }
}

extension TerminalSidebarModel {
    var dependencySessionIDs: Set<UUID> {
        Set(windowTabs.flatMap(\.agents).map(\.id))
    }

    var canOpenDependencies: Bool {
        guard mode == .workspace, isVisible, !showsAgentOverview, toolRequest == nil,
              !isSessionSwitcherActive, gitPreview == nil, let window = current.window,
              window.isKeyWindow, window.attachedSheet == nil, window.contentView != nil else { return false }
        return true
    }
}
