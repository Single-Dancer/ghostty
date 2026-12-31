import Darwin
import Foundation

enum TerminalShell {
    /// tcgetpgrp can still return a pipeline's PGID after its first process
    /// exits. A surviving member can identify the session for display only.
    static func trackingLeader(group: pid_t) -> WorkspaceProcessID? {
        guard group > 1 else { return nil }
        let session = getsid(group)
        if session > 1 { return leader(session: session) }
        guard session == -1, errno == ESRCH, let members = WorkspaceJobProbe.members(of: group) else { return nil }
        for member in members {
            let session = getsid(member)
            guard session > 1, getpgid(member) == group else { continue }
            return leader(session: session)
        }
        return nil
    }

    static func leader(group: pid_t) -> WorkspaceProcessID? {
        leader(session: getsid(group))
    }

    /// macOS can start an interactive shell under /usr/bin/login. That
    /// wrapper owns the session but its only child is the actual shell.
    private static func leader(session: pid_t) -> WorkspaceProcessID? {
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

    /// Direct children include stopped jobs and background pipelines even
    /// after the foreground group has reverted to the shell.
    static func hasJobs(_ shell: WorkspaceProcessID) -> Bool? {
        var child: pid_t = 0
        errno = 0
        let count = proc_listchildpids(shell.pid, &child, Int32(MemoryLayout.size(ofValue: child)))
        guard count >= 0, errno == 0, WorkspaceProcessID.read(shell.pid) == shell else { return nil }
        return count > 0
    }

    // A job can outlive its launching script and be reparented to launchd.
    // Only the shell and its verified login wrapper may share this terminal.
    private static func ownsTerminalAlone(_ shell: WorkspaceProcessID) -> Bool {
        let session = getsid(shell.pid)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard session > 1, proc_pidinfo(shell.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.e_tdev != UInt32.max, pid_t(bitPattern: info.e_tpgid) == shell.pid else { return false }

        // proc_listpids returns bytes. A third slot distinguishes a complete
        // two-process result from a truncated list containing another job.
        var pids = [pid_t](repeating: 0, count: 3)
        let stride = Int32(MemoryLayout<pid_t>.stride)
        errno = 0
        let bytes = proc_listpids(UInt32(PROC_TTY_ONLY), info.e_tdev, &pids, 3 * stride)
        guard errno == 0, bytes == stride || bytes == 2 * stride else { return false }
        let members = pids.prefix(Int(bytes / stride))
        return members.contains(shell.pid) && members.allSatisfy { $0 == shell.pid || $0 == session }
    }

    // A session leader may have exec'd ssh or a different foreground program.
    // Only shells with known integration can vouch for an editable prompt.
    static func idleLeader(group: pid_t) -> WorkspaceProcessID? {
        guard let shell = leader(group: group), shell.pid == group, getpgid(group) == group else { return nil }
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_name(group, &name, UInt32(name.count)) > 0,
              ["zsh", "bash", "fish", "nu", "elvish"].contains(String(cString: name)),
              hasJobs(shell) == false, ownsTerminalAlone(shell) else { return nil }
        return shell
    }
}
