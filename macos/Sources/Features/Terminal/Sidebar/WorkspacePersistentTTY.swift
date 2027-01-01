import Darwin
import Foundation
import os

/// tmux keeps the client PTY in raw mode. Password prompts change termios
/// on the inner PTY, which must be checked before exposing a live preview.
final class WorkspacePersistentTTY: Sendable {
    let proof: WorkspacePersistentProof?
    private let server: pid_t
    private let process: WorkspaceProcessID
    private let path: String

    private let watcher: Int32
    private let solePane = OSAllocatedUnfairLock(initialState: false)

    init(server: pid_t, process: WorkspaceProcessID, path: String, pane: UInt64) {
        proof = WorkspacePersistentProof(server: server, process: process, path: path, pane: pane)
        self.server = server
        self.process = process
        self.path = path
        let queue = kqueue()
        var event = kevent(ident: UInt(server), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_CLEAR),
                           fflags: UInt32(NOTE_FORK) | NOTE_EXIT, data: 0, udata: nil)
        if queue >= 0, fcntl(queue, F_SETFD, FD_CLOEXEC) == 0, kevent(queue, &event, 1, nil, 0, nil) == 0 {
            watcher = queue
            solePane.withLock { $0 = onlyChild }
        } else {
            if queue >= 0 { close(queue) }
            watcher = -1
        }
    }

    deinit { if watcher >= 0 { close(watcher) } }

    private var onlyChild: Bool {
        var children: (pid_t, pid_t) = (0, 0)
        let capacity = Int32(MemoryLayout.size(ofValue: children))
        return proc_listchildpids(server, &children, capacity) == 1 && children.0 == process.pid
    }

    // Enumerating all children per preview costs nearly 1 ms per pane.
    // Watch the server before the first check, then repeat the scan only
    // after it forks or until an unambiguous pane is available again.
    private var verifiedPane: Bool {
        guard watcher >= 0 else { return onlyChild }
        return solePane.withLock { single in
            var event = kevent()
            var timeout = timespec()
            switch kevent(watcher, nil, 0, &event, 1, &timeout) {
            case 0: if !single { single = onlyChild }
            case 1: single = onlyChild
            default: return false
            }
            return single
        }
    }

    var allowsPreview: Bool {
        guard path.hasPrefix("/dev/ttys"), path.count > 9,
              path.dropFirst(9).utf8.allSatisfy({ (48...57).contains($0) }) else { return false }

        // Never interpret a saved pane as the visible pane after a user
        // has split the session, switched windows, or replaced the shell.
        guard verifiedPane else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(process.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == geteuid(), info.pbi_start_tvsec == process.seconds,
              info.pbi_start_tvusec == process.microseconds else { return false }

        // Keeping the slave open would change PTY lifetime and hangup behavior.
        let fd = open(path, O_RDONLY | O_NOCTTY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var device = stat()
        var mode = termios()
        guard fstat(fd, &device) == 0, device.st_mode & S_IFMT == S_IFCHR,
              UInt32(bitPattern: device.st_rdev) == info.e_tdev,
              tcgetattr(fd, &mode) == 0 else { return false }
        return Self.canPreview(flags: mode.c_lflag)
    }

    static func canPreview(flags: tcflag_t) -> Bool {
        flags & UInt(ICANON | ECHO) != UInt(ICANON)
    }
}
