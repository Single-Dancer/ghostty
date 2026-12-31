import AppKit
import GhosttyKit

/// Native timeline IDs are scoped to one surface. Never infer completion from PTY silence.
@MainActor
final class LittleExecution {
    private weak var owner: LittleTerminalController?
    private var timer: Timer?
    private var release: Task<Void, Never>?
    private var latest: LittleTask?
    private var archived: UInt64 = 0
    private var archivedFinish: Date?
    private var blockedThrough: UInt64 = 0
    private var concealed = false
    private var promptPending: (id: UInt64, observed: ContinuousClock.Instant)?
    private var stopRequestedID: UInt64?
    private var localSubmission: (id: UInt64, directory: String)?
    private weak var originalView: Ghostty.SurfaceView?
    private var listeners: (execution: UUID, ports: [Int])?
    private var lastOutput = Date.distantPast
    private let created = Date()
    private var closed = false
    private(set) var protected = false
    private var view: Ghostty.SurfaceView? { owner?.surfaceTree.first }
    private var store: LittleTasks { .shared }

    init(owner: LittleTerminalController) { self.owner = owner }

    func start() {
        originalView = view
        view?.surfaceModel?.willSubmit = { [weak self] in self?.recordSubmission() }
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    // Remote shells can emit OSC 133 while the last accepted OSC 7 still
    // points at a local directory. Only trust the next local submission.
    private func recordSubmission() {
        localSubmission = nil
        guard !closed, !covered, let view, let shell, let status,
              view.surfaceModel?.foregroundPID == Int(shell.pid),
              let path = view.pwd, Self.localDirectory(view) != nil else { return }
        localSubmission = (status.next_id, path)
    }

    static func localDirectory(_ view: Ghostty.SurfaceView) -> String? {
        guard let path = view.pwd, path.hasPrefix("/"), let pid = view.surfaceModel?.foregroundPID,
              let leader = shellLeader(group: pid_t(pid)),
              let actual = WorkspaceServiceProbe.directory(of: leader.pid),
              let directory = try? WorkspaceCatalog.checkedDirectory(URL(fileURLWithPath: path)),
              directory.path == URL(fileURLWithPath: actual).resolvingSymlinksInPath().path else { return nil }
        return directory.path
    }

    private var covered: Bool {
        guard let view else { return true }
        return UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey) ||
            WorkspacePendingCenter.protectsOutput(view)
    }

    private var status: ghostty_timeline_status_s? {
        var value = ghostty_timeline_status_s()
        guard let handle = view?.surface, ghostty_surface_timeline_status(handle, 0, &value),
              value.integrated else { return nil }
        return value
    }

    private func previous(_ before: UInt64 = 0) -> TimelineRecord? {
        var item = ghostty_timeline_record_s()
        guard let handle = view?.surface, ghostty_surface_little_previous(handle, before, &item),
              item.id > 0 else { return nil }
        defer {
            ghostty_string_free(item.command)
            ghostty_string_free(item.cwd)
        }
        return TimelineRecord(item)
    }

    private var shell: WorkspaceProcessID? {
        guard let group = view?.surfaceModel?.foregroundPID, group > 1 else { return nil }
        return Self.shellLeader(group: pid_t(group))
    }

