import Darwin
import Foundation

/// A command can change sessions or allocate a PTY of its own. Only the
/// controlling terminal's root needs to match the original TTY.
enum WorkspaceJobProbe {
    static func candidates(_ sources: [WorkspaceServiceSource]) throws -> Set<pid_t> {
        let roots = sources.compactMap { $0.agentProcess ?? $0.shell }
        return Set(try descendants(of: roots).keys.map(\.pid))
    }

    static func descendants(of roots: [WorkspaceProcessID]) throws -> [WorkspaceProcessID: WorkspaceProcessID] {
        var owners = [WorkspaceProcessID: WorkspaceProcessID]()
        var queue = roots
        for root in roots where WorkspaceProcessID.read(root.pid) == root { owners[root] = root }
        while let parent = queue.popLast() {
            try Task.checkCancellation()
            guard let root = owners[parent], let children = list(PROC_PPID_ONLY, UInt32(parent.pid)),
                  WorkspaceProcessID.read(parent.pid) == parent else { continue }
            for pid in children {
                guard let child = WorkspaceProcessID.read(pid), owners[child] == nil,
                      child.start >= parent.start, parentPID(of: pid) == parent.pid else { continue }
                owners[child] = root
                queue.append(child)
            }
        }
        return owners
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdshortinfo()
        let length = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, length) == length,
              info.pbsi_status != SZOMB else { return nil }
        return pid_t(bitPattern: info.pbsi_ppid)
    }

    // proc_listpids returns bytes and can truncate a growing group. A full
    // buffer never establishes that the entire signal scope was inspected.
    static func list(_ kind: Int32, _ value: UInt32) -> Set<pid_t>? {
        let stride = Int32(MemoryLayout<pid_t>.stride)
        var capacity = 16
        while capacity <= 65536 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let size = Int32(capacity) * stride
            errno = 0
            let bytes = proc_listpids(UInt32(kind), value, &pids, size)
            guard errno == 0, bytes >= 0, bytes % stride == 0 else { return nil }
            if bytes < size { return Set(pids.prefix(Int(bytes / stride)).filter { $0 > 1 }) }
            capacity *= 2
        }
        return nil
    }

    static func members(of group: pid_t) -> Set<pid_t>? {
        guard group > 1 else { return nil }
        return list(PROC_PGRP_ONLY, UInt32(group))
    }

    /// The kernel returns argv followed by the environment. Stop exactly
    /// at argc, never decode trailing bytes or consult shell history.
    static func command(_ pid: pid_t, buffer bytes: inout [UInt8]) -> String? {
        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        var length = bytes.count
        guard sysctl(&query, 3, &bytes, &length, nil, 0) == 0, length > 4 else { return nil }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0, let pathEnd = bytes[4..<length].firstIndex(of: 0),
              var index = bytes[pathEnd..<length].firstIndex(where: { $0 != 0 }) else { return nil }
        var args: [String] = []
        for _ in 0..<count {
            guard let end = bytes[index..<length].firstIndex(of: 0),
                  let value = String(bytes: bytes[index..<end], encoding: .utf8) else { return nil }
            args.append(value)
            index = end + 1
        }
        return args.joined(separator: " ")
    }
}
