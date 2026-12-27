import SwiftUI

struct WorkspaceIntegrationChecksView: View {
    typealias Request = WorkspaceIntegrationChecks.Request
    @ObservedObject var checks: WorkspaceIntegrationChecks
    let request: Request
    let options: [WorkspaceCommand]
    let sheetWidth: CGFloat
    @Binding var selected: Set<UUID>?
    let confirm: @MainActor (Request) throws -> Void
    let reviewFailure: (WorkspaceIntegrationChecks.FailureReview) -> Void
    @State private var proposed: Request?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Integration Checks").font(.headline)
            if options.isEmpty {
                Text("No project tests or builds configured.").foregroundStyle(.secondary)
            } else {
                ForEach(options) { command in
                    Toggle(isOn: selection(for: command)) {
                        Text(verbatim: "\(command.kind.title) · \(command.name)")
                            .lineLimit(2).truncationMode(.middle).help(command.text)
                    }
                    .disabled(checks.phase.active)
                }
                if request.commands.isEmpty && !checks.allowsMerge(request, hasTests: options.contains { $0.kind == .test }) {
                    Text("Select a check to run before merging.").foregroundStyle(.secondary)
                } else if request.commands.contains(where: { !$0.valid }) {
                    Text(verbatim: WorkspaceCommandsError.invalid.localizedDescription).foregroundStyle(.red)
                }
                if !checks.phase.active {
                    Button {
                        proposed = request
                    } label: {
                        if checks.phase == .idle { Text("Run Checks…") } else { Text("Run Again…") }
                    }
                    .disabled(request.commands.isEmpty || request.commands.contains { !$0.valid })
                }
            }
            status
            ForEach(checks.runs) { run in WorkspaceIntegrationLog(run: run) }
        }
        .sheet(item: $proposed) { review($0) }
    }

    private func selection(for command: WorkspaceCommand) -> Binding<Bool> {
        Binding(get: { request.commands.contains(command) }, set: { enabled in
            var ids = Set(request.commands.map(\.id))
            if enabled { ids.insert(command.id) } else { ids.remove(command.id) }
            selected = ids
        })
    }

    @ViewBuilder private var status: some View {
        switch checks.phase {
        case .idle:
            EmptyView()
        case .preparing:
            ProgressView("Preparing temporary repository…").controlSize(.small)
        case .running:
            ProgressView("Checking merged files…").controlSize(.small)
        case .stopping:
            ProgressView("Stopping…").controlSize(.small)
        case .stopped:
            Label("Stopped", systemImage: "stop.circle")
        case .failed(let reason):
            Label("Integration check failed", systemImage: "xmark.circle").foregroundStyle(.red)
            Text(verbatim: reason).font(.callout).textSelection(.enabled)
            Button("Review Failure…") {
                if let draft = checks.reviewFailure(for: request) { reviewFailure(draft) }
            }
        case .passed:
            if let tree = request.plan.preview.steps.last?.tree {
                Label("Checks passed · \(String(tree.prefix(12)))", systemImage: "checkmark.circle")
                    .foregroundStyle(.green).help(tree)
            }
        case .stale:
            Label("Checks are out of date. Refresh or run again.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
    }

    private func review(_ proposal: Request) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run Integration Checks?").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Commands run in order on the merged files in a temporary repository. They are not sandboxed and can access other files and the network.")
                    if let tree = proposal.plan.preview.steps.last?.tree {
                        Text("Preview tree · \(tree)").font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    ForEach(proposal.commands) { command in
                        Text(verbatim: command.name).fontWeight(.medium)
                        Text(verbatim: command.text).font(.callout.monospaced())
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Cancel") { proposed = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Run") {
                    proposed = nil
                    checks.start(proposal) { try confirm(proposal) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(proposal != request)
            }
        }
        .padding(16)
        .frame(width: sheetWidth, height: 320)
        .interfaceLanguage()
    }
}

private struct WorkspaceIntegrationLog: View {
    @ObservedObject var run: WorkspaceCommandRun

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "\(run.command.name) · \(run.state.title)").font(.callout).fontWeight(.medium)
            if run.truncated { Text("Showing the last 64 KiB").font(.caption).foregroundStyle(.secondary) }
            if !run.output.isEmpty {
                ScrollView {
                    Text(verbatim: run.output).font(.callout.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 112)
            }
        }
    }
}

struct WorkspaceIntegrationFailure: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: WorkspaceIntegrationChecks.FailureReview
    let width: CGFloat
    let prepare: (WorkspaceIntegrationChecks.FailureReview) throws -> Void
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review Failure Summary").font(.headline)
            Text("Remove any sensitive details before sharing with an agent.").foregroundStyle(.secondary)
            TextEditor(text: $draft.summary).font(.callout.monospaced())
            if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Copy Summary") {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(draft.summary, forType: .string) {
                        dismiss()
                    } else {
                        failure = localized("Could not copy the summary.")
                    }
                }
                .disabled(draft.summary.isEmpty)
            }
            Button("Prepare Repair Task…") {
                do {
                    try prepare(draft)
                    dismiss()
                } catch {
                    failure = error.localizedDescription
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(draft.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(16)
        .frame(width: width, height: 360)
        .interfaceLanguage()
    }
}
