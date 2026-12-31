import AppKit
import Combine

/// Windows share the OS snapshot, never their selection, search or return point.
@MainActor
final class WorkspaceServices: ObservableObject {
    static let shared = WorkspaceServices()
    @Published private(set) var rows = [WorkspaceServiceRow]()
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
    private lazy var commands = WorkspaceCommandsStore.shared
    private lazy var littleTasks = LittleTasks.shared

    init(commands: WorkspaceCommandsStore? = nil, littleTasks: LittleTasks? = nil) {
        if let commands { self.commands = commands }
        if let littleTasks { self.littleTasks = littleTasks }
    }

    var hidden: Bool { protected || UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey) }

    func attach(_ model: TerminalSidebarModel) {
        guard model.mode == .workspace, model.isAvailable, !owners.contains(model) else { return }
        owners.add(model)
        if subscriptions.isEmpty {
            commands.objectWillChange.merge(with: WorkspaceCatalog.shared.serviceChanges)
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
        // Attaching another tab changes which sessions can own a listener,
        // but the shared scan already covers the whole machine.
        if refreshTask == nil {
            refresh()
        } else {
            rebuild()
        }
    }

    func detach(_ model: TerminalSidebarModel) {
        owners.remove(model)
        updateProtection()
        if owners.allObjects.isEmpty {
            generation += 1
            refreshTask?.cancel()
            refreshTask = nil
            subscriptions.removeAll()
            rows = []
            snapshot = nil
            loading = true
            error = nil
        } else {
            rebuild()
        }
    }

    func updateProtection() {
        updateCover(UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey))
        let secure = owners.allObjects.contains { owner in
            owner.current.window?.terminalController?.surfaceTree.contains(where: { surface in
                !surface.processExited && (surface.passwordInput ||
                    (surface.surface != nil && WorkspacePendingCenter.protectsOutput(surface)))
            }) == true
        }
        if secure != protected {
            if secure { privacyGeneration &+= 1 }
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
        if covered { privacyGeneration &+= 1 }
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
                    let result = try await commands.serviceSnapshot()
                    guard generation == request else { return }
                    snapshot = result
                    error = result.partial ? localized("Some listeners could not be verified.") : nil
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
    }

    private func collect(_ sample: WorkspaceServiceSnapshot?) -> [WorkspaceServiceRow] {
        WorkspaceServiceRow.collect(projects: WorkspaceCatalog.shared.projects, commands: commands, snapshot: sample,
                                    sources: sources(), unavailable: sample == nil && !loading)
    }

    private func sources() -> [WorkspaceServiceSource] {
        owners.allObjects.flatMap { model -> [WorkspaceServiceSource] in
            guard model.mode == .workspace, let window = model.current.window,
                  let controller = window.terminalController else { return [] }
            return controller.surfaceTree.compactMap { surface in
                guard !surface.processExited, !WorkspacePendingCenter.protectsOutput(surface), let terminal = surface.surfaceModel,
                      let group = terminal.foregroundPID.flatMap({ pid_t(exactly: $0) }), group > 1,
                      let path = terminal.ttyName, path.hasPrefix("/dev/") else { return nil }
                var device = stat()
                guard stat(path, &device) == 0, device.st_mode & S_IFMT == S_IFCHR else { return nil }
                let agent = surface.workspaceAgent
                let checkout = surface.workspaceCheckout
                let launch: (id: UUID, directory: URL)?
                if let agent {
                    guard agent.confirmsServiceGroup(group), let id = agent.launchProjectID,
                          let directory = agent.projectDirectory else { return nil }
                    launch = (id, directory)
                } else {
                    launch = checkout.map { ($0.projectID, $0.projectDirectory) }
                }
                let projectID = WorkspaceServiceSource.projectID(
                    assigned: surface.workspaceSession.projectID, launch: launch, projects: WorkspaceCatalog.shared.projects
                )
                guard launch == nil || projectID != nil else { return nil }
                if let checkout, checkout.projectID != projectID || checkout.projectDirectory.path != launch?.directory.path {
                    return nil
                }
                return WorkspaceServiceSource(
                    window: ObjectIdentifier(window), surface: surface.id, projectID: projectID,
                    foreground: group, tty: UInt32(bitPattern: device.st_rdev), agentID: agent?.instanceID,
                    taskID: agent?.taskID, title: agent.map { $0.tool.rawValue + " · " + $0.taskTitle } ?? "Shell",
                    checkout: checkout?.worktree.directory.path,
                    shell: agent == nil ? WorkspaceProcessID.read(getsid(group)) : nil
                )
            }
        }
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
        let sample = try await commands.serviceSnapshot()
        try Task.checkCancellation()
        guard outputAllowed(since: consent), let current = collect(sample).first(where: { $0.id == row.id }),
              current.source == row.source, current.endpoints.contains(endpoint),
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
