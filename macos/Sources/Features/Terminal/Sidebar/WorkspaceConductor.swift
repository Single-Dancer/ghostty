import AppKit
import Combine

struct WorkspaceConductorReport: Encodable {
    struct Result: Encodable, Equatable, Identifiable {
        enum State: String, Encodable {
            case needsConfirmation, waiting, running, approval, reply, failed, review, rejected, superseded, accepted, unverified, unknown
        }
        let id: UUID
        var state: State
        var head: String?
        var test: String?
        var evidence: UUID?
    }

    let batch: UUID
    let revision: Int
    let sequence: Int
    let tasks: [Result]
    var error: String?
}

/// One grant is owned by one live AgentSession. No catalog entry, snapshot,
/// undo record or CLI request is a source of authority.
@MainActor
final class WorkspaceConductor: ObservableObject {
    typealias Result = WorkspaceConductorReport.Result

    let id = UUID()
    let conversation: UUID
    let project: WorkspaceProject
    weak var surface: Ghostty.SurfaceView?
    private(set) weak var owner: TerminalController?
    private weak var controllerAgent: WorkspaceAgentSession?
    private let foreground: pid_t
    let catalog: WorkspaceCatalog
    private var endpoint: WorkspaceLocalSocket?
    private var clients = [WorkspaceConductorClient]()
    private var observers = Set<AnyCancellable>()
    private var sequence = 0
    private(set) var launched = [UUID: WorkspaceConductorTask]()
    var revision = 0
    @Published var proposal: WorkspaceConductorPlan?
    @Published var confirmed: WorkspaceConductorPlan?
    @Published var failure: String?
    @Published var dispatch: WorkspaceDispatch?
    var pending: WorkspaceDependencyBatch?
    weak var confirmationSource: TerminalSidebarModel?
    var uncertain = Set<UUID>()
    @Published var processing = false
    @Published private(set) var results = [Result]()
    @Published private(set) var revoked = false

