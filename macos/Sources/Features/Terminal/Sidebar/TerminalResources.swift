import AppKit
import Combine
import Darwin
import Foundation

/// System-wide readings, independent of the shell or command in a tab.
struct TerminalResources: Equatable {
    struct Ticks: Equatable {
        let user: UInt32
        let system: UInt32
        let idle: UInt32
        let nice: UInt32

        func usage(since previous: Self) -> Int? {
            // The Mach counters wrap independently, including on long-lived Macs.
            let busy = UInt64(user &- previous.user) + UInt64(system &- previous.system) +
                UInt64(nice &- previous.nice)
            let total = busy + UInt64(idle &- previous.idle)
            guard total > 0 else { return nil }
            return Int((Double(busy) * 100 / Double(total)).rounded())
        }
    }

    private var ticks: Ticks?
    private(set) var cpu: Int?
    private(set) var memory: UInt64?
    private(set) var disk: UInt64?

    static func read(after previous: Self) -> Self {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var sample = Self()
        sample.ticks = cpuTicks(host)
        if let last = previous.ticks {
            sample.cpu = sample.ticks?.usage(since: last)
        }
        sample.memory = usedMemory(host)
        sample.disk = availableDisk()
        return sample
    }

    private static func cpuTicks(_ host: host_t) -> Ticks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let ticks = info.cpu_ticks
        return Ticks(user: ticks.0, system: ticks.1, idle: ticks.2, nice: ticks.3)
    }

    private static func usedMemory(_ host: host_t) -> UInt64? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // Count app, wired, and compressed pages, excluding reclaimable file cache.
        let app = info.internal_page_count - min(info.internal_page_count, info.purgeable_count)
        let pages = UInt64(app) + UInt64(info.wire_count) + UInt64(info.compressor_page_count)
        return pages * UInt64(vm_kernel_page_size)
    }

    private static func availableDisk() -> UInt64? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        do {
            let values = try home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            return values.volumeAvailableCapacityForImportantUsage.flatMap(UInt64.init(exactly:))
        } catch {
            Ghostty.logger.error("Sidebar disk capacity unavailable: \(error.localizedDescription)")
            return nil
        }
    }

    static func capacity(_ bytes: UInt64?) -> String {
        guard let bytes else { return "—" }
        let unit: UInt64 = 1 << 30
        let gibibytes = Double(bytes) / Double(unit)
        if gibibytes >= 1024 {
            return String(format: "%.1fT", gibibytes / 1024)
        }
        return "\(Int(gibibytes.rounded()))G"
    }
}

/// All displayed sidebars share one sampler. When the last footer goes away,
/// its subscription goes away too, including the timer.
@MainActor
final class TerminalResourceMonitor: ObservableObject {
    private static weak var active: TerminalResourceMonitor?
    @Published private(set) var sample = TerminalResources()

    static func shared() -> TerminalResourceMonitor {
        if let active { return active }
        let monitor = TerminalResourceMonitor()
        active = monitor
        return monitor
    }

    private init() {
        let queue = DispatchQueue(label: "ghostty.sidebar.resources", qos: .utility)
        NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .filter { $0.object is TerminalWindow }
            .map { _ in () }
            .prepend(())
            // Let AppKit finish swapping the outgoing and incoming native tabs.
            .receive(on: DispatchQueue.main)
            .map { NSApp.windows.contains { $0 is TerminalWindow && $0.occlusionState.contains(.visible) } }
            .removeDuplicates()
            .map { visible -> AnyPublisher<TerminalResources, Never> in
                guard visible else { return Empty().eraseToAnyPublisher() }
                // Start a fresh CPU interval after being hidden. Disk capacity
                // queries also involve the system's purgeable space service.
                return Timer.publish(every: 2, tolerance: 0.3, on: .main, in: .common)
                    .autoconnect()
                    .prepend(Date())
                    .receive(on: queue)
                    .scan(TerminalResources()) { previous, _ in TerminalResources.read(after: previous) }
                    .receive(on: DispatchQueue.main)
                    .eraseToAnyPublisher()
            }
            .switchToLatest()
            .assign(to: &$sample)
    }
}
