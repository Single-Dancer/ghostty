import Darwin
import Foundation

struct WorkspaceProcessID: Hashable, Codable, Sendable {
    let pid: pid_t
    let seconds: UInt64
    let microseconds: UInt64

    var start: Date {
        Date(timeIntervalSince1970: Double(seconds) + Double(microseconds) / 1_000_000)
    }

    static func read(_ pid: pid_t) -> Self? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return .init(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}

struct WorkspaceServiceProcess: Sendable {
    let id: WorkspaceProcessID
    let group: pid_t
    let tty: UInt32
    let foreground: pid_t
    let ancestors: Set<pid_t>
    let name: String
    let directory: String?
    let memory: UInt64?
    let cpu: Double?
    var endpoints: Set<WorkspaceServiceEndpoint> = []

    var parent: pid_t?
    var session: pid_t?
    var commandLine: String?
    var groupMembers: Set<pid_t>?

    func belongs(to leader: WorkspaceProcessID) -> Bool {
        id == leader || (group == leader.pid && ancestors.contains(leader.pid) && id.start >= leader.start)
    }
}

struct WorkspaceServiceSnapshot: Sendable {
    var processes: [WorkspaceProcessID: WorkspaceServiceProcess] = [:]
    var unreadable = Set<WorkspaceServiceEndpoint>()
    var partial = false
    var listenersUnavailable = false
    var sampled = Date()
    var jobSources: [WorkspaceServiceSource] = []
    var origins: [WorkspaceProcessID: WorkspaceProcessIndex.Root] = [:]
    var tracked = Set<WorkspaceProcessID>()

    func listeners(of leader: WorkspaceProcessID?) -> [WorkspaceServiceProcess] {
        guard let leader, processes[leader] != nil else { return [] }
        return processes.values.filter { $0.belongs(to: leader) }
    }

    func conflicts(_ target: WorkspaceServiceEndpoint, excluding leader: WorkspaceProcessID? = nil) -> Bool {
        if hasUnverifiedOwner(of: target) { return true }
        return processes.values.contains { process in
            if let leader, processes[leader] != nil, process.belongs(to: leader) { return false }
            return process.endpoints.contains(where: target.conflicts)
        }
    }

    func hasUnverifiedOwner(of target: WorkspaceServiceEndpoint) -> Bool {
        listenersUnavailable || unreadable.contains {
            target.conflicts(with: $0) || (!target.ipv6 && $0.host == "::" && $0.port == target.port)
        }
    }

