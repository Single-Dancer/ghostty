import Foundation

enum WorkspaceServiceState {
    case starting, listening, running, stopping, stopped, failed, startFailed, notReady, unreadable

    var live: Bool { self == .running || self == .listening }
    var abnormal: Bool { self == .failed || self == .startFailed || self == .notReady }

    var title: String {
        switch self {
        case .starting: return localized("Starting…")
        case .listening: return localized("Listening")
        case .running: return localized("Running")
        case .stopping: return localized("Stopping…")
        case .stopped: return localized("Stopped")
        case .failed: return localized("Failed")
        case .startFailed: return localized("Start failed")
        case .notReady: return localized("Not ready")
        case .unreadable: return localized("Unavailable")
        }
    }
}

enum WorkspaceServiceFilter: CaseIterable {
    case all, running, abnormal, stopped

    var title: String {
        switch self {
        case .all: return localized("All")
        case .running: return localized("Running")
        case .abnormal: return localized("Abnormal")
        case .stopped: return localized("Stopped")
        }
    }
}

struct WorkspaceServiceSource: Equatable {
    let window: ObjectIdentifier
    let surface: UUID
    let projectID: UUID?
    let foreground: pid_t
    let tty: UInt32
    let agentID: UUID?
    let taskID: UUID?
    let title: String
    let checkout: String?
    var shell: WorkspaceProcessID?

    static func projectID(
        assigned: UUID?, launch: (id: UUID, directory: URL)?, projects: [WorkspaceProject]
    ) -> UUID? {
        guard let launch else { return assigned }
        // Moving a tab changes its sidebar grouping, never its launch directory.
        return projects.first { $0.id == launch.id && $0.directory.path == launch.directory.path }?.id
    }

    func matches(_ process: WorkspaceServiceProcess) -> Bool {
        guard process.ancestors.contains(getpid()), process.tty == tty, process.foreground == foreground else { return false }
        // The foreground job may be a sibling of a background Shell listener.
        // Agent attribution still requires its own confirmed foreground group.
        if agentID == nil, let shell {
            return process.id == shell || (process.ancestors.contains(shell.pid) && process.id.start >= shell.start)
        }
        return process.group == foreground || process.ancestors.contains(foreground)
    }
}

struct WorkspaceServiceRow: Identifiable {
    enum ID: Hashable {
        case definition(UUID, UUID)
        case instance(UUID)
        case observed(WorkspaceProcessID)
    }

    let id: ID
    let project: WorkspaceProject?
    let name: String
    let state: WorkspaceServiceState
    let command: WorkspaceCommand?
    let run: WorkspaceCommandRun?
    let target: WorkspaceServiceTarget?
    let source: WorkspaceServiceSource?
    let processes: [WorkspaceServiceProcess]
    let started: Date?
    let reason: String?

    var endpoints: [WorkspaceServiceEndpoint] {
        Set(processes.flatMap(\.endpoints)).sorted { ($0.port, $0.host) < ($1.port, $1.host) }
    }

    var primary: WorkspaceServiceEndpoint? {
        if let expected = command?.expectedEndpoint, let match = endpoints.first(where: { $0.covers(expected) }) {
            return match
        }
        return endpoints.first
    }

    var port: Int? { primary?.port ?? command?.expectedPort }
    var directory: String? { target?.root.directory.path ?? processes.first?.directory ?? project?.directory.path }
    var checkout: String? { target?.tree?.directory.path ?? source?.checkout }

    var memory: String {
        let values = processes.compactMap(\.memory)
        guard !values.isEmpty, values.count == processes.count else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(values.reduce(0, +)), countStyle: .memory)
    }

    var cpu: String {
        let values = processes.compactMap(\.cpu)
        guard !values.isEmpty, values.count == processes.count else { return "—" }
        return String(format: "%.1f%%", values.reduce(0, +))
    }

    var uptime: String {
        guard let started else { return "—" }
        let elapsed = max(0, Int(-started.timeIntervalSinceNow))
        if elapsed >= 3600 { return "\(elapsed / 3600)h \(elapsed % 3600 / 60)m" }
        return "\(elapsed / 60)m \(elapsed % 60)s"
    }

    func matches(_ filter: WorkspaceServiceFilter, search: String) -> Bool {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard term.isEmpty || name.localizedCaseInsensitiveContains(term) ||
                project?.name.localizedCaseInsensitiveContains(term) == true ||
                (endpoints.map(\.port) + [command?.expectedPort].compactMap { $0 }).contains(where: {
                    ":\($0)".contains(term)
                }) else { return false }
        switch filter {
        case .all: return true
        case .running: return state.live
        case .abnormal: return state.abnormal
        case .stopped: return state == .stopped
        }
    }

    func webURL(_ endpoint: WorkspaceServiceEndpoint) -> URL? {
        guard state == .listening, let command, endpoints.contains(endpoint) else { return nil }
        return endpoint.webURL(for: command)
    }
}

