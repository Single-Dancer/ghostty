import AppKit
import Combine

struct WorkspaceCommand: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case build, test, start

        var title: String {
            switch self {
            case .build: return localized("Build")
            case .test: return localized("Test")
            case .start: return localized("Start")
            }
        }
    }

    var id = UUID()
    var name = ""
    var text = ""
    var kind = Kind.build
    var expectedPort: Int?
    var serviceProtocol: WorkspaceServiceProtocol?
    var serviceBind: WorkspaceServiceBind?

    var valid: Bool {
        (expectedPort.map { (1...65535).contains($0) && kind == .start } ?? (serviceProtocol == nil && serviceBind == nil)) &&
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !Ghostty.Shell.containsControlCharacters(name) &&
        !Ghostty.Shell.containsControlCharacters(text.replacingOccurrences(of: "\n", with: "")) &&
        text.utf8.count <= 16_384
    }
}

struct WorkspaceCommandTest {
    enum Scope: Equatable {
        case directory, task, commit(String)

        var title: String {
            switch self {
            case .directory: return localized("Directory history only")
            case .task: return localized("Task test · Revision unverified")
            case .commit(let head): return localized("Task test · Started at \(String(head.prefix(8)))")
            }
        }
    }

    let name: String
    let date: Date
    let status: String
    let scope: Scope
}

/// Launching needs a verified directory, but a running process can outlive it.
struct WorkspaceCommandDestination {
    let root: WorkspaceFilesRoot?
    let failure: Error?

    init(directory: URL, failure: Error? = nil) {
        do {
            if let failure { throw failure }
            root = try WorkspaceFilesRoot(directory)
            self.failure = nil
        } catch {
            root = nil
            self.failure = error
        }
    }

    @MainActor
    func selected(in runs: [WorkspaceCommandRun], id: ObjectIdentifier?) -> WorkspaceCommandRun? {
        if let selected = runs.first(where: { $0.id == id }) { return selected }
        if let root, let local = runs.first(where: { $0.root == root }) { return local }
        return runs.first(where: { $0.state.active }) ?? runs.first
    }
}

enum WorkspaceCommandsError: LocalizedError {
    case storage, invalid, changed, busy

    var errorDescription: String? {
        switch self {
        case .storage: return localized("Cannot read the saved commands. The original data was preserved.")
        case .invalid: return localized("Enter a name and a command without control characters, up to 16 KiB.")
        case .changed: return localized("This command has changed. Select it again.")
        case .busy: return localized("Stop the running command first.")
        }
    }
}

/// Only the user's own preferences are a command source. Never import commands
/// from the working directory or persist process output with the definitions.
@MainActor
final class WorkspaceCommandsStore: ObservableObject {
    static let shared = WorkspaceCommandsStore(defaults: .standard, catalog: .shared)
    private static let key = "TerminalWorkspaceCommands"
    private let defaults: UserDefaults
    private var observers = Set<AnyCancellable>()
    private(set) var storageError: Error?
    @Published private var byProject: [UUID: [WorkspaceCommand]] = [:]
    @Published private(set) var runs = [WorkspaceCommandRun]()
    @Published var serviceFailures = [WorkspaceServiceTarget.Key: ServiceFailure]()
    var reservations = Set<WorkspaceServiceTarget.Key>()
    @Published var serviceBatches = [WorkspaceServiceBatch]()