    func owns(_ target: WorkspaceServiceEndpoint, leader: WorkspaceProcessID) -> Bool {
        listeners(of: leader).contains { $0.endpoints.contains { $0.covers(target) } } &&
            !conflicts(target, excluding: leader)
    }
}

/// One off-main scan for all windows. lsof is an index of candidate descriptors
/// only. Re-read the kernel socket and process birth time before granting ownership.
actor WorkspaceServiceProbe {
    static let shared = WorkspaceServiceProbe()
    typealias Inventory = [pid_t: [Int32: WorkspaceServiceEndpoint]]
    private let loadListeners: @Sendable () throws -> Inventory

    init(inventory: @escaping @Sendable () throws -> Inventory = { try WorkspaceServiceProbe.inventory() }) {
        loadListeners = inventory
    }

    private var previous: [WorkspaceProcessID: (ticks: UInt64, time: Double)] = [:]

    func read(
        leaders: Set<WorkspaceProcessID>, sources: [WorkspaceServiceSource] = [],
        origins: [WorkspaceProcessID: WorkspaceProcessIndex.Root] = [:]
    ) throws -> WorkspaceServiceSnapshot {
        try Task.checkCancellation()
        var snapshot = WorkspaceServiceSnapshot(jobSources: sources, origins: origins)
        let inventory: Inventory
        do {
            inventory = try loadListeners()
        } catch {
            try Task.checkCancellation()
            // Keep process rows usable, but never approve a port operation without a scan.
            guard !origins.isEmpty else { throw error }
            inventory = [:]
            snapshot.listenersUnavailable = true
        }
        let now = ProcessInfo.processInfo.systemUptime
        var ticks = [WorkspaceProcessID: (ticks: UInt64, time: Double)]()
        let missing = sources.filter { source in
            guard let root = source.agentProcess ?? source.shell else { return false }
            return origins[root] == nil
        }
        let candidatesForJobs = try WorkspaceJobProbe.candidates(missing).union(origins.keys.map(\.pid))
        var arguments = [UInt8](repeating: 0, count: candidatesForJobs.isEmpty ? 0 : Int(ARG_MAX))
        let pids = Set(inventory.keys).union(leaders.map(\.pid)).union(candidatesForJobs)
        for pid in pids {
            try Task.checkCancellation()
            let candidates = inventory[pid] ?? [:]
            guard let id = WorkspaceProcessID.read(pid),
                  var process = describe(id, now: now, ticks: &ticks) else {
                snapshot.unreadable.formUnion(candidates.values)
                continue
            }
            for (descriptor, reported) in candidates {
                if let endpoint = Self.socket(pid, descriptor), endpoint.host == reported.host, endpoint.port == reported.port {
                    process.endpoints.insert(endpoint)
                } else {
                    snapshot.unreadable.insert(reported)
                }
            }
            if origins[id] != nil || (candidatesForJobs.contains(pid) && sources.contains(where: { $0.matches(process) })) {
                process.commandLine = WorkspaceJobProbe.command(pid, buffer: &arguments)
                if process.group == pid { process.groupMembers = WorkspaceJobProbe.members(of: pid) }
            }
            guard WorkspaceProcessID.read(pid) == id else {
                snapshot.unreadable.formUnion(candidates.values)
                continue
            }
            snapshot.processes[id] = process
        }
        snapshot.partial = snapshot.listenersUnavailable || !snapshot.unreadable.isEmpty
        previous = ticks
        return snapshot
    }

    private func describe(
        _ id: WorkspaceProcessID, now: Double,
        ticks: inout [WorkspaceProcessID: (ticks: UInt64, time: Double)]
    ) -> WorkspaceServiceProcess? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(id.pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        guard info.pbi_status != SZOMB else { return nil }
        var task = proc_taskinfo()
        let length = Int32(MemoryLayout.size(ofValue: task))
        var memory: UInt64?
        var cpu: Double?
        if proc_pidinfo(id.pid, PROC_PIDTASKINFO, 0, &task, length) == length {
            memory = task.pti_resident_size
            let total = task.pti_total_user + task.pti_total_system
            if let last = previous[id], now > last.time, total >= last.ticks {
                var scale = mach_timebase_info_data_t()
                mach_timebase_info(&scale)
                cpu = Double(total - last.ticks) * Double(scale.numer) / Double(scale.denom) / 10_000_000 / (now - last.time)
            }
            ticks[id] = (total, now)
        }
        let name = withUnsafeBytes(of: info.pbi_comm) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) ?? "—" }
        return .init(id: id, group: pid_t(bitPattern: info.pbi_pgid), tty: info.e_tdev,
                     foreground: pid_t(bitPattern: info.e_tpgid), ancestors: Self.parents(of: info),
                     name: name, directory: Self.directory(of: id.pid), memory: memory, cpu: cpu,
                     parent: pid_t(bitPattern: info.pbi_ppid), session: getsid(id.pid))
    }

    private static func parents(of info: proc_bsdinfo) -> Set<pid_t> {
        var parents = Set<pid_t>()
        var parent = pid_t(bitPattern: info.pbi_ppid)
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        while parent > 1, parents.count < 64, parents.insert(parent).inserted, parent != getpid() {
            var record = proc_bsdshortinfo()
            guard proc_pidinfo(parent, PROC_PIDT_SHORTBSDINFO, 0, &record, size) == size else { break }
            parent = pid_t(bitPattern: record.pbsi_ppid)
        }
        return parents
    }

    nonisolated static func directory(of pid: pid_t) -> String? {
        var paths = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: paths))
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &paths, size) == size else { return nil }
        return withUnsafeBytes(of: paths.pvi_cdir.vip_path) { bytes in
            guard bytes.first == 47 else { return nil }
            return String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
        }
    }

    private static func socket(_ pid: pid_t, _ descriptor: Int32) -> WorkspaceServiceEndpoint? {
        var record = socket_fdinfo()
        let size = Int32(MemoryLayout.size(ofValue: record))
        guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDSOCKETINFO, &record, size) == size,
              record.psi.soi_kind == SOCKINFO_TCP else { return nil }
        let tcp = record.psi.soi_proto.pri_tcp
        guard tcp.tcpsi_state == TSI_S_LISTEN else { return nil }
        var address = tcp.tcpsi_ini.insi_laddr
        let family = record.psi.soi_family
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if family == AF_INET {
            guard inet_ntop(family, &address.ina_46.i46a_addr4, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        } else {
            guard family == AF_INET6, inet_ntop(family, &address.ina_6, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        }
        let host = String(cString: buffer)
        let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
        let bothFamilies = UInt8(INI_IPV4 | INI_IPV6)
        return .init(host: host, port: Int(port), dualStack: host == "::" && tcp.tcpsi_ini.insi_vflag & bothFamilies == bothFamilies)
    }

    private static func inventory() throws -> [pid_t: [Int32: WorkspaceServiceEndpoint]] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpftn"]
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        // An empty successful scan and an lsof failure can both exit with 1.
        // Keep diagnostics on the drained pipe so the latter cannot look idle.
        process.standardError = pipe
        try process.run()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 ||
                (process.terminationStatus == 1 && data.isEmpty),
              let output = String(data: data, encoding: .utf8) else { throw WorkspaceServiceError.observation }
        var result: [pid_t: [Int32: WorkspaceServiceEndpoint]] = [:]
        var pid: pid_t?
        var descriptor: Int32?
        var ipv6 = false
        for line in output.split(separator: "\n") {
            let value = line.dropFirst()
            switch line.first {
            case "p":
                pid = pid_t(value)
                descriptor = nil
            case "f": descriptor = Int32(value)
            case "t": ipv6 = value == "IPv6"
            case "n":
                guard let pid, let descriptor, let colon = value.lastIndex(of: ":"),
                      let port = Int(value[value.index(after: colon)...]), (1...65535).contains(port) else {
                    throw WorkspaceServiceError.observation
                }
                let host = value[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                let resolved = host == "*" ? (ipv6 ? "::" : "0.0.0.0") : host
                result[pid, default: [:]][descriptor] = .init(host: resolved, port: port)
            default: throw WorkspaceServiceError.observation
            }
        }
        return result
    }
}
