import SwiftUI

struct WorkspaceConductorMenu: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    let surface: Ghostty.SurfaceView

    var body: some View {
        if model.mode == .workspace, let agent = surface.workspaceAgent, !agent.status.phase.finished,
           agent.status.phase != .unknown, agent.launchProjectID == project.id {
            Button("Coordinate Agent Tasks…") {
                model.toolRequest = .init(page: .conductor(project, surface))
            }
            if let conductor = agent.conductor {
                Button("Revoke Batch", role: .destructive) { conductor.revoke() }
            }
        }
    }
}

struct WorkspaceConductorView: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    let surface: Ghostty.SurfaceView
    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?

    var body: some View {
        let size = model.current.window?.contentView?.bounds.size ?? .zero
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Coordinate Agent Tasks").font(.title3.weight(.semibold))
                Spacer()
                Text(verbatim: project.name).lineLimit(1).truncationMode(.middle)
            }
            Divider()
            if let conductor = surface.workspaceAgent?.conductor {
                WorkspaceConductorPanel(model: model, conductor: conductor)
            } else {
                Text("Allow this agent to propose one batch in this project?").font(.headline)
                Text(verbatim: surface.titleOverride ?? surface.workspaceAgent?.tool.rawValue ?? "—")
                Text(verbatim: project.directory.path).textSelection(.enabled)
                Text("You review the plan before launch. Tool approvals and final acceptance stay with you.")
                    .foregroundStyle(.secondary)
                if let failure { Text(verbatim: failure).foregroundStyle(.red) }
                Spacer()
                HStack {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Allow Planning") {
                        do {
                            _ = try WorkspaceConductor(surface: surface, project: project, catalog: .shared)
                            dismiss()
                        } catch { failure = error.localizedDescription }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(16)
        .frame(width: min(600, max(280, size.width - 36)), height: min(540, max(320, size.height - 72)))
    }
}

