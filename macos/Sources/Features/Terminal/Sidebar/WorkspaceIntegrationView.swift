import SwiftUI

struct WorkspaceIntegrationView: View {
    let sessions: [WorkspaceOverview.Session]
    let repair: (WorkspaceHandoff) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @ObservedObject private var acceptance = WorkspaceAcceptanceStore.shared
    @ObservedObject private var commands = WorkspaceCommandsStore.shared
    @StateObject private var checks = WorkspaceIntegrationChecks()
    @State private var failureReview: WorkspaceIntegrationChecks.FailureReview?
    @State private var pendingRepair: WorkspaceHandoff?
    @State private var selectedCommands: Set<UUID>?
    @State private var selected: Set<UUID>
    @State private var plan: WorkspaceIntegration?
    @State private var errorText: String?
    @State private var refresh = 0
    @State private var confirming = false
    @State private var merging = false
    @State private var complete = false

    init(sessions: [WorkspaceOverview.Session], repair: @escaping (WorkspaceHandoff) -> Void) {
        self.sessions = sessions
        self.repair = repair
        _selected = State(initialValue: Set(sessions.map(\.id)))
    }

    private struct Request: Equatable {
        let selected: Set<UUID>
        let refresh: Int
    }

    private var chosen: [WorkspaceOverview.Session] { sessions.filter { selected.contains($0.id) } }

    private var availableCommands: [WorkspaceCommand] {
        guard let project = chosen.first?.surface.workspaceAgent?.launchProjectID else { return [] }
        let items = commands.commands(for: project)
        return items.filter { $0.kind == .build } + items.filter { $0.kind == .test }
    }

    private var checkRequest: WorkspaceIntegrationChecks.Request? {
        guard let plan, plan.canMerge, commands.storageError == nil,
              let project = chosen.first?.surface.workspaceAgent?.launchProjectID,
              (try? validateSelection(for: plan)) != nil else { return nil }
        let selected = availableCommands.filter { selectedCommands?.contains($0.id) ?? ($0.kind == .test) }
        return .init(plan: plan, projectID: project, commands: selected)
    }

    private func readyToMerge(_ request: WorkspaceIntegrationChecks.Request?) -> Bool {
        guard let request else { return false }
        return checks.allowsMerge(request, hasTests: availableCommands.contains { $0.kind == .test })
    }