    /// macOS can start an interactive shell under /usr/bin/login. That
    /// wrapper owns the session but its only child is the actual shell.
    private static func shellLeader(group: pid_t) -> WorkspaceProcessID? {
        let session = getsid(group)
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard session > 1, proc_pidinfo(session, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size,
              info.pbsi_ppid == getpid() else { return nil }
        let name = withUnsafeBytes(of: info.pbsi_comm) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
        guard name == "login" else { return WorkspaceProcessID.read(session) }
        var children = [pid_t](repeating: 0, count: 2)
        let length = Int32(children.count * MemoryLayout<pid_t>.size)
        guard proc_listchildpids(session, &children, length) == 1, getsid(children[0]) == session else { return nil }
        return WorkspaceProcessID.read(children[0])
    }

    /// Stopped jobs and background pipelines still have a child even after the
    /// foreground group has reverted to the shell. An unreadable tree is unsafe.
    private var hasJobs: Bool? {
        guard let shell, view?.surfaceModel?.foregroundPID == Int(shell.pid) else { return nil }
        var child: pid_t = 0
        errno = 0
        let count = proc_listchildpids(shell.pid, &child, Int32(MemoryLayout.size(ofValue: child)))
        guard count >= 0, errno == 0, WorkspaceProcessID.read(shell.pid) == shell else { return nil }
        return count > 0
    }

    var safeToRelease: Bool {
        guard !closed, !covered, let owner, !owner.transferring, !owner.surfaceTree.isSplit,
              let view, view === originalView, !view.processExited,
              !view.hasMarkedText(), view.commandRunning != true, status?.editable == true,
              hasJobs == false else { return false }
        let record = previous()
        guard let latest else { return record == nil && archived == 0 && !concealed && view.commandState.finishedAt == nil }
        return archivedFinish != nil && view.commandState.finishedAt == archivedFinish &&
            view.commandState.lastExitCode == 0 && latest.state == .succeeded &&
            record?.id == latest.commandID && record?.exitCode == 0 &&
            record?.running == false && latest.commandID == archived && !concealed
    }

    func cancelRelease() {
        release?.cancel()
        release = nil
    }

    private func scheduleRelease() {
        guard let owner, !owner.visible, owner.window?.level != .floating, release == nil, safeToRelease else { return }
        let id = latest?.id
        // Allow queued keystrokes and a prompt redraw to reach the PTY, then
        // re-read all evidence. Elapsed time alone never qualifies a session.
        release = Task { [weak self, weak owner] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self, let owner else { return }
            self.release = nil
            guard !owner.visible, let window = owner.window, !window.isVisible, !window.isKeyWindow,
                  window.level != .floating, window.attachedSheet == nil, self.latest?.id == id,
                  self.safeToRelease else { return }
            window.close()
        }
    }

    func refresh() {
        guard !closed, let owner, !owner.transferring, let view else { return }
        guard !owner.surfaceTree.isSplit, view === originalView else { return }
        if view.processExited {
            if view.surface != nil { owner.window?.close() }
            return
        }
        let hidden = covered
        if hidden != protected {
            protected = hidden
            owner.setDirectoryTitle(view.pwd)
        }
        if hidden {
            localSubmission = nil
            if view.commandRunning == true || latest?.state == .running || view.commandState.finishedAt != archivedFinish {
                concealed = true
                latest?.redact()
            }
            publishSession(.hidden)
            cancelRelease()
            return
        }
        guard let status else {
            publishSession(view.commandRunning == true ? .running : .unknown)
            return
        }
        var pending = [TimelineRecord]()
        var before: UInt64 = 0
        while let record = previous(before), record.id > archived, pending.count < 100 {
            pending.append(record)
            before = record.id
        }
        if concealed, let newest = pending.first {
            blockedThrough = newest.id
            concealed = false
        }
        if var lost = latest, lost.state == .running, !pending.contains(where: { $0.id == lost.commandID }) {
            lost.state = .unknown
            lost.replayable = false
            latest = lost
            store.archive(lost)
        }
        for record in pending.reversed() {
            consume(record, newest: record.id == pending.first?.id)
        }
        if latest?.state != .running && !status.editable {
            if view.commandRunning == true { publishSession(.running); return }
            publishSession(.draft)
        } else if latest?.state != .running && hasJobs == true {
            publishSession(.jobs)
        } else if let latest {
            var active = latest
            if active.state == .running, listeners?.execution == active.id {
                active.ports = listeners?.ports ?? []
            }
            store.update(active)
        } else {
            publishSession(.idle)
        }
        scheduleRelease()
    }

    private func publishSession(_ state: LittleTask.State) {
        guard let owner else { return }
        let row = LittleTask(id: owner.sessionID, session: owner.sessionID, commandID: nil,
                             start: created, state: state, directory: protected ? nil : view?.pwd)
        store.update(row)
    }

    private func consume(_ record: TimelineRecord, newest: Bool) {
        guard let owner, let view else { return }
        let prior = latest?.commandID == record.id ? latest : nil
        let hidden = record.id <= blockedThrough
        var row = prior ?? LittleTask(id: UUID(), session: owner.sessionID, commandID: record.id,
                                      start: record.started, state: .running)
        if !hidden {
            row.command = record.command
            row.directory = record.cwd
            if let submission = localSubmission, submission.id == record.id {
                row.replayable = record.safeLine && record.cwd == submission.directory
                localSubmission = nil
            }
            let previewing = record.running && Date().timeIntervalSince(lastOutput) > 1 &&
                TerminalController.all.contains { $0.sidebar.showsServices && $0.sidebar.servicePage.littleSelection == row.id }
            if record.hasOutput && (!record.running || previewing) {
                lastOutput = Date()
                let output = readOutput(record.id)
                row.output = output?.text
                row.truncated = record.truncated || output?.truncated == true
            }
        } else {
            row.redact()
        }
        guard !record.running else { latest = row; return }
        row.elapsed = record.elapsed
        // The renderer can expose the final record before AppKit receives its
        // finish event. Other shell jobs affect release, not this exit status.
        let finish = view.commandState.finishedAt
        let awaitingFinish = newest && record.exitCode != nil && (finish == nil || finish == archivedFinish)
        if awaitingFinish {
            if promptPending?.id != record.id { promptPending = (record.id, .now) }
            if let promptPending, promptPending.observed.duration(to: .now) < .milliseconds(400) {
                latest = row
                return
            }
        }
        if awaitingFinish || hidden || record.command.trimmingCharacters(in: .whitespaces).hasSuffix("&") {
            row.state = .unknown
        } else if stopRequestedID == record.id, record.exitCode == 128 + SIGINT {
            row.state = .stopped
        } else if let code = record.exitCode, code != 0 {
            row.state = .failed(code)
        } else if record.exitCode == 0, stopRequestedID != record.id {
            row.state = .succeeded
        } else {
            // A handler can catch SIGINT and exit cleanly. Neither a successful
            // task nor an interrupt can be inferred from that alone.
            row.state = .unknown
        }
        archived = record.id
        if newest { archivedFinish = finish }
        latest = row
        store.archive(row)
        if row.state == .succeeded || record.failed && row.state != .unknown && row.state != .stopped {
            store.notify(row, view: view, config: owner.ghostty.config, duration: record.duration)
        }
    }

    private func readOutput(_ id: UInt64) -> TimelineOutput? {
        guard let handle = view?.surface else { return nil }
        var cursor = ghostty_timeline_cursor_s()
        var bytes = Data()
        var truncated = false
        repeat {
            var chunk = ghostty_timeline_chunk_s()
            guard ghostty_surface_little_read(handle, id, &cursor, &chunk) else { return nil }
            defer { ghostty_timeline_chunk_free(chunk) }
            if let pointer = chunk.text.ptr {
                bytes.append(contentsOf: UnsafeRawBufferPointer(start: pointer, count: Int(chunk.text.len)))
            }
            if bytes.count > 65536 {
                truncated = true
                bytes.removeFirst(bytes.count - 65536)
                while let byte = bytes.first, byte & 0xc0 == 0x80 { bytes.removeFirst() }
            }
        } while !cursor.done
        guard !covered, let text = String(data: bytes, encoding: .utf8) else { return nil }
        return TimelineOutput(text: text, truncated: truncated)
    }

    func finish(transferred: Bool) {
        closed = true
        originalView?.surfaceModel?.willSubmit = nil
        timer?.invalidate()
        timer = nil
        cancelRelease()
        guard !transferred, var row = latest, row.state == .running else { return }
        row.state = .unknown
        if protected { row.redact() }
        store.archive(row)
    }

    func updateListeners(_ sample: WorkspaceServiceSnapshot?) {
        listeners = nil
        guard let latest, latest.state == .running, !covered,
              let record = previous(), record.id == latest.commandID, record.running else { return }
        listeners = (latest.id, listenerPorts(sample, since: record.started))
    }

    private func listenerPorts(_ sample: WorkspaceServiceSnapshot?, since start: Date) -> [Int] {
        guard let sample, let shell, !covered, let view, let window = owner?.window,
              let group = view.surfaceModel?.foregroundPID, let path = view.surfaceModel?.ttyName else { return [] }
        var device = stat()
        guard stat(path, &device) == 0, device.st_mode & S_IFMT == S_IFCHR else { return [] }
        let source = WorkspaceServiceSource(window: ObjectIdentifier(window), surface: view.id, projectID: nil,
                                            foreground: pid_t(group), tty: UInt32(bitPattern: device.st_rdev),
                                            agentID: nil, taskID: nil, title: "", checkout: nil, shell: shell)
        let processes = sample.processes.values.filter { process in
            process.id.start >= start && source.matches(process) && process.group == group &&
                WorkspaceProcessID.read(process.id.pid) == process.id
        }
        return Set(processes.flatMap(\.endpoints).map(\.port)).sorted()
    }

    func stoppable(_ row: LittleTask) -> WorkspaceProcessID? {
        guard row.id == latest?.id, row.state == .running, !covered, let shell,
              let pid = view?.surfaceModel?.foregroundPID, pid > 1, pid != shell.pid,
              getsid(pid_t(pid)) == getsid(shell.pid), getpgid(pid_t(pid)) == pid,
              let record = previous(), record.running, record.id == row.commandID,
              let process = WorkspaceProcessID.read(pid_t(pid)), process.start >= record.started else { return nil }
        return process
    }

    func interrupt(_ row: LittleTask, process: WorkspaceProcessID) -> Bool {
        guard stoppable(row) == process, kill(-process.pid, SIGINT) == 0, let id = row.commandID else { return false }
        stopRequestedID = id
        return true
    }
}
