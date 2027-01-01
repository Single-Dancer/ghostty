import Darwin
import Foundation
import GhosttyKit

/// A private tmux session can keep its name while its active pane changes.
struct WorkspacePersistentProof: Codable, Equatable, Sendable {
    let boot: UUID
    let server: WorkspaceProcessID
    let process: WorkspaceProcessID
    let pane: UInt64
    let path: String

    private static let currentBoot: UUID? = {
        var buffer = [CChar](repeating: 0, count: 64)
        var length = buffer.count
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &length, nil, 0) == 0 else { return nil }
        return UUID(uuidString: String(cString: buffer))
    }()

    init?(server: pid_t, process: WorkspaceProcessID, path: String, pane: UInt64) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        var device = stat()
        guard let boot = Self.currentBoot, let owner = WorkspaceProcessID.read(server),
              path.hasPrefix("/dev/ttys"), path.count > 9, path.dropFirst(9).utf8.allSatisfy({ (48...57).contains($0) }),
              lstat(path, &device) == 0, device.st_mode & S_IFMT == S_IFCHR,
              proc_pidinfo(process.pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == geteuid(),
              info.pbi_ppid == UInt32(server), info.e_tdev == UInt32(bitPattern: device.st_rdev),
              info.pbi_start_tvsec == process.seconds, info.pbi_start_tvusec == process.microseconds else { return nil }
        self.boot = boot
        self.server = owner
        self.process = process
        self.path = path
        self.pane = pane
    }

    enum RestoreFailure: LocalizedError, Equatable {
        case rebooted

        var errorDescription: String? {
            localized("macOS restarted. The previous process ended and cannot be reconnected.")
        }
    }

    func verifyBoot() throws {
        guard let current = Self.currentBoot else { throw WorkspacePersistentError.unavailable }
        guard boot == current else { throw RestoreFailure.rebooted }
    }

    func matches(_ session: WorkspacePersistentSession) -> Bool {
        boot == Self.currentBoot && session.server == server.pid && WorkspaceProcessID.read(server.pid) == server &&
            WorkspaceProcessID.read(process.pid) == process
    }
}

extension WorkspacePersistentSession {
    /// Inspection uses display-message only. No attach command is issued or queued.
    func verifyDetached(using tool: WorkspacePersistentTool, proof: WorkspacePersistentProof) async throws -> State {
        try proof.verifyBoot()
        guard proof.server.pid == server, WorkspaceProcessID.read(server) == proof.server else {
            throw WorkspacePersistentError.changed
        }
        let observed = try await inspect(using: tool, expecting: proof)
        switch observed.state {
        case .occupied: throw WorkspacePersistentError.occupied
        case .exited: throw WorkspacePersistentError.exited
        case .disconnected: throw WorkspacePersistentError.unavailable
        case .ready, .running:
            guard observed.tty?.proof == proof, proof.matches(self) else { throw WorkspacePersistentError.changed }
            return observed.state
        }
    }

    func restoreArguments(using tool: WorkspacePersistentTool, proof: WorkspacePersistentProof) async throws -> [String] {
        _ = try await verifyDetached(using: tool, proof: proof)
        return [tool.executable.path] + guardedArguments(ending: false, proof: proof)
    }

    @MainActor
    func verifyClient(_ model: Ghostty.Surface, using tool: WorkspacePersistentTool,
                      proof: WorkspacePersistentProof) async throws -> WorkspacePersistentTTY {
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(40))
            guard let pid = model.foregroundPID.flatMap(pid_t.init(exactly:)),
                  let client = WorkspaceProcessID.read(pid), let tty = model.ttyName else { continue }
            let format = "#{client_pid}:#{client_tty}:#{session_id}:#{pane_id}"
            let clients = try await tool.run(arguments + ["list-clients", "-t", "$\(number)", "-F", format])
            if clients.isEmpty { continue }
            guard clients == "\(pid):\(tty):$\(number):%\(proof.pane)" else { throw WorkspacePersistentError.changed }
            let result = try await inspect(using: tool, attached: true)
            guard let current = result.tty, current.proof == proof, client == WorkspaceProcessID.read(pid),
                  model.foregroundPID == Int(pid) else { throw WorkspacePersistentError.changed }
            return current
        }
        throw WorkspaceRestoreError.uncertain
    }
}

struct WorkspaceRestoreClient {
    let session: WorkspacePersistentSession
    let proof: WorkspacePersistentProof
    let tool: WorkspacePersistentTool
    let arguments: [String]

    @MainActor
    func launch(_ app: ghostty_app_t, options: inout ghostty_surface_config_s, directory: FileHandle) -> ghostty_surface_t? {
        arguments.withCStrings { pointers in
            ghostty_surface_restore_tmux(app, &options, directory.fileDescriptor, pointers, pointers.count)
        }
    }
}

extension WorkspacePaneRecord {
    func prepareClient() async throws -> WorkspaceRestoreClient? {
        if kind == .shell, workspacePersistent == nil { return nil }
        guard kind == .persistent, let session = workspacePersistent, let proof = persistentProof else {
            throw WorkspacePersistentError.changed
        }
        try proof.verifyBoot()
        let tool = try WorkspacePersistentTool()
        let arguments = try await session.restoreArguments(using: tool, proof: proof)
        return .init(session: session, proof: proof, tool: tool, arguments: arguments)
    }
}
