import Combine
import CoreServices
import Foundation

/// Results belong to one confirmed selection and one merge preview, never
/// to a task worktree's command history.
@MainActor
final class WorkspaceIntegrationChecks: ObservableObject {
    struct Request: Identifiable, Equatable {
        let plan: WorkspaceIntegration
        let projectID: UUID
        let commands: [WorkspaceCommand]
        var id: UUID { plan.id }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.projectID == rhs.projectID && lhs.commands == rhs.commands &&
                zip(lhs.commands, rhs.commands).allSatisfy { $0.text.utf8.elementsEqual($1.text.utf8) }
        }
    }

    struct FailureReview: Identifiable {
        let request: Request
        var summary: String
        var id: UUID { request.id }
    }

    enum Phase: Equatable {
        case idle, preparing, running, stopping, stopped, failed(String), passed, stale

        var active: Bool { self == .preparing || self == .running || self == .stopping }
    }

    private enum Failure: Error {
        case command(String), stale
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var runs = [WorkspaceCommandRun]()
    private var request: Request?
    private var pending: Task<Void, Never>?
    private var watches = [WorkspaceGitPreviewWatch]()

    func allowsMerge(_ current: Request, hasTests: Bool) -> Bool {
        guard current.plan.canMerge, !phase.active else { return false }
        if current.commands.isEmpty {
            // Unchecking a failed build must not immediately unlock Merge.
            return !hasTests && request?.id != current.id
        }
        return phase == .passed && request == current
    }

    func reset() {
        guard !phase.active else { return }
        stopWatching()
        request = nil
        runs = []
        phase = .idle
    }

    func selectionChanged(to current: Request?) {
        guard request != current else { return }
        switch phase {
        case .passed, .failed:
            invalidate()
            runs = []
        case .preparing, .running:
            cancel()
        default: break
        }
    }

    @discardableResult
    func start(_ request: Request, confirm: @escaping @MainActor () throws -> Void) -> Task<Void, Never>? {
        guard !phase.active, request.plan.canMerge, !request.commands.isEmpty,
              request.commands.allSatisfy({ $0.valid && ($0.kind == .test || $0.kind == .build) }) else { return nil }
        reset()
        self.request = request
        phase = .preparing
        pending = Task {
            defer { pending = nil }
            do {
                try confirm()
                try await WorkspaceIntegrationCheckout.withPreview(request.plan) { checkout in
                    try await self.execute(request, in: checkout, confirm: confirm)
                }
                try Task.checkCancellation()
                let since = FSEventsGetCurrentEventId()
                try await revalidate(request.plan)
                try Task.checkCancellation()
                try confirm()
                phase = .passed
                watch(request.plan, since: since)
            } catch is CancellationError {
                phase = .stopped
            } catch Failure.stale {
                phase = .stale
            } catch Failure.command(let reason) {
                phase = .failed(reason)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
        return pending
    }

    func cancel(immediately: Bool = false) {
        guard phase.active else { return }
        phase = .stopping
        pending?.cancel()
        runs.last?.stop(immediately: immediately)
    }

    func stopWatching() {
        watches = []
    }

    private func execute(
        _ request: Request, in checkout: WorkspaceIntegrationCheckout, confirm: @MainActor () throws -> Void
    ) async throws {
        try await revalidate(request.plan)
        try await checkout.validate()
        for command in request.commands {
            try Task.checkCancellation()
            try confirm()
            let run = try WorkspaceCommandRun(
                command: command, projectID: request.projectID, root: checkout.root, isolatedGit: true
            )
            runs.append(run)
            phase = .running
            // Wait for process-group shutdown and the last log bytes before
            // deleting the checkout, including on cancellation.
            await withCheckedContinuation { continuation in run.onFinish = { continuation.resume() } }
            try Task.checkCancellation()
            guard run.state == .exited(0) else { throw Failure.command(run.state.title) }
            try await checkout.validate()
        }
    }

    private func revalidate(_ plan: WorkspaceIntegration) async throws {
        do {
            try await plan.validatePreview()
        } catch {
            try Task.checkCancellation()
            throw Failure.stale
        }
    }

    private func watch(_ plan: WorkspaceIntegration, since: FSEventStreamEventId) {
        // All registrations live in the same common Git directory. The final
        // merge still checks every checkout even if FSEvents is unavailable.
        let roots = [plan.target.root] + plan.sources.map(\.snapshot.root)
        watches = roots.compactMap { root in
            WorkspaceGitPreviewWatch(root: root, checkout: plan.identity, since: since) { [weak self] in
                self?.invalidate()
            }
        }
    }

    private func invalidate() {
        stopWatching()
        phase = .stale
    }

    func reviewFailure(for current: Request) -> FailureReview? {
        guard current == request, let summary = failureSummary else { return nil }
        return FailureReview(request: current, summary: summary)
    }

    // Only the user's reviewed text goes into the new task. Never append the
    // original log after the user has had a chance to redact it.
    func repairHandoff(_ summary: String, for current: Request, in project: WorkspaceProject) throws -> WorkspaceHandoff {
        guard case .failed = phase, current == request,
              current.projectID == project.id, project.directory == current.plan.target.root,
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceCommandsError.changed
        }
        return WorkspaceHandoff(project: project, context: summary)
    }

    var failureSummary: String? {
        guard case .failed(let reason) = phase, let request, let tree = request.plan.preview.steps.last?.tree else { return nil }
        let plan = request.plan
        var lines = [localized("Integration check failed"), reason, "\(plan.target.branch) · \(plan.target.head)"]
        lines += plan.sources.map { "\($0.snapshot.branch) · \($0.snapshot.head)" }
        lines.append(localized("Preview tree · \(tree)"))
        for run in runs {
            lines.append("\(run.command.name) · \(run.state.title)")
            lines.append(run.command.text)
        }
        if let output = runs.last?.output, !output.isEmpty {
            lines.append(localized("Last output"))
            lines.append(String(output.suffix(4096)))
        }
        let controls = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\n\t"))
        return lines.joined(separator: "\n").components(separatedBy: controls).joined(separator: " ")
    }
}
