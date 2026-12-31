import Darwin
import Foundation

struct WorkspaceJobInterrupt: Identifiable, Equatable {
    let id: WorkspaceJobID
    let generation: UInt64
    let source: WorkspaceServiceSource
    let session: pid_t
    let tty: UInt32
    let command: String
    let members: Set<WorkspaceProcessID>

    var scope: String {
        let pids = members.map(\.pid).sorted().map(String.init).joined(separator: ", ")
        return "SIGINT · PGID \(id.leader.pid)\nPID \(pids)"
    }

    func matches(_ other: Self) -> Bool {
        id == other.id && generation == other.generation && source.sameOrigin(as: other.source) &&
            session == other.session && tty == other.tty && command == other.command && members == other.members
    }
}

extension WorkspaceServiceRow {
    func hasSameOrigin(as row: Self) -> Bool {
        guard let source, let previous = row.source else { return source == row.source }
        return source.sameOrigin(as: previous)
    }

    func interruptRequest(generation: UInt64) -> WorkspaceJobInterrupt? {
        guard case .job(let job) = id, let source, let shell = source.shell,
              let command = jobCommand, let leader = processes.first, leader.id == job.leader,
              let session = leader.session, session > 1, leader.group == leader.id.pid,
              leader.group != shell.pid, leader.group != source.session, leader.group != source.agentProcess?.pid,
              source.agentID == nil || leader.group != source.foreground,
              leader.groupMembers == Set(processes.map(\.id.pid)),
              processes.allSatisfy({ $0.group == leader.group && $0.session == session && $0.tty == leader.tty }) else {
            return nil
        }
        return .init(id: job, generation: generation, source: source, session: session, tty: leader.tty,
                     command: command, members: Set(processes.map(\.id)))
    }
}

extension WorkspaceServices {
    func verifyJob(_ row: WorkspaceServiceRow) async throws -> WorkspaceServiceRow {
        let generation = privacyGeneration
        let rows = try await sampleJobs()
        try Task.checkCancellation()
        guard outputAllowed(since: generation),
              let match = rows.first(where: { $0.id == row.id && $0.hasSameOrigin(as: row) }) else {
            throw WorkspaceServiceError.identity
        }
        return match
    }

    /// Never signal the current foreground group as a substitute for the
    /// confirmed job. Recheck the entire group after the last suspension.
    func interrupt(_ request: WorkspaceJobInterrupt) async throws {
        guard outputAllowed(since: request.generation) else { throw WorkspaceServiceError.privateOutput }
        let rows = try await sampleJobs()
        try Task.checkCancellation()
        let group = request.id.leader.pid
        guard outputAllowed(since: request.generation),
              let row = rows.first(where: { $0.id == .job(request.id) }),
              let current = row.interruptRequest(generation: privacyGeneration), request.matches(current),
              WorkspaceJobProbe.members(of: group) == Set(request.members.map(\.pid)),
              request.members.allSatisfy({ WorkspaceProcessID.read($0.pid) == $0 && getpgid($0.pid) == group && getsid($0.pid) == request.session }) else {
            throw WorkspaceServiceError.identity
        }
        guard request.members.allSatisfy({ kill($0.pid, 0) == 0 }),
              kill(-group, SIGINT) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM) }
        refresh()
    }
}
