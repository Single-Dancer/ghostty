import Darwin
import Foundation

/// Retain only birth identities between samples. A remembered PID by itself
/// would incorrectly adopt an unrelated process after reuse.
actor WorkspaceProcessIndex {
    static let shared = WorkspaceProcessIndex()
    struct Root: Hashable, Sendable {
        let id: WorkspaceProcessID
        let instance: UUID
        var surfaceID: UInt64?
    }

    private var known: [WorkspaceProcessID: Root] = [:]
    private var checkedRoots = Set<Root>()
    private var retryAfter: [WorkspaceProcessID: ContinuousClock.Instant] = [:]

    func sample(_ roots: [Root], recoverOrphans: Bool = false) throws -> [WorkspaceProcessID: Root] {
        if !checkedRoots.isSubset(of: roots) {
            checkedRoots.removeAll()
            retryAfter.removeAll()
        }
        var live = Dictionary(roots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var found = try WorkspaceJobProbe.descendants(of: Array(live.keys)).compactMapValues { live[$0] }
        // Carry previously observed branches across reparenting. Their own
        // children can be born after the original terminal has disappeared.
        var detached = known.filter { found[$0.key] == nil && WorkspaceProcessID.read($0.key.pid) == $0.key }
        if recoverOrphans, !live.isEmpty, let orphans = WorkspaceJobProbe.list(PROC_PPID_ONLY, 1) {
            let recovered = try recover(orphans, roots: roots)
            detached.merge(recovered) { current, _ in current }
        }
        live.merge(detached) { current, _ in current }
        let branches = try WorkspaceJobProbe.descendants(of: Array(detached.keys))
        found.merge(branches.compactMapValues { live[$0] }) { current, _ in current }
        known = found
        return found
    }

    /// Exclude identified terminal listeners from External even when no process
    /// page is open. Only inspect the supplied listener identities here.
    func trackedListeners(_ candidates: Set<WorkspaceProcessID>, roots: [Root]) throws -> Set<WorkspaceProcessID> {
        if !candidates.isEmpty {
            let matches = try recover(Set(candidates.map(\.pid)), roots: roots, listeners: candidates)
            known.merge(matches) { current, _ in current }
        }
        return Set(known.keys)
    }

    struct Removal: Sendable {
        let instance: UUID
        let surfaceID: UInt64
        var root: Root?
    }

    /// Do one same-user orphan scan for the entire closing window. A very
    /// short terminal can close before the first poll. In that case the
    /// matching worker starts a detached branch with no terminal authority.
    func recoverAfterRemoval(_ batch: [Removal]) throws {
        var removed = [UInt64: Removal]()
        for var entry in batch where entry.surfaceID != 0 {
            if entry.root == nil {
                entry.root = known.values.first { $0.instance == entry.instance && $0.surfaceID == entry.surfaceID }
            }
            removed[entry.surfaceID] = entry
        }
        guard !removed.isEmpty, let app = WorkspaceProcessID.read(getpid()),
              let orphans = WorkspaceJobProbe.list(PROC_PPID_ONLY, 1) else { return }
        let earliest = removed.values.map { $0.root?.id.start ?? app.start }.min() ?? app.start
        let matches = try inspect(orphans, since: earliest, closing: Date()) { token, worker in
            guard let entry = removed[token], worker.start >= (entry.root?.id.start ?? app.start) else { return nil }
            return entry.root ?? Root(id: worker, instance: entry.instance, surfaceID: token)
        }
        known.merge(matches) { current, _ in current }
    }

    private func recover(
        _ pids: Set<pid_t>, roots: [Root], listeners: Set<WorkspaceProcessID>? = nil
    ) throws -> [WorkspaceProcessID: Root] {
        let active = Set(roots.filter { ($0.surfaceID ?? 0) != 0 && WorkspaceProcessID.read($0.id.pid) == $0.id })
        if active != checkedRoots {
            retryAfter.removeAll()
            checkedRoots = active
        }
        guard let earliest = active.map(\.id.start).min() else { return [:] }
        let tokens = Dictionary(grouping: active, by: \.surfaceID)
        return try inspect(pids, since: earliest, listeners: listeners) { token, worker in
            guard let matches = tokens[token], matches.count == 1, let root = matches.first,
                  worker.start >= root.id.start else { return nil }
            return root
        }
    }

    private func inspect(
        _ pids: Set<pid_t>, since earliest: Date, closing: Date? = nil,
        listeners: Set<WorkspaceProcessID>? = nil,
        match: (UInt64, WorkspaceProcessID) -> Root?
    ) throws -> [WorkspaceProcessID: Root] {
        let now = ContinuousClock.now
        let recentlyStarted = Date().addingTimeInterval(-5)
        retryAfter = retryAfter.filter { $0.value > now }
        var found = [WorkspaceProcessID: Root]()
        var buffer = [UInt8](repeating: 0, count: Int(ARG_MAX))
        for pid in pids {
            try Task.checkCancellation()
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == getuid(), info.pbi_status != SZOMB else { continue }
            let id = WorkspaceProcessID(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
            // A listener may be a child of a detached worker. Check its
            // original birth identity before reading its marker.
            guard listeners?.contains(id) ?? (info.pbi_ppid == 1),
                  id.start >= earliest, known[id] == nil else { continue }
            if let closing {
                guard id.start <= closing else { continue }
            } else if retryAfter[id] != nil { continue }
            let token = Self.surfaceID(pid, buffer: &buffer)
            guard let root = token.flatMap({ match($0, id) }), WorkspaceProcessID.read(pid) == id else {
                // An exec can replace an unreadable launcher without changing
                // birth identity. Closing always bypasses negative results.
                if closing == nil {
                    let launching = token == nil && id.start >= recentlyStarted
                    retryAfter[id] = now + .seconds(launching ? 2 : 30)
                }
                continue
            }
            found[id] = root
        }
        return found
    }

    // KERN_PROCARGS2 contains arbitrary secrets. Skip argv, compare just the
    // exact environment key, and never materialize any other value as text.
    private static func surfaceID(_ pid: pid_t, buffer: inout [UInt8]) -> UInt64? {
        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        var length = buffer.count
        guard sysctl(&query, 3, &buffer, &length, nil, 0) == 0, length > 4 else { return nil }
        let count = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0, let pathEnd = buffer[4..<length].firstIndex(of: 0),
              var index = buffer[pathEnd..<length].firstIndex(where: { $0 != 0 }) else { return nil }
        for _ in 0..<count {
            guard let end = buffer[index..<length].firstIndex(of: 0) else { return nil }
            index = end + 1
        }
        let prefix = "GHOSTTY_SURFACE_ID=0x".utf8
        while index < length, let end = buffer[index..<length].firstIndex(of: 0), end > index {
            let entry = buffer[index..<end]
            if entry.count == prefix.count + 16 && entry.starts(with: prefix) {
                return String(bytes: entry.suffix(16), encoding: .ascii).flatMap { UInt64($0, radix: 16) }
            }
            index = end + 1
        }
        return nil
    }
}
