import Combine
import Darwin
import Foundation

struct WorkspaceCommandLog {
    private let capacity = 64 * 1_024
    private(set) var tail = Data()
    private(set) var truncated = false
    private(set) var received: UInt64 = 0

    mutating func append(_ chunk: ArraySlice<UInt8>) {
        received += UInt64(chunk.count)
        tail.append(contentsOf: chunk)
        guard tail.count > capacity else { return }
        truncated = true
        tail = tail.suffix(capacity)
        // Slices retain their prefix. Compact once per discarded window rather
        // than copying the full tail for each read of a noisy command.
        if tail.startIndex >= capacity { tail = Data(tail) }
    }
}

@MainActor
final class WorkspaceCommandRun: ObservableObject, Identifiable {
    enum State: Equatable {
        case running, stopping, stopped, exited(Int32), signal(Int32), failure(String)

        var active: Bool { self == .running || self == .stopping }

        var title: String {
            switch self {
            case .running: return localized("Running")
            case .stopping: return localized("Stopping…")
            case .stopped: return localized("Stopped")
            case .exited(0): return localized("Succeeded · Exit 0")
            case .exited(let code): return localized("Failed · Exit \(Int(code))")
            case .signal(let code): return localized("Terminated · Signal \(Int(code))")
            case .failure(let message): return message
            }
        }
    }

    let command: WorkspaceCommand
    let projectID: UUID
    let root: WorkspaceFilesRoot
    let origin: WorkspaceTestOrigin?
    let date = Date()
    let instanceID = UUID()
    let serviceTarget: WorkspaceServiceTarget?
    private(set) var leader: WorkspaceProcessID?
    private(set) var trackingIdentity: WorkspaceProcessID?
    private(set) var outputBytes: UInt64 = 0
    @Published var serviceLogOffset: UInt64 = 0
    @Published private(set) var stopFailure: String?
    private let process = Process()
    private var stoppingGroup = false
    private var escalation: Task<Void, Never>?
    var onFinish: (() -> Void)?
    @Published private(set) var state = State.running
    @Published private(set) var output = ""
    private(set) var truncated = false

    init(
        command: WorkspaceCommand, projectID: UUID, root: WorkspaceFilesRoot,
        origin: WorkspaceTestOrigin? = nil, isolatedGit: Bool = false, serviceTarget: WorkspaceServiceTarget? = nil
    ) throws {
        self.command = command
        self.projectID = projectID
        self.root = root
        self.origin = origin
        self.serviceTarget = serviceTarget
        let descriptor = try root.openItem("")
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw WorkspaceLaunchError.directoryChanged }
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        guard fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        // Verify the actual cwd in the child, closing the gap between checking
        // the root and Process changing directories. No shell startup scripts.
        let check = "[[ $(/usr/bin/stat -f '%d:%i' .) == '\(info.st_dev):\(info.st_ino)' ]] || exit 125"
        // Even a very short check can start jobs and exit before run() returns.
        // Require a newline from the parent before running any user code. EOF
        // means we could not verify a private process group.
        let gate = isolatedGit || command.kind == .start ? Pipe() : nil
        let waitForGroup = gate != nil ? "read -r || exit 125\nexec </dev/null || exit 125\n" : ""
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", waitForGroup + check + "\n" + command.text]
        process.currentDirectoryURL = root.directory
        var environment = ProcessInfo.processInfo.environment
        if isolatedGit {
            // An inherited index, worktree or config override could direct a
            // build's Git writes back to the checkout that launched Ghostty.
            environment = environment.filter { !$0.key.hasPrefix("GIT_") }
            environment["GIT_CONFIG_NOSYSTEM"] = "1"
            environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
            environment["GIT_TERMINAL_PROMPT"] = "0"
            environment["PWD"] = root.directory.path
            environment["OLDPWD"] = nil
        }
        let inherited = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = inherited + ":/opt/homebrew/bin:/usr/local/bin"
        process.environment = environment
        if let gate {
            guard fcntl(gate.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            process.standardInput = gate
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = pipe
        process.standardError = pipe
        // A managed supervisor can die before Stop. Keep its private group
        // reserved through cleanup, without adopting ordinary background jobs.
        let managedGroup = isolatedGit || serviceTarget != nil
        let groupAtExit = managedGroup ? Self.observeExit(process) : nil
        try process.run()
        if let gate {
            defer { gate.fileHandleForWriting.closeFile() }
            guard ownsProcessGroup, let identity = WorkspaceProcessID.read(process.processIdentifier) else {
                throw WorkspaceServiceError.unverified
            }
            leader = identity
            stoppingGroup = managedGroup
            try gate.fileHandleForWriting.write(contentsOf: Data([10]))
        }
        trackingIdentity = leader ?? WorkspaceProcessID.read(process.processIdentifier)
        WorkspaceProcessMonitor.start(run: self)
        Task { await readOutput(reader, groupAtExit: groupAtExit) }
    }

    // A short-lived job can already be gone by the next log poll. Capture
    // the group at shell exit, but recheck ownership before sending signals.
    private static func observeExit(_ process: Process) -> AsyncStream<Bool> {
        AsyncStream { continuation in
            process.terminationHandler = { process in
                continuation.yield(remainingGroup(process.processIdentifier) != nil)
                continuation.finish()
            }
        }
    }

    private var ownsProcessGroup: Bool {
        let pid = process.processIdentifier
        return pid > 1 && pid != getpgrp() && getpgid(pid) == pid
    }

    func stop(immediately: Bool = false) {
        guard state.active, state != .stopping || immediately else { return }
        if let leader, process.isRunning, WorkspaceProcessID.read(leader.pid) != leader || !ownsProcessGroup {
            stopFailure = WorkspaceServiceError.unverified.localizedDescription
            return
        }
        if state == .running {
            if !stoppingGroup && process.isRunning { stoppingGroup = ownsProcessGroup }
            guard stopTarget != nil else { return }
            stopFailure = nil
            state = .stopping
        }
        escalation?.cancel()
        guard let target = stopTarget else { return }
        if kill(target, immediately ? SIGKILL : SIGTERM) != 0, errno != ESRCH {
            stopFailure = String(cString: strerror(errno))
            if process.isRunning { state = .running }
            return
        }
        guard !immediately else { return }
        escalation = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.stop(immediately: true)
        }
    }