    init(defaults: UserDefaults, catalog: WorkspaceCatalog? = nil) {
        self.defaults = defaults
        if let stored = defaults.object(forKey: Self.key) {
            do {
                guard let data = stored as? Data else { throw WorkspaceCommandsError.storage }
                let saved = try PropertyListDecoder().decode([UUID: [WorkspaceCommand]].self, from: data)
                guard saved.values.allSatisfy({ items in
                    Set(items.map(\.id)).count == items.count && items.allSatisfy(\.valid)
                }) else { throw WorkspaceCommandsError.storage }
                byProject = saved
            } catch {
                storageError = WorkspaceCommandsError.storage
            }
        }
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.runs.forEach { $0.stop(immediately: true) }
            }.store(in: &observers)
        catalog?.$projects.sink { [weak self] projects in
            // Once a project is removed its Stop button is no longer reachable.
            for run in self?.runs ?? [] where !projects.contains(where: { $0.id == run.projectID }) {
                run.stop()
            }
        }.store(in: &observers)
    }

    func commands(for projectID: UUID) -> [WorkspaceCommand] { byProject[projectID] ?? [] }

    func change(projectID: UUID, from original: WorkspaceCommand?, to updated: WorkspaceCommand?) throws {
        if let storageError { throw storageError }
        guard let id = original?.id ?? updated?.id else { throw WorkspaceCommandsError.invalid }
        if let updated, !updated.valid || updated.id != id { throw WorkspaceCommandsError.invalid }
        var items = commands(for: projectID)
        let entry = items.firstIndex { $0.id == id }
        guard entry.map({ items[$0] }) == original else { throw WorkspaceCommandsError.changed }
        guard !reservations.contains(where: { $0.project == projectID && $0.command == id }),
              !runs.contains(where: { $0.projectID == projectID && $0.command.id == id && $0.state.active }) else {
            throw WorkspaceCommandsError.busy
        }
        if let entry {
            if let updated { items[entry] = updated } else { items.remove(at: entry) }
        } else if let updated {
            items.append(updated)
        }
        var next = byProject
        next[projectID] = items.isEmpty ? nil : items
        defaults.set(try PropertyListEncoder().encode(next), forKey: Self.key)
        byProject = next
        serviceFailures = serviceFailures.filter { $0.key.project != projectID || $0.key.command != id }
    }

    @discardableResult
    func run(
        _ command: WorkspaceCommand, projectID: UUID, root: WorkspaceFilesRoot, origin: WorkspaceTestOrigin? = nil
    ) throws -> WorkspaceCommandRun {
        guard command.expectedPort == nil else { throw WorkspaceServiceError.observation }
        guard !reservations.contains(.init(project: projectID, command: command.id, root: root)) else {
            throw WorkspaceCommandsError.busy
        }
        return try spawn(command, projectID: projectID, root: root, origin: origin)
    }

    func spawn(
        _ command: WorkspaceCommand, projectID: UUID, root: WorkspaceFilesRoot,
        origin: WorkspaceTestOrigin? = nil, target: WorkspaceServiceTarget? = nil
    ) throws -> WorkspaceCommandRun {
        guard command.valid, commands(for: projectID).contains(where: { $0.matches(command) }) else { throw WorkspaceCommandsError.changed }
        if command.kind == .start {
            guard activeService(.init(project: projectID, command: command.id, root: root)) == nil else {
                throw WorkspaceCommandsError.busy
            }
        } else if runs.contains(where: { $0.projectID == projectID && $0.root == root && $0.command.id == command.id && $0.state.active }) {
            throw WorkspaceCommandsError.busy
        }
        let run = try WorkspaceCommandRun(command: command, projectID: projectID, root: root, origin: origin, serviceTarget: target)
        runs.insert(run, at: 0)
        let taskID = command.kind == .test ? origin?.agent?.taskID : nil
        run.onFinish = { [weak self, weak run] in
            if let taskID, let run { WorkspaceTaskHistory.shared.recordTest(run, id: taskID) }
            guard let self else { return }
            // Keep output bounded across many commands without losing Stop for live runs.
            var finished = 0
            runs = runs.filter { run in
                if run.state.active { return true }
                finished += 1
                return finished <= 24
            }
        }
        return run
    }

    func latestTest(projectID: UUID, directory: URL) -> WorkspaceCommandTest? {
        guard let root = try? WorkspaceFilesRoot(directory) else { return nil }
        return latestTest(projectID: projectID, root: root)
    }

    func latestTest(
        projectID: UUID, root: WorkspaceFilesRoot, for agent: WorkspaceAgentSession? = nil,
        version: WorkspaceAcceptanceVersion? = nil
    ) -> WorkspaceCommandTest? {
        let tests = runs.filter {
            $0.projectID == projectID && $0.root == root && $0.command.kind == .test
        }
        // A second session in the same directory must not displace this task's test.
        if let agent {
            for test in tests {
                guard let scope = test.origin?.scope(for: agent, version: version), scope != .directory else { continue }
                return .init(name: test.command.name, date: test.date, status: test.state.title, scope: scope)
            }
        }
        guard let run = tests.first else { return nil }
        return .init(name: run.command.name, date: run.date, status: run.state.title, scope: .directory)
    }
}
