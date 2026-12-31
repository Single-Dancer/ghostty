import AppKit

/// Foreground and title can change without changing a background job.
struct WorkspaceJobID: Hashable {
    let leader: WorkspaceProcessID
    let surface: UUID
    let owner: WorkspaceProcessID?
    let agent: UUID?
    let task: UUID?
    let project: UUID?

    init(_ leader: WorkspaceProcessID, source: WorkspaceServiceSource) {
        self.leader = leader
        surface = source.surface
        owner = source.agentProcess ?? source.shell
        agent = source.agentID
        task = source.taskID
        project = source.projectID
    }
}

extension WorkspaceServiceSource {
    func sameOrigin(as other: Self) -> Bool {
        window == other.window && surface == other.surface && projectID == other.projectID &&
            tty == other.tty && shell == other.shell && session == other.session && agentID == other.agentID &&
            taskID == other.taskID && agentProcess == other.agentProcess && checkout == other.checkout
    }

    /// Group siblings in a pipeline and descendants of the original job.
    /// An incomplete chain can never turn an Agent helper into a user job.
    func jobs(_ candidates: [WorkspaceServiceProcess], project: WorkspaceProject?) -> [WorkspaceServiceRow] {
        let indexed = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id.pid, $0) })
        var groups = [WorkspaceProcessID: [WorkspaceServiceProcess]]()
        for process in candidates {
            guard let leader = leader(for: process, in: indexed) else { continue }
            groups[leader.id, default: []].append(process)
        }
        return groups.compactMap { identity, members in
            guard let leader = indexed[identity.pid], members.contains(where: { $0.id == identity }) else { return nil }
            let ordered = [leader] + members.filter { $0.id != identity }.sorted { $0.id.pid < $1.id.pid }
            let listening = ordered.contains { !$0.endpoints.isEmpty }
            return WorkspaceServiceRow(
                id: .job(WorkspaceJobID(identity, source: self)), project: project, name: leader.name,
                state: listening ? .listening : .running, command: nil, run: nil, target: nil, source: self,
                processes: ordered, started: identity.start, reason: nil
            )
        }.sorted { ($0.name, $0.processes[0].id.pid) < ($1.name, $1.processes[0].id.pid) }
    }

    private func leader(
        for process: WorkspaceServiceProcess, in indexed: [pid_t: WorkspaceServiceProcess]
    ) -> WorkspaceServiceProcess? {
        let root = agentProcess?.pid ?? shell?.pid ?? foreground
        guard process.id.pid != root else { return nil }
        var branch = process
        var visited = Set<pid_t>()
        while let parent = branch.parent, parent != root {
            guard visited.insert(parent).inserted, let next = indexed[parent], next.id.start <= branch.id.start else {
                return nil
            }
            if agentID != nil && next.isAgentRuntime { break }
            branch = next
        }
        if agentID != nil {
            guard !branch.isAgentRuntime, !branch.isAgentHelper else { return nil }
            if branch.group == foreground && !branch.isScript { return nil }
        } else if branch.isAgentRuntime || (branch.group == root && !branch.isScript) {
            return nil
        }
        if branch.group != root, let group = indexed[branch.group], group.group == branch.group,
           group.parent == branch.parent, group.id.start <= branch.id.start {
            return group
        }
        return branch
    }
}

private extension WorkspaceServiceProcess {
    var isAgentRuntime: Bool {
        ["codex", "claude"].contains(name.lowercased())
    }

    var isAgentHelper: Bool {
        let executable = name.lowercased()
        return executable == "ghostty" || executable.hasPrefix("codex-") ||
            executable.hasPrefix("claude-") || executable.contains("mcp") ||
            executable.contains("language-server") || commandLine?.contains("+workspace-") == true
    }

    var isScript: Bool {
        let executable = name.lowercased()
        return ["sh", "zsh", "bash", "fish", "node", "ruby", "perl", "deno", "bun"].contains(executable) ||
            executable.hasPrefix("python")
    }
}

extension WorkspaceServiceSource {
    @MainActor
    static func resolve(
        _ surface: Ghostty.SurfaceView, in window: NSWindow, projects: [WorkspaceProject]
    ) -> Self? {
        guard !surface.processExited, !WorkspacePendingCenter.protectsOutput(surface), let terminal = surface.surfaceModel,
              let group = terminal.foregroundPID.flatMap({ pid_t(exactly: $0) }), group > 1,
              let path = terminal.ttyName, path.hasPrefix("/dev/") else { return nil }
        var device = stat()
        guard stat(path, &device) == 0, device.st_mode & S_IFMT == S_IFCHR else { return nil }
        guard let shell = TerminalShell.leader(group: group) else { return nil }
        let session = getsid(shell.pid)
        guard session > 1, getsid(group) == session else { return nil }
        let agent = surface.workspaceAgent
        let checkout = surface.workspaceCheckout
        let launch: (id: UUID, directory: URL)?
        if let agent {
            guard agent.confirmsServiceGroup(group), let identity = agent.serviceProcess,
                  identity == WorkspaceProcessID.read(identity.pid), getpgid(identity.pid) == group else { return nil }
            switch (agent.launchProjectID, agent.projectDirectory) {
            case let (id?, directory?): launch = (id, directory)
            case (nil, nil) where surface.workspaceSession.projectID == nil && checkout == nil: launch = nil
            default: return nil
            }
        } else {
            launch = checkout.map { ($0.projectID, $0.projectDirectory) }
        }
        let projectID = WorkspaceServiceSource.projectID(
            assigned: surface.workspaceSession.projectID, launch: launch, projects: projects
        )
        guard launch == nil || projectID != nil,
              projectID == nil || projects.contains(where: { $0.id == projectID }) else { return nil }
        if let checkout {
            guard checkout.projectID == projectID, checkout.projectDirectory.path == launch?.directory.path,
                  (try? checkout.worktree.validate(for: checkout.projectDirectory)) != nil else { return nil }
        }
        return WorkspaceServiceSource(
            window: ObjectIdentifier(window), surface: surface.id, projectID: projectID,
            foreground: group, tty: UInt32(bitPattern: device.st_rdev), agentID: agent?.instanceID,
            taskID: agent?.taskID, title: (agent.map { $0.tool.rawValue + " · " + $0.taskTitle } ?? "Shell")
                + " · " + (path as NSString).lastPathComponent,
            checkout: checkout?.worktree.directory.path, shell: shell,
            agentProcess: agent?.serviceProcess, session: session
        )
    }
}
