import AppKit
import UserNotifications

/// Alerts contain opaque in-process identities only. A later turn can never
/// inherit a delivered notification, even in the same split.
struct WorkspacePendingBatch: Equatable {
    var requests: [UUID: Set<UUID>] = [:]
    var isEmpty: Bool { requests.isEmpty }

    mutating func add(_ ids: Set<UUID>, for instance: UUID) {
        if !ids.isEmpty { requests[instance, default: []].formUnion(ids) }
    }

    func live(in rows: [WorkspacePendingRow]) -> Self {
        var result = Self()
        for row in rows {
            if let ids = requests[row.id] {
                result.add(ids.intersection(row.requestIDs), for: row.id)
            }
        }
        return result
    }

    func content() -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = localized("Needs Attention")
        content.body = localized("Pending sessions: \(requests.count)")
        return content
    }
}

struct WorkspacePendingCoalescer {
    private(set) var deadline: Date?
    private var batch = WorkspacePendingBatch()

    @discardableResult
    mutating func update(
        rows: [WorkspacePendingRow], arrivals: WorkspacePendingBatch, background: Bool, now: Date
    ) -> WorkspacePendingBatch? {
        guard background else {
            self = Self()
            return nil
        }
        batch = batch.live(in: rows)
        if batch.isEmpty { deadline = nil }
        // A busy main run loop can deliver the next event before the expired
        // timer. Keep that event in its own five-second interval.
        let due = takeDue(at: now)
        for (instance, ids) in arrivals.live(in: rows).requests {
            batch.add(ids, for: instance)
        }
        if !batch.isEmpty, deadline == nil { deadline = now.addingTimeInterval(5) }
        return due
    }

    mutating func takeDue(at now: Date) -> WorkspacePendingBatch? {
        guard let deadline, now >= deadline else { return nil }
        defer { self = Self() }
        return batch
    }
}

@MainActor
final class WorkspacePendingNotifications {
    nonisolated static let prefix = "workspace.pending."
    private var coalescer = WorkspacePendingCoalescer()
    private var timer: Timer?
    private var alerts: [String: WorkspacePendingBatch] = [:]
    private var authorizing = Set<String>()

    func update(rows: [WorkspacePendingRow], arrivals: WorkspacePendingBatch, now: Date) {
        let enabled = WorkspacePendingSettings.shared.notificationsEnabled
        let background = enabled && !NSApp.isActive
        for (key, batch) in alerts {
            let live = batch.live(in: rows)
            // Withdraw a stale count. Do not re-alert the other members.
            if !enabled || live.isEmpty || (!background && authorizing.contains(key)) ||
                (!authorizing.contains(key) && live.requests.count != batch.requests.count) {
                remove(key)
            } else {
                alerts[key] = live
            }
        }
        if let batch = coalescer.update(rows: rows, arrivals: arrivals, background: background, now: now) {
            enqueue(batch)
        }
        guard timer?.fireDate != coalescer.deadline else { return }
        timer?.invalidate()
        timer = nil
        guard let deadline = coalescer.deadline else { return }
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { _ in
            MainActor.assumeIsolated { WorkspacePendingCenter.shared.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func enqueue(_ batch: WorkspacePendingBatch) {
        let key = Self.prefix + UUID().uuidString
        alerts[key] = batch
        authorizing.insert(key)
        Task {
            let center = UNUserNotificationCenter.current()
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                    remove(key)
                    return
                }
                // Permission might have been pending for minutes. Re-read
                // actual membership, request identities and foreground state.
                WorkspacePendingCenter.shared.refresh()
                guard let valid = alerts[key], !NSApp.isActive else {
                    remove(key)
                    return
                }
                authorizing.remove(key)
                try await center.add(.init(identifier: key, content: valid.content(), trigger: nil))
                if alerts[key] == nil { remove(key) }
            } catch {
                AppDelegate.logger.error("Unable to deliver pending Agent notification: \(error.localizedDescription, privacy: .private)")
                remove(key)
            }
        }
    }

    func take(_ key: String) -> WorkspacePendingBatch? {
        defer { remove(key) }
        return alerts[key]
    }

    private func remove(_ key: String) {
        alerts[key] = nil
        authorizing.remove(key)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [key])
        center.removeDeliveredNotifications(withIdentifiers: [key])
    }
}