    init(surface: Ghostty.SurfaceView, project: WorkspaceProject, catalog: WorkspaceCatalog) throws {
        guard let agent = surface.workspaceAgent, agent.status.phase != .unknown, !agent.status.phase.finished,
              let route = agent.conductorRoute, agent.conductor == nil,
              let conversation = agent.sessionID, let owner = TerminalController.controller(owning: surface) as? TerminalController,
              let foreground = surface.surfaceModel?.foregroundPID.flatMap({ pid_t(exactly: $0) })
        else { throw WorkspaceLaunchError.invalidConfiguration }
        self.foreground = foreground
        self.surface = surface
        self.owner = owner
        self.controllerAgent = agent
        self.conversation = conversation
        self.project = project
        self.catalog = catalog
        guard valid else { throw WorkspaceLaunchError.invalidConfiguration }

        endpoint = try WorkspaceLocalSocket(path: WorkspaceConductorCLI.path(route)) { [weak self] socket, pid in
            guard let client = WorkspaceConductorClient(socket: socket, pid: pid),
                  let request = client.read() else { return }
            Task { @MainActor [weak self] in await self?.receive(request, from: client) }
        }
        agent.conductor = self
        // A foreground group may change without any hooks. Only an explicit
        // grant needs this cheap PTY check, never a background task scan.
        Timer.publish(every: 0.25, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self else { return }
            if self.surface?.surfaceModel?.foregroundPID != Int(self.foreground) { self.revoke() }
        }.store(in: &observers)
        owner.sidebar.$mode.filter { $0 != .workspace }.sink { [weak self] _ in self?.revoke() }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: owner.window)
            .sink { [weak self] _ in self?.revoke() }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.revoke() }.store(in: &observers)
        catalog.$projects.filter { projects in
            !projects.contains { $0.id == project.id && $0.directory.path == project.directory.path }
        }.sink { [weak self] _ in self?.revoke() }.store(in: &observers)
        WorkspaceConversationRegistry.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in
            guard let self else { return }
            guard self.valid else { self.revoke(); return }
            for task in self.launched.values { task.attach() }
            self.updateResults()
        }.store(in: &observers)
        WorkspaceAcceptanceStore.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in
            guard let self else { return }
            for task in self.launched.values { task.retryMissingEvidence() }
            self.updateResults()
        }.store(in: &observers)
        WorkspaceCommandsStore.shared.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updateResults() }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.updateResults() }.store(in: &observers)
    }

    var valid: Bool {
        guard !revoked, let owner, owner.sidebar.mode == .workspace, !owner.isReceivingLittleTerminal,
              owner.window?.contentView != nil, let surface, owner.surfaceTree.contains(surface),
              !surface.processExited, surface.workspaceSession.projectID == project.id,
              let agent = surface.workspaceAgent, agent === controllerAgent, agent.sessionID == conversation,
              agent.launchProjectID == project.id, agent.projectDirectory?.path == project.directory.path,
              agent.hasOriginalRoot, agent.confirmsServiceGroup(foreground),
              surface.surfaceModel?.foregroundPID == Int(foreground),
              catalog.projects.contains(where: { $0.id == project.id && $0.directory.path == project.directory.path })
        else { return false }
        return true
    }

    func revoke() {
        guard !revoked else { return }
        revoked = true
        endpoint = nil
        clients.removeAll()
        cancelUndelivered()
        launched.removeAll()
        proposal = nil
        confirmed = nil
        pending = nil
        dispatch = nil
        confirmationSource = nil
        observers.removeAll()
        if let agent = surface?.workspaceAgent, agent.conductor === self { agent.conductor = nil }
    }

    private func receive(_ request: WorkspaceConductorCLI.Request, from client: WorkspaceConductorClient) async {
        guard valid else { revoke(); return }
        guard client.belongs(to: foreground) else { return }
        if case .plan(let data) = request {
            do {
                try propose(WorkspaceConductorPlan.parse(data))
                _ = client.send(report())
            } catch {
                // Never expose project paths, Git details or unrelated session IDs to a client.
                _ = client.send(.init(batch: id, revision: revision, sequence: sequence, tasks: [], error: "invalid_or_stale_plan"))
            }
            return
        }
        for task in launched.values {
            await task.verify(in: catalog)
            guard valid else { revoke(); return }
        }
        guard client.belongs(to: foreground) else { return }
        updateResults()
        switch request {
        case .plan: return
        case .watch:
            clients.removeAll { !$0.belongs(to: foreground) }
            guard clients.count < 16, client.send(report()) else { return }
            client.watchDisconnect { [weak self, weak client] in
                self?.clients.removeAll { $0 === client }
            }
            clients.append(client)
        case .list:
            _ = client.send(report())
        case .status(let id):
            guard results.contains(where: { $0.id == id }) else { return }
            _ = client.send(report(only: id))
        }
    }

    private func report(only id: UUID? = nil) -> WorkspaceConductorReport {
        .init(batch: self.id, revision: revision, sequence: sequence, tasks: results.filter { id == nil || id == $0.id })
    }

    func track(_ recipient: WorkspaceDispatch.Recipient, on target: Ghostty.SurfaceView) {
        guard target !== surface, launched[recipient.id] == nil else { return }
        launched[recipient.id] = WorkspaceConductorTask(recipient, project: project.id, surface: target) { [weak self] in
            self?.updateResults()
        }
    }

    func cancelUndelivered(failedOnly: Bool = false) {
        for (id, task) in launched where task.undelivered && (!failedOnly || task.needsRetry) {
            task.cancelBeforeLaunch()
            launched[id] = nil
        }
    }

    func updateResults() {
        let next = results.map { launched[$0.id]?.result() ?? $0 }
        if next != results { publish(next) }
    }

    func publish(_ next: [Result]) {
        guard valid else { revoke(); return }
        results = next
        sequence += 1
        let snapshot = report()
        clients.removeAll { !$0.belongs(to: foreground) || !$0.send(snapshot) }
    }
}
