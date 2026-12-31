import AppKit
import Combine

/// Windows share the OS snapshot, never their selection, search or return point.
@MainActor
final class WorkspaceServices: ObservableObject {
    static let shared = WorkspaceServices()
    @Published private(set) var rows = [WorkspaceServiceRow]()
    @Published private(set) var processRows = [WorkspaceServiceRow]()
    @Published private(set) var loading = true
    @Published private(set) var error: String?
    @Published private(set) var protected = false
    @Published private(set) var privacyGeneration: UInt64 = 0
    private var outputCovered = false
    private var owners = NSHashTable<TerminalSidebarModel>.weakObjects()
    private var refreshTask: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()
    private var snapshot: WorkspaceServiceSnapshot?
    private var generation = 0
    // Compact terminals observe privacy without loading workspace preferences.
    private lazy var catalog = WorkspaceCatalog.shared
    private lazy var commands = WorkspaceCommandsStore.shared
    private lazy var littleTasks = LittleTasks.shared

    init(commands: WorkspaceCommandsStore? = nil, littleTasks: LittleTasks? = nil, catalog: WorkspaceCatalog? = nil) {
        if let catalog { self.catalog = catalog }
        if let commands { self.commands = commands }
        if let littleTasks { self.littleTasks = littleTasks }
    }

