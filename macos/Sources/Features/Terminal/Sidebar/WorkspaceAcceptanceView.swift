import SwiftUI

struct WorkspaceAcceptanceView: View {
    let session: WorkspaceOverview.Session
    @ObservedObject var agent: WorkspaceAgentSession
    let item: WorkspaceHandoff.Item
    let open: () -> Void
    let reassign: () -> Void

    @ObservedObject private var decisions = WorkspaceAcceptanceStore.shared
    @ObservedObject private var commands = WorkspaceCommandsStore.shared
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @State private var confirmation: WorkspaceCommand?
    @State private var pending: Task<Void, Never>?
    @State private var failure: String?

    private var tests: [WorkspaceCommand] {
        guard let project = item.testProject(for: agent) else { return [] }
        return commands.commands(for: project).filter { $0.kind == .test }
    }

    private var ready: Bool {
        let status = agent.status
        return ([.idle, .unknown].contains(status.phase) && status.receivedStop) || status.phase == .exited
    }

    var body: some View {
        let eligible = WorkspaceHandoff.project(for: [session], in: catalog) != nil
        let recent = item.test(for: agent, in: commands)
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let recent {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: recent.scope.title).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: "\(recent.name) · \(recent.status) · \(recent.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout)
                    }
                } else {
                    Text("No recorded test run in this directory").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if eligible, !tests.isEmpty {
                    Menu {
                        ForEach(tests) { test in
                            Button { confirmation = test } label: { Text(verbatim: test.name) }
                        }
                    } label: {
                        Label("Run Test…", systemImage: "testtube.2")
                    }
                    .fixedSize()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if let error = commands.storageError?.localizedDescription ?? failure {
                Text(verbatim: error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if eligible {
                HStack(spacing: 8) {
                    if let decision = decisions.decision(for: agent) {
                        Text(verbatim: decision.title).fontWeight(.medium)
                        Button("Undo") { decisions.undo(for: agent) }.buttonStyle(.link)
                        if decision == .changesRequested {
                            Spacer(minLength: 0)
                            if agent.status.phase.finished {
                                Button("Reassign…", action: reassign)
                            } else {
                                Button("Continue Editing", action: open)
                            }
                        }
                    } else {
                        Button("Accept") { decide(.accepted) }
                            .disabled(!ready)
                        Button("Request Changes") { decide(.changesRequested) }
                            .disabled(!ready && ![.failed, .turnFailed].contains(agent.status.phase))
                    }
                    if pending != nil { ProgressView().controlSize(.small) }
                }
                .controlSize(.small)
            }
        }
        .disabled(pending != nil)
        .onDisappear { pending?.cancel() }
        .sheet(item: $confirmation) { command in
            testConfirmation(command)
        }
    }

    private func testConfirmation(_ command: WorkspaceCommand) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run “\(command.name)” here?").font(.headline).lineLimit(2).help(command.name)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: agent.launchRoot.directory.path).foregroundStyle(.secondary)
                    Text(verbatim: command.text).font(.system(.callout, design: .monospaced))
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Cancel") { confirmation = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Run") {
                    confirmation = nil
                    perform {
                        try await item.run(command, for: session, in: catalog, commands: commands)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: min(470, max(280, (session.surface.window?.frame.width ?? 500) - 40)), height: 250)
        .interfaceLanguage()
    }

    private func decide(_ decision: WorkspaceAcceptanceDecision) {
        perform {
            try await item.validate(for: session, in: catalog)
            decisions.set(decision, for: agent, item: item)
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard pending == nil else { return }
        failure = nil
        pending = Task {
            defer { pending = nil }
            do {
                try await action()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