    var body: some View {
        let frame = sessions.first?.surface.window?.contentView?.bounds.size ?? CGSize(width: 640, height: 560)
        let sheetWidth = max(270, min(460, frame.width - 72))
        let request = Request(selected: selected, refresh: refresh)
        let check = checkRequest
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Merge Task Results").font(.headline)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(merging)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(sessions) { session in
                        Toggle(isOn: binding(session.id)) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: session.title(hidden: true)).fontWeight(.medium)
                                if let tree = session.surface.workspaceAgent?.worktree {
                                    Text(verbatim: tree.directory.path).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle).help(tree.directory.path)
                                } else {
                                    Text("Main Worktree").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(merging || complete || checks.phase.active)
                    }
                    Divider()
                    if let errorText {
                        Text(verbatim: errorText).foregroundStyle(.red).textSelection(.enabled)
                    } else if complete {
                        Label("Merged. Worktrees and branches were kept.", systemImage: "checkmark.circle")
                    } else if let plan {
                        details(plan, check: check, width: sheetWidth)
                    } else if !selected.isEmpty {
                        ProgressView("Checking for conflicts…").controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(3)
            }
            if !complete {
                Divider()
                HStack {
                    if checks.phase.active {
                        Button("Stop") { checks.cancel() }.disabled(checks.phase == .stopping)
                    } else {
                        Button("Refresh") { plan = nil; refresh += 1 }
                    }
                    Spacer()
                    if merging { ProgressView().controlSize(.small) }
                    Button("Merge…") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!readyToMerge(check))
                }
                .disabled(merging)
            }
        }
        .padding(16)
        .frame(width: max(288, min(560, frame.width - 36)), height: max(280, min(500, frame.height - 80)))
        .interactiveDismissDisabled(merging)
        .interfaceLanguage()
        .task(id: request) { await prepare() }
        .onChange(of: check) { checks.selectionChanged(to: $0) }
        .onDisappear { checks.cancel(); checks.stopWatching() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            checks.cancel(immediately: true)
        }
        // Keep the editor alive even if a changed project invalidates the checks view.
        .sheet(item: $failureReview, onDismiss: finishRepair) { draft in
            WorkspaceIntegrationFailure(draft: draft, width: sheetWidth, prepare: prepareRepair)
        }
        .alert("Merge Task Results", isPresented: $confirming, presenting: plan) { plan in
            Button("Cancel", role: .cancel) {}
            Button("Merge") { apply(plan) }
        } message: { plan in
            Text("Merge \(plan.preview.steps.count) branches into \(plan.target.branch) in order? Earlier merges will be kept if a later step fails.")
        }
    }

    private func binding(_ id: UUID) -> Binding<Bool> {
        Binding(get: { selected.contains(id) }, set: { enabled in
            plan = nil
            if enabled { selected.insert(id) } else { selected.remove(id) }
        })
    }

    @ViewBuilder
    private func details(_ plan: WorkspaceIntegration, check: WorkspaceIntegrationChecks.Request?, width: CGFloat) -> some View {
        Text("Merge into").font(.caption).foregroundStyle(.secondary)
        revision(plan.target)
        Text(verbatim: plan.target.root.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        ForEach(plan.sources, id: \.snapshot.root) { source in revision(source.snapshot) }
        if !plan.preview.conflicts.isEmpty {
            Label("Conflicts", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Text(verbatim: plan.preview.conflicts.joined(separator: "\n")).font(.callout.monospaced()).textSelection(.enabled)
        } else if plan.preview.steps.isEmpty {
            Text("Already merged").foregroundStyle(.secondary)
        } else {
            Label("No conflicts predicted", systemImage: "checkmark.circle")
            Divider()
            if let check {
                WorkspaceIntegrationChecksView(
                    checks: checks, request: check, options: availableCommands, sheetWidth: width,
                    selected: $selectedCommands, confirm: confirmChecks, reviewFailure: { failureReview = $0 }
                )
                .disabled(merging)
            } else {
                Text(verbatim: commands.storageError?.localizedDescription ?? Self.unaccepted.localizedDescription)
                    .foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private func revision(_ snapshot: GitChangeSnapshot) -> some View {
        Label {
            Text(verbatim: "\(snapshot.branch) · \(snapshot.head.prefix(12))")
                .font(.callout.monospaced()).textSelection(.enabled).help(snapshot.head)
        } icon: { Image(systemName: "arrow.triangle.branch") }
    }

    private func prepare() async {
        checks.reset()
        plan = nil
        errorText = nil
        guard !selected.isEmpty else { return }
        do {
            let candidates = chosen
            guard let project = WorkspaceHandoff.project(for: candidates, in: catalog) else {
                throw WorkspaceLaunchError.directoryChanged
            }
            let trees = candidates.compactMap { $0.surface.workspaceAgent?.worktree }
            guard trees.count == candidates.count else { throw Self.unaccepted }
            let result = try await WorkspaceIntegration.prepare(in: project.directory, trees: trees)
            try Task.checkCancellation()
            try validateSelection(for: result)
            plan = result
        } catch {
            if !Task.isCancelled { errorText = error.localizedDescription }
        }
    }

    private func prepareRepair(_ draft: WorkspaceIntegrationChecks.FailureReview) throws {
        try confirmChecks(draft.request)
        guard let project = WorkspaceHandoff.project(for: chosen, in: catalog) else {
            throw WorkspaceLaunchError.directoryChanged
        }
        pendingRepair = try checks.repairHandoff(draft.summary, for: draft.request, in: project)
    }

    private func finishRepair() {
        guard let pendingRepair else { return }
        self.pendingRepair = nil
        repair(pendingRepair)
    }

    private func confirmChecks(_ request: WorkspaceIntegrationChecks.Request) throws {
        try validateSelection(for: request.plan)
        guard checkRequest == request else { throw WorkspaceCommandsError.changed }
    }

    private static var unaccepted: WorkspaceGitError {
        .gitMessage("Select accepted tasks in separate worktrees. Commit their changes and approve the current revision first.")
    }

    private func validateSelection(for plan: WorkspaceIntegration) throws {
        let candidates = chosen
        guard WorkspaceHandoff.project(for: candidates, in: catalog)?.directory == plan.target.root else {
            throw WorkspaceLaunchError.directoryChanged
        }
        for session in candidates {
            guard let agent = session.surface.workspaceAgent, let tree = agent.worktree,
                  let source = plan.sources.first(where: { $0.tree == tree })?.snapshot,
                  acceptance.accepted(for: agent, head: source.head, branch: source.branch) else {
                throw Self.unaccepted
            }
        }
    }

    private func apply(_ plan: WorkspaceIntegration) {
        guard !merging, !complete, readyToMerge(checkRequest), self.plan?.id == plan.id else { return }
        checks.stopWatching()
        merging = true
        Task { @MainActor in
            defer { merging = false }
            do {
                try await plan.merge {
                    try validateSelection(for: plan)
                    guard readyToMerge(checkRequest), self.plan?.id == plan.id else { throw WorkspaceCommandsError.changed }
                }
                complete = true
            } catch {
                self.plan = nil
                errorText = localized("Merge stopped. Check Git before retrying. \(error.localizedDescription)")
            }
        }
    }
}