private struct WorkspaceConductorPanel: View {
    let model: TerminalSidebarModel
    @ObservedObject var conductor: WorkspaceConductor
    @Environment(\.dismiss) private var dismiss
    @State private var viewed: WorkspaceConductorPlan?
    @State private var navigationFailure: (id: UUID, message: String)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: conductor.project.directory.path).foregroundStyle(.secondary)
                if let plan = conductor.proposal {
                    Text("Tasks (\(plan.tasks.count))").font(.headline)
                    if conductor.dispatch?.sharesDirectory == true {
                        Label("Tasks share a checkout. Changes may overlap.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    Text("Accept prerequisites in Task Results, then close the overview to continue.")
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach(plan.tasks) { task in
                        Divider()
                        row(task)
                    }
                    if let previous = conductor.confirmed {
                        ForEach(previous.tasks.filter { !plan.tasks.map(\.id).contains($0.id) }) { removed in
                            Text(verbatim: "− \(removed.name)").strikethrough()
                        }
                    }
                } else {
                    Text("Waiting for a plan").font(.headline)
                    Text(verbatim: "\"$GHOSTTY_WORKSPACE_CLI\" +workspace-batch list\n\"$GHOSTTY_WORKSPACE_CLI\" +workspace-batch plan < plan.json")
                        .font(.system(.callout, design: .monospaced))
                    Text("Use batch and revision from list. Each task needs a UUID, name, tool, directory, instruction, success criteria and prerequisite IDs.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Text("Revoking stops future launches and updates. Running tasks stay open.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(conductor.revision)
        if let failure = conductor.failure {
            Text(verbatim: failure).foregroundStyle(.red).lineLimit(3).help(failure)
        }
        Divider()
        ViewThatFits(in: .horizontal) {
            HStack { controls }.fixedSize()
            VStack(alignment: .leading) { controls }
        }
        .onAppear { viewed = conductor.proposal }
        .onChange(of: conductor.revoked) { if $0 { dismiss() } }
    }

    @ViewBuilder private var controls: some View {
        Button("Revoke Batch", role: .destructive) {
            conductor.revoke()
            dismiss()
        }
        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        if let plan = conductor.proposal {
            if viewed != plan {
                Button("Review Updated Plan") { viewed = plan }
            } else if conductor.confirmed != plan || conductor.failure != nil || conductor.launched.values.contains(where: \.needsRetry) {
                Button(conductor.confirmed != plan ? localized("Confirm Batch") : localized("Retry Launch")) {
                    do {
                        try conductor.confirm(plan, from: model)
                        dismiss()
                    } catch { conductor.failure = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
                .disabled(conductor.processing)
            }
        }
    }

    @ViewBuilder private func row(_ task: WorkspaceConductorPlan.Work) -> some View {
        let old = conductor.confirmed?.tasks.first { $0.id == task.id }
        let result = conductor.results.first { $0.id == task.id }
        HStack {
            Text(verbatim: task.name).font(.headline)
            Spacer()
            if let result { Text(verbatim: result.state.title).foregroundStyle(.secondary) }
        }
        if let note = result?.state.nextStep {
            Text(verbatim: note).font(.callout).foregroundStyle(.secondary)
        }
        if let old, old != task {
            DisclosureGroup("Previously Approved") { detail(old) }
        } else if old == nil && conductor.confirmed != nil {
            Text("New Task").font(.caption).foregroundStyle(.secondary)
        }
        detail(task)
        if let recipient = conductor.dispatch?.recipients.first(where: { $0.id == task.id }) {
            Text(verbatim: recipient.root.directory.path).font(.callout).foregroundStyle(.secondary)
        }
        if let result, conductor.launched[task.id] != nil {
            let missing = localized("Unverified")
            Text(verbatim: "Git · \(result.head ?? missing)\n\(localized("Test")) · \(result.test ?? missing)\n\(localized("Evidence")) · \(result.evidence?.uuidString ?? missing)")
                .font(.caption).foregroundStyle(.secondary)
            if let tracked = conductor.launched[task.id], tracked.agent != nil {
                Button("Open Session") {
                    if let issue = tracked.navigationIssue(from: model) {
                        navigationFailure = (task.id, issue)
                        return
                    }
                    dismiss()
                    DispatchQueue.main.async {
                        guard conductor.valid, conductor.launched[task.id] === tracked else { return }
                        if !tracked.openSession(from: model) { NSSound.beep() }
                    }
                }
                .buttonStyle(.link)
                if let navigationFailure, navigationFailure.id == task.id {
                    Text(verbatim: navigationFailure.message).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func detail(_ task: WorkspaceConductorPlan.Work) -> some View {
        let dependencies = task.prerequisites.map(\.uuidString).joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "\(task.tool.rawValue) · \(task.id.uuidString)").font(.caption)
            Text(verbatim: [task.worktree, task.directory].compactMap { $0 }.joined(separator: " · ")).font(.callout)
            Text(verbatim: task.instruction)
            Text(verbatim: localized("Success Criteria") + " · " + task.success)
            if !dependencies.isEmpty {
                Text(verbatim: localized("Prerequisites") + " · " + dependencies).font(.caption)
            }
        }
    }
}

extension WorkspaceConductorReport.Result.State {
    var nextStep: String? {
        switch self {
        case .approval, .reply: return localized("Open the session to respond yourself.")
        case .failed, .unknown: return localized("Inspect the session and verify whether it started before retrying.")
        case .rejected, .superseded:
            return localized("Add a new rework task, update pending dependencies, then confirm the revised plan.")
        case .review: return localized("Check the evidence in Task Results before accepting.")
        case .unverified: return localized("No verifiable revision. Dependent tasks remain blocked.")
        case .waiting: return localized("Waiting for launch or for accepted prerequisites.")
        case .needsConfirmation, .accepted, .running: return nil
        }
    }

    var title: String {
        switch self {
        case .needsConfirmation: return localized("Review Tasks")
        case .waiting: return localized("Waiting")
        case .running: return localized("Running")
        case .approval: return localized("Awaiting Approval")
        case .reply: return localized("Awaiting Reply")
        case .failed: return localized("Failed")
        case .review: return localized("Awaiting Review")
        case .rejected: return localized("Changes Requested")
        case .superseded: return localized("Task Replaced")
        case .accepted: return localized("Accepted")
        case .unknown: return localized("Unknown")
        case .unverified: return localized("Unverified")
        }
    }
}