    // The group can outlive its leader. Once the shell has exited, refuse a
    // reused pid and only address the group while it still has members.
    private var stopTarget: pid_t? {
        let pid = process.processIdentifier
        guard pid > 1 else { return nil }
        guard stoppingGroup else { return process.isRunning ? pid : nil }
        guard pid != getpgrp() else { return nil }
        if process.isRunning, getpgid(pid) == pid { return -pid }
        return Self.remainingGroup(pid)
    }

    private nonisolated static func remainingGroup(_ pid: pid_t) -> pid_t? {
        guard pid > 1, pid != getpgrp(), getpgid(pid) == -1, errno == ESRCH, kill(-pid, 0) == 0 else { return nil }
        return -pid
    }

    private func readOutput(_ handle: FileHandle, groupAtExit: AsyncStream<Bool>?) async {
        defer {
            escalation?.cancel()
            handle.closeFile()
            onFinish?()
        }
        let result: State
        do {
            try await Self.drain(handle, process: process) { [weak self] data, truncated, received in
                self?.truncated = truncated
                self?.outputBytes = received
                // The output tail can start or end halfway through a character.
                // swiftlint:disable:next optional_data_string_conversion
                self?.output = String(decoding: data, as: UTF8.self)
            }
            let unfinished = await groupAtExit?.first { _ in true } == true
            result = finishShell(unfinished: unfinished)
        } catch {
            stop(immediately: true)
            result = .failure(error.localizedDescription)
        }
        // Cleanup must wait even on a read error or cancellation.
        while state == .stopping && stopTarget != nil {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { continuation.resume() }
            }
        }
        state = result
    }

    private func finishShell(unfinished: Bool) -> State {
        guard state != .stopping else { return .stopped }
        let code = process.terminationStatus
        let result: State = process.terminationReason == .exit ? .exited(code) : .signal(code)
        guard stoppingGroup, unfinished || stopTarget != nil else { return result }
        stop()
        guard serviceTarget == nil, result == .exited(0) else { return result }
        return .failure(localized("The check left background processes running. Wait for all jobs and return their exit status."))
    }

    // Coalesce high-volume builds. A spawned child can hold the pipe open
    // after the shell exits, so always stop after draining the final buffer.
    private nonisolated static func drain(
        _ handle: FileHandle, process: Process, report: @MainActor (Data, Bool, UInt64) -> Void
    ) async throws {
        var log = WorkspaceCommandLog()
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            let running = process.isRunning
            var received = 0
            while received < 2 * 1_024 * 1_024 {
                let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN { break }
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
                if count == 0 { break }
                received += count
                log.append(buffer.prefix(count))
            }
            if received > 0 { await report(log.tail, log.truncated, log.received) }
            if !running { break }
            try await Task.sleep(for: .milliseconds(80))
        }
    }
}