@MainActor
extension WorkspaceServiceRow {
    static func collect(
        projects: [WorkspaceProject], commands: WorkspaceCommandsStore,
        snapshot: WorkspaceServiceSnapshot?, sources: [WorkspaceServiceSource], unavailable: Bool
    ) -> [Self] {
        var rows: [Self] = []
        var used = Set<WorkspaceProcessID>()
        for project in projects {
            for command in commands.commands(for: project.id) where command.kind == .start {
                let managed = entries(command, project: project, commands: commands, snapshot: snapshot, unavailable: unavailable)
                rows += managed
                used.formUnion(managed.flatMap(\.processes).map(\.id))
            }
        }
        let observed = snapshot?.processes.values.sorted { ($0.name, $0.id.pid) < ($1.name, $1.id.pid) } ?? []
        for process in observed where !process.endpoints.isEmpty && !used.contains(process.id) {
            let candidates = sources.filter { $0.matches(process) }
            let source = candidates.count == 1 ? candidates.first : nil
            // Unmatched descendants include compact terminals. Their sockets
            // still block a launch, but their sessions never become external rows.
            if process.ancestors.contains(getpid()) && source == nil { continue }
            let project = projects.first { $0.id == source?.projectID }
            rows.append(.init(id: .observed(process.id), project: project, name: process.name, state: .listening,
                              command: nil, run: nil, target: nil, source: source, processes: [process],
                              started: process.id.start, reason: nil))
        }
        return rows
    }

    private static func entries(
        _ command: WorkspaceCommand, project: WorkspaceProject, commands: WorkspaceCommandsStore,
        snapshot: WorkspaceServiceSnapshot?, unavailable: Bool
    ) -> [Self] {
        var seen = Set<String>()
        var rows: [Self] = []
        for failure in commands.serviceFailures.values where failure.target.project.id == project.id &&
            failure.target.command.matches(command) {
            let target = failure.target
            guard commands.activeService(target.key) == nil else { continue }
            guard seen.insert(target.root.statIdentity).inserted else { continue }
            rows.append(.init(id: .instance(failure.id), project: project, name: command.name, state: .startFailed,
                              command: command, run: nil, target: target, source: nil, processes: [],
                              started: nil, reason: failure.reason))
        }
        for run in commands.runs where run.projectID == project.id && run.command.matches(command) {
            guard seen.insert(run.root.statIdentity).inserted else { continue }
            let members = run.state.active ? snapshot?.listeners(of: run.leader) ?? [] : []
            let state: WorkspaceServiceState
            switch run.state {
            case .running:
                if unavailable || (snapshot != nil && members.isEmpty && run.date < (snapshot?.sampled ?? run.date)) {
                    state = .unreadable
                } else if let expected = command.expectedEndpoint {
                    if snapshot?.hasUnverifiedOwner(of: expected) == true {
                        state = .unreadable
                    } else if let leader = run.leader, snapshot?.owns(expected, leader: leader) == true {
                        state = .listening
                    } else if snapshot?.conflicts(expected, excluding: run.leader) == true {
                        state = .notReady
                    } else {
                        state = -run.date.timeIntervalSinceNow >= 30 ? .notReady : .starting
                    }
                } else {
                    state = .running
                }
            case .stopping: state = .stopping
            case .exited(0), .stopped: state = .stopped
            default: state = .failed
            }
            rows.append(.init(id: .instance(run.instanceID), project: project, name: command.name,
                              state: state, command: command, run: run, target: run.serviceTarget, source: nil,
                              processes: members.sorted { $0.id.pid < $1.id.pid }, started: run.state.active ? run.date : nil,
                              reason: run.stopFailure ?? (state == .failed ? run.state.title : nil)))
        }
        if rows.isEmpty {
            rows.append(.init(id: .definition(project.id, command.id), project: project, name: command.name,
                              state: .stopped, command: command, run: nil, target: nil, source: nil,
                              processes: [], started: nil, reason: nil))
        }
        return rows
    }
}