    var hidden: Bool { protected || UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey) }

    func attach(_ model: TerminalSidebarModel) {
        guard model.mode == .workspace, model.isAvailable, !owners.contains(model) else { return }
        owners.add(model)
        if subscriptions.isEmpty {
            commands.objectWillChange.merge(with: catalog.serviceChanges)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.refresh() }.store(in: &subscriptions)
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
                .map { _ in UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey) }
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.updateCover($0) }.store(in: &subscriptions)
            NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
                .sink { [weak self] notification in
                    guard let self, self.refreshTask == nil, let window = notification.object as? TerminalWindow,
                          window.occlusionState.contains(.visible),
                          self.owners.allObjects.contains(where: { $0.current.window === window }) else { return }
                    self.refresh()
                }.store(in: &subscriptions)
            // A retained Little Terminal can start a new command without any
            // visibility change. Output and port updates must not restart scans.
            littleTasks.$current
                .map(Self.hasRunningLittleCommand)
                .removeDuplicates()
                .dropFirst()
                .filter { $0 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, self.refreshTask == nil else { return }
                    self.refresh()
                }.store(in: &subscriptions)
            // The focused terminal's termios timer stops when an overlay takes
            // focus. Check live PTY flags independently of slow listener scans.
            Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()
                .sink { [weak self] _ in
                    guard let self, self.owners.allObjects.contains(where: {
                        $0.coversTerminal || $0.toolRequest != nil || $0.pendingDispatch != nil
                    }) else { return }
                    self.updateProtection()
                }.store(in: &subscriptions)
        }
        updateProtection()
        // The next shared scan will include the new terminal. Don't cancel
        // an in-flight scan every time a tab is attached.
        if refreshTask == nil {
            refresh()
        } else {
            rebuild()
        }
    }

    func detach(_ model: TerminalSidebarModel) {
        owners.remove(model)
        model.servicePage.cancelAccess()
        snapshot?.jobSources.removeAll { $0.window == model.current.window.map(ObjectIdentifier.init) }
        updateProtection()
        if owners.allObjects.isEmpty {
            generation += 1
            refreshTask?.cancel()
            refreshTask = nil
            subscriptions.removeAll()
            rows = []
            processRows = []
            snapshot = nil
            loading = true
            error = nil
        } else {
            rebuild()
        }
    }

    func updateProtection() {
        updateCover(UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey))
        let secure = !owners.allObjects.isEmpty && BaseTerminalController.processPrivacySurfaces.contains { surface in
            surface.passwordInput || (surface.surface != nil && WorkspacePendingCenter.protectsOutput(surface))
        }
        if secure != protected {
            if secure { revokeJobs() }
            protected = secure
            if secure {
                // A switcher holds frozen titles and search results, even after
                // the canvas underneath has discarded its live previews.
                for owner in owners.allObjects where owner.canvas != nil && owner.sessionSwitcher != nil {
                    owner.sessionSwitcher = nil
                }
            }
            rebuild()
        }
    }

    private func updateCover(_ covered: Bool) {
        guard covered != outputCovered else { return }
        outputCovered = covered
        if covered { revokeJobs() }
        if !owners.allObjects.isEmpty { rebuild() }
    }

    private func revokeJobs() {
        privacyGeneration &+= 1
        snapshot?.jobSources = []
        snapshot?.origins = [:]
        processRows = []
        for owner in owners.allObjects {
            owner.canvas?.endInline()
            owner.servicePage.cancelAccess()
            owner.servicePage.search = ""
            if case .process = owner.servicePage.selected { owner.servicePage.selected = nil }
            if case .job = owner.servicePage.selected { owner.servicePage.selected = nil }
        }
    }

    /// Consent for a selected log expires even if the cover is lifted before
    /// an asynchronous handoff or a delayed pasteboard request completes.
    func outputAllowed(since generation: UInt64? = nil) -> Bool {
        updateProtection()
        return !hidden && (generation == nil || generation == privacyGeneration)
    }

    private nonisolated static func hasRunningLittleCommand(_ tasks: [UUID: LittleTask]) -> Bool {
        // Only a running timeline record can receive LittleExecution's ports.
        tasks.values.contains { $0.commandID != nil && $0.state == .running }
    }

    private var needsListenerScan: Bool {
        owners.allObjects.contains { $0.current.window?.occlusionState.contains(.visible) == true } ||
            Self.hasRunningLittleCommand(littleTasks.current) ||
            commands.runs.contains { $0.command.kind == .start && $0.state.active }
    }

    func refresh() {
        guard !owners.allObjects.isEmpty else { return }
        generation += 1
        let request = generation
        refreshTask?.cancel()
        guard needsListenerScan else {
            refreshTask = nil
            return
        }
        rebuild()
        refreshTask = Task {
            while !Task.isCancelled, !owners.allObjects.isEmpty {
                guard needsListenerScan else {
                    refreshTask = nil
                    return
                }
                do {
                    let visible = owners.allObjects.contains { $0.current.window?.occlusionState.contains(.visible) == true }
                    let showProcesses = visible && owners.allObjects.contains { $0.showsServices && $0.servicePage.source == .processes }
                    let result = try await readSnapshot(includeJobs: visible, includeProcesses: showProcesses)
                    guard generation == request else { return }
                    snapshot = result
                    if result.listenersUnavailable {
                        error = WorkspaceServiceError.observation.localizedDescription
                    } else {
                        error = result.partial ? localized("Some listeners could not be verified.") : nil
                    }
                } catch {
                    guard generation == request else { return }
                    snapshot = nil
                    self.error = error.localizedDescription
                }
                loading = false
                updateProtection()
                rebuild()
                let delay = rows.contains(where: { $0.state == .starting || $0.state == .stopping }) ? 400 :
                    (owners.allObjects.contains(where: { $0.showsServices && $0.current.window?.isVisible == true }) ? 2000 : 5000)
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            }
        }
    }

    private func rebuild() {
        for window in littleTasks.windows {
            window.execution.updateListeners(snapshot)
        }
        rows = collect(snapshot)
        if !processRows.isEmpty || snapshot?.origins.isEmpty == false { processRows = collectProcesses(snapshot) }
    }

    private func readSnapshot(includeJobs: Bool = true, includeProcesses: Bool = false) async throws -> WorkspaceServiceSnapshot {
        let consent = privacyGeneration
        let origins = includeProcesses && !hidden
            ? try await WorkspaceProcessIndex.shared.sample(WorkspaceProcessMonitor.currentRoots(), recoverOrphans: true) : [:]
        var sample = try await commands.serviceSnapshot(sources: includeJobs ? sources() : [], origins: origins)
        let candidates = Set(sample.processes.values.compactMap { process -> WorkspaceProcessID? in
            guard !process.endpoints.isEmpty, !process.ancestors.contains(getpid()) else { return nil }
            return process.id
        })
        sample.tracked = try await WorkspaceProcessIndex.shared.trackedListeners(
            candidates, roots: candidates.isEmpty ? [] : WorkspaceProcessMonitor.currentRoots()
        )
        try Task.checkCancellation()
        if consent != privacyGeneration || hidden {
            sample.jobSources = []
            sample.origins = [:]
        }
        return sample
    }

    func sampleProcesses() async throws -> [WorkspaceServiceRow] {
        let sample = try await readSnapshot(includeJobs: false, includeProcesses: true)
        updateProtection()
        return collectProcesses(sample)
    }

    private func collectProcesses(_ sample: WorkspaceServiceSnapshot?) -> [WorkspaceServiceRow] {
        guard !hidden, let sample, !sample.origins.isEmpty else { return [] }
        return sample.processRows(origins: WorkspaceProcessMonitor.origins(), projects: catalog.projects)
    }

    func sampleJobs() async throws -> [WorkspaceServiceRow] {
        let sample = try await readSnapshot()
        return collect(sample).filter { $0.source != nil }
    }

    private func collect(_ sample: WorkspaceServiceSnapshot?) -> [WorkspaceServiceRow] {
        let sampled = sample?.jobSources ?? []
        let current = sampled.isEmpty ? [] : sources().filter { source in
            sampled.contains { source.sameOrigin(as: $0) }
        }
        return WorkspaceServiceRow.collect(
            projects: catalog.projects, commands: commands, snapshot: sample,
            sources: current, unavailable: sample == nil && !loading
        )
    }

    private func sources() -> [WorkspaceServiceSource] {
        guard !hidden else { return [] }
        return owners.allObjects.flatMap { model -> [WorkspaceServiceSource] in
            guard model.mode == .workspace, let window = model.current.window,
                  let controller = window.terminalController else { return [] }
            guard !controller.isReceivingLittleTerminal else { return [] }
            return controller.surfaceTree.compactMap {
                WorkspaceServiceSource.resolve($0, in: window, projects: catalog.projects)
            }
        }.sorted { $0.tty < $1.tty }
    }

    func conflicts(for row: WorkspaceServiceRow) -> [WorkspaceServiceRow] {
        guard let expected = row.command?.expectedEndpoint else { return [] }
        return rows.filter { $0.id != row.id && $0.endpoints.contains(where: expected.conflicts) }
    }

    func occupied(_ endpoint: WorkspaceServiceEndpoint) -> Bool {
        snapshot?.conflicts(endpoint) == true
    }

    /// Freshly re-resolve the precise endpoint, process and source selected by
    /// the user. Never turn a stale row into a request for its new occupant.
    func verify(_ row: WorkspaceServiceRow, endpoint: WorkspaceServiceEndpoint) async throws -> WorkspaceServiceRow {
        let consent = privacyGeneration
        let sample = try await readSnapshot(includeJobs: row.source != nil)
        try Task.checkCancellation()
        guard outputAllowed(since: consent), let current = collect(sample).first(where: { $0.id == row.id }),
              current.hasSameOrigin(as: row), current.endpoints.contains(endpoint),
              current.webURL(endpoint) == row.webURL(endpoint),
              Set(current.processes.filter { $0.endpoints.contains(endpoint) }.map(\.id)) ==
                Set(row.processes.filter { $0.endpoints.contains(endpoint) }.map(\.id)) else {
            throw WorkspaceServiceError.identity
        }
        if let run = current.run, let expected = run.command.expectedEndpoint, endpoint.covers(expected) {
            guard let leader = run.leader, run.ownsLeader, sample.owns(expected, leader: leader) else {
                throw WorkspaceServiceError.identity
            }
        }
        return current
    }
}
