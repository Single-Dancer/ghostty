import Darwin
import Foundation

enum WorkspacePersistentError: LocalizedError, Equatable {
    case missing, unavailable, changed, occupied, exited, storage, created

    var errorDescription: String? {
        switch self {
        case .missing: return localized("tmux is unavailable. Install it separately or choose a regular Shell.")
        case .unavailable: return localized("The tmux server is unavailable. Retry or create a new session.")
        case .changed: return localized("The saved tmux identity no longer matches.")
        case .occupied: return localized("Another client is connected.")
        case .exited: return localized("Shell exited")
        case .storage: return localized("Unable to read persistent session references.")
        case .created: return localized("The shell was created. Reconnect from Persistent Sessions.")
        }
    }
}

/// The socket path and target are always derived locally. A saved reference
/// cannot supply a shell command, executable or arbitrary server address.
struct WorkspacePersistentSession: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let user: uid_t
    let server: pid_t
    let started: UInt64
    let number: UInt64
    let created: UInt64

    enum State: Equatable {
        case disconnected, ready, running, occupied, exited

        var label: String {
            switch self {
            case .disconnected: return localized("Disconnected")
            case .ready: return localized("Shell ready")
            case .running: return localized("Foreground job running")
            case .occupied: return localized("Another client is connected.")
            case .exited: return localized("Shell exited")
            }
        }
    }

    static let format = "#{uid}:#{pid}:#{start_time}:#{session_id}:#{session_created}:#{session_name}"
    private static func folder(_ id: UUID) -> String { "/private/tmp/ghostty-\(geteuid())-\(id.uuidString)" }
    private static func socket(_ id: UUID) -> String { folder(id) + "/s" }
    private static func name(_ id: UUID) -> String { "gty-\(id.uuidString)" }
    private var target: String { "=" + Self.name(id) }
    var identity: String { "\(user):\(server):\(started):$\(number):\(created):\(Self.name(id))" }

    static func parse(_ response: String, for id: UUID) throws -> Self {
        let fields = response.components(separatedBy: ":")
        guard fields.count == 6, let user = uid_t(fields[0]), user == geteuid(),
              let server = pid_t(fields[1]), server > 1, let started = UInt64(fields[2]),
              fields[3].first == "$", let number = UInt64(fields[3].dropFirst()),
              let created = UInt64(fields[4]), fields[5] == name(id) else { throw WorkspacePersistentError.changed }
        return Self(id: id, user: user, server: server, started: started, number: number, created: created)
    }

    static func create(in directory: URL, using tool: WorkspacePersistentTool) async throws -> Self {
        let id = UUID()
        guard mkdir(folder(id), 0o700) == 0 else { throw WorkspacePersistentError.unavailable }
        do {
            // A distinct server prevents the new shell from inheriting any
            // other session's environment, shell command or user hooks.
            let response = try await tool.run([
                "-f", "/dev/null", "-S", socket(id), "new-session", "-d", "-P", "-F", format, "-s", name(id),
                ";", "set-option", "-w", "remain-on-exit", "on"
            ], in: directory)
            return try parse(response, for: id)
        } catch {
            // A lost reply is not proof of failure. Query the private socket
            // once without spawning a server or repeating new-session.
            if rmdir(folder(id)) == 0 { throw error }
            try validateSocket(id: id, user: geteuid())
            let lookup = ["-N", "-S", socket(id), "display-message", "-p", "-t", "=" + name(id) + ":", format]
            let response = try await Task.detached { try await tool.run(lookup) }.value
            return try parse(response, for: id)
        }
    }

    var arguments: [String] { ["-N", "-S", Self.socket(id)] }

    private static func validateSocket(id: UUID, user: uid_t) throws {
        guard user == geteuid() else { throw WorkspacePersistentError.changed }
        var info = stat()
        guard lstat(Self.folder(id), &info) == 0 else { throw WorkspacePersistentError.unavailable }
        guard info.st_uid == user, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
            throw WorkspacePersistentError.changed
        }
        guard lstat(Self.socket(id), &info) == 0 else { throw WorkspacePersistentError.unavailable }
        guard info.st_uid == user, info.st_mode & S_IFMT == S_IFSOCK else { throw WorkspacePersistentError.changed }
    }

    func state(using tool: WorkspacePersistentTool) async throws -> State {
        try await inspect(using: tool).state
    }

    func inspect(
        using tool: WorkspacePersistentTool, attached: Bool = false, expecting proof: WorkspacePersistentProof? = nil
    ) async throws -> (state: State, tty: WorkspacePersistentTTY?) {
        try Self.validateSocket(id: id, user: user)
        let fields = Self.format + ":#{session_attached}:#{pane_dead}:#{pane_pid}:#{pane_tty}:#{pane_id}"
        let result = try await tool.run(arguments + ["display-message", "-p", "-t", target + ":", fields])
        guard result.hasPrefix(identity + ":") else { throw WorkspacePersistentError.changed }
        let status = result.dropFirst(identity.count + 1).split(separator: ":", omittingEmptySubsequences: false)
        guard status.count == 5, let count = Int(status[0]), count >= 0,
              status[4].first == "%", let pane = UInt64(status[4].dropFirst()) else { throw WorkspacePersistentError.changed }
        // A detached session can point at a different window, even a dead
        // one. Its state says nothing about the original live pane.
        if let proof, pane != proof.pane {
            throw proof.matches(self) ? WorkspacePersistentError.unavailable : WorkspacePersistentError.changed
        }
        // remain-on-exit keeps an attached client alive even after the shell exits.
        if status[1] == "1" { return (.exited, nil) }
        guard status[1] == "0" else { throw WorkspacePersistentError.changed }
        if count != (attached ? 1 : 0) { return (.occupied, nil) }
        // Never read pane text or infer a successful exit from silence.
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard let pid = pid_t(status[2]), pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == user, info.e_tpgid > 0 else { return (.disconnected, nil) }
        let process = WorkspaceProcessID(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        let tty = WorkspacePersistentTTY(server: server, process: process, path: String(status[3]), pane: pane)
        return (pid_t(bitPattern: info.e_tpgid) == pid ? .ready : .running, tty)
    }

    // The server rechecks the condition in its command queue. A concurrent
    // restore can pass a client-side preflight, but cannot displace a peer.
    func guardedArguments(ending: Bool, proof: WorkspacePersistentProof? = nil) -> [String] {
        var actual = Self.format + (ending ? "" : ":#{session_attached}:#{pane_dead}")
        var expected = identity + (ending ? "" : ":0:0")
        if let proof, !ending {
            actual += ":#{pane_id}:#{pane_pid}:#{pane_tty}"
            expected += ":%\(proof.pane):\(proof.process.pid):\(proof.path)"
        }
        let action = ending ? "kill-session -t \(target)" : "attach-session -E -t \(target)"
        return arguments + ["if-shell", "-F", "-t", target + ":", "#{==:\(actual),\(expected)}",
                            action, "display-message -p 'Session unavailable'"]
    }

    func connection(using tool: WorkspacePersistentTool) async throws -> (command: String, tty: WorkspacePersistentTTY?) {
        let details = try await inspect(using: tool)
        switch details.state {
        case .occupied: throw WorkspacePersistentError.occupied
        case .exited: throw WorkspacePersistentError.exited
        case .ready, .running, .disconnected: break
        }
        let command = ([tool.executable.path] + guardedArguments(ending: false)).map {
            "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
        return (command, details.tty)
    }

    func end(using tool: WorkspacePersistentTool) async throws {
        _ = try await state(using: tool)
        guard try await tool.run(guardedArguments(ending: true)).isEmpty else { throw WorkspacePersistentError.changed }
        // The service can contain additional user-created sessions. Never
        // remove its socket or kill the server to clean up a single session.
        rmdir(Self.folder(id))
    }
}
