import Combine
import Foundation

extension WorkspaceCommandsStore {
    /// Bound recent history like the command log. A live reuse claim must
    /// remain visible for as long as another launch can ask to stop its owner.
    func recordLaunch(_ batch: WorkspaceServiceBatch) {
        let active = Set(runs.filter(\.state.active).map(\.instanceID))
        var finished = 0
        let recent = serviceBatches.filter { item in
            if item.launching || item.stopping || item.entries.contains(where: {
                !$0.released && $0.instance.map(active.contains) == true
            }) { return true }
            finished += 1
            return finished <= 24
        }
        serviceBatches = [batch] + recent
    }
}

extension WorkspaceTemplate {
    /// Choose the earliest eligible definition to preserve order for old templates.
    func orderedServices() throws -> [UUID] {
        let ids = Set(serviceIDs)
        let edges = dependencies ?? [:]
        guard ids.count == serviceIDs.count, Set(edges.keys).isSubset(of: ids),
              edges.values.allSatisfy({ Set($0).count == $0.count && Set($0).isSubset(of: ids) }) else {
            throw WorkspaceServiceError.invalidDependencies
        }
        var order: [UUID] = []
        var resolved = Set<UUID>()
        while order.count < ids.count {
            guard let next = serviceIDs.first(where: {
                !resolved.contains($0) && resolved.isSuperset(of: edges[$0] ?? [])
            }) else { throw WorkspaceServiceError.invalidDependencies }
            order.append(next)
            resolved.insert(next)
        }
        return order
    }
}

/// Keep only the identities, never a second copy of any service output.
/// Releasing a reuse claim does not transfer ownership to the borrower.
@MainActor
final class WorkspaceServiceBatch: ObservableObject, Identifiable {
    struct Entry: Identifiable {
        let id: UUID
        let name: String
        var reused = false
        var instance: UUID?
        var failure: String?
        var blocked = false
        var released = false
        var retryable: Bool { failure != nil || blocked || instance == nil }

        var status: String {
            if let failure { return failure }
            if blocked { return localized("Blocked") }
            if released { return reused ? localized("Reused · Keep running") : localized("Released") }
            guard instance != nil else { return localized("Not started") }
            return reused ? localized("Reused") : localized("Started")
        }
    }

    struct Stop: Identifiable, Equatable {
        let id: UUID
        let name: String
        let instance: UUID
        let reason: String?
    }

    let id = UUID()
    let date = Date()
    let template: WorkspaceTemplate
    @Published var entries: [Entry]
    @Published var launching = true
    @Published private(set) var stopping = false
    @Published var cancelled = false
    private var completions = Set<AnyCancellable>()

    init(_ template: WorkspaceTemplate, services: [WorkspaceCommand]) {
        self.template = template
        entries = services.map { Entry(id: $0.id, name: $0.name) }
    }

    // Commit a reuse claim only after this step and its prerequisites passed.
    // A portless command may fail long after its launch has returned.
    func record(_ run: WorkspaceCommandRun, at index: Int, reused: Bool) {
        entries[index].reused = reused
        entries[index].instance = run.instanceID
        run.$state.first { !$0.active }.sink { [weak self] state in
            guard let self, !entries[index].released, state != .stopped, state != .exited(0) else { return }
            entries[index].failure = state.title
        }.store(in: &completions)
    }

    var canRetry: Bool { !launching && !stopping && entries.contains(where: \.retryable) }

    var retryIDs: Set<UUID> { Set(entries.filter(\.retryable).map(\.id)) }

    var retryScope: Set<UUID> {
        var scope = retryIDs
        // Entries are in dependency order. Walking backwards includes transitive
        // prerequisites without replaying unrelated successful services.
        for entry in entries.reversed() where scope.contains(entry.id) {
            scope.formUnion(template.dependencies?[entry.id] ?? [])
        }
        return scope
    }

    func run(for entry: Entry, in commands: WorkspaceCommandsStore) -> WorkspaceCommandRun? {
        commands.runs.first { $0.instanceID == entry.instance && $0.projectID == template.projectID &&
            $0.command.kind == .start && $0.command.id == entry.id }
    }

    func stopPlan(in commands: WorkspaceCommandsStore) -> [Stop] {
        entries.reversed().compactMap { entry in
            guard let instance = entry.instance, !entry.released else { return nil }
            let reason: String?
            if entry.reused {
                reason = localized("Reused · Keep running")
            } else if commands.serviceBatches.contains(where: { batch in
                batch !== self && batch.entries.contains { $0.instance == instance && !$0.released }
            }) {
                reason = localized("Shared with another launch")
            } else if let current = run(for: entry, in: commands), current.state == .running, current.ownsLeader {
                reason = nil
            } else {
                reason = localized("Stopped, replaced or unverified")
            }
            return Stop(id: entry.id, name: entry.name, instance: instance, reason: reason)
        }
    }

    func stop(_ preview: [Stop], in commands: WorkspaceCommandsStore) async throws {
        guard !launching, !stopping, preview == stopPlan(in: commands) else { throw WorkspaceTemplateError.changed }
        stopping = true
        defer { stopping = false }
        for item in preview {
            try Task.checkCancellation()
            guard let index = entries.firstIndex(where: { $0.instance == item.instance }),
                  stopPlan(in: commands).contains(item) else { throw WorkspaceTemplateError.changed }
            if entries[index].reused {
                entries[index].released = true
            } else if item.reason == nil {
                guard let run = run(for: entries[index], in: commands) else { throw WorkspaceServiceError.identity }
                try await run.stopAndWait()
                entries[index].released = true
            }
        }
    }
}
