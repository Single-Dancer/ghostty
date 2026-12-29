import SwiftUI

struct WorkspaceServiceFields: View {
    @Binding var command: WorkspaceCommand
    @Binding var port: String

    var body: some View {
        TextField("Expected TCP port (optional)", text: $port)
        if !port.isEmpty {
            Picker("Listen address", selection: Binding(
                get: { command.serviceBind ?? .loopback }, set: { command.serviceBind = $0 }
            )) {
                ForEach(WorkspaceServiceBind.allCases, id: \.self) { bind in
                    Text(verbatim: bind.rawValue).tag(bind)
                }
            }
            Picker("Protocol", selection: Binding(
                get: { command.serviceProtocol ?? .tcp }, set: { command.serviceProtocol = $0 }
            )) {
                ForEach(WorkspaceServiceProtocol.allCases, id: \.self) { kind in
                    Text(verbatim: kind.rawValue.uppercased()).tag(kind)
                }
            }.pickerStyle(.segmented)
        }
    }
}

struct WorkspaceServiceLaunchView: View {
    let model: TerminalSidebarModel
    let row: WorkspaceServiceRow
    let occupant: WorkspaceServiceRow?
    @Environment(\.dismiss) private var dismiss
    @State private var target: WorkspaceServiceTarget?
    @State private var pending: Task<Void, Never>?
    @State private var error: String?
    @State private var replacing: WorkspaceCommandRun?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: [row.project?.name, row.name].compactMap { $0 }.joined(separator: " · ")).font(.headline)
            if let target {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let occupant {
                            Label(localized("Stop “\(occupant.name)” first?"), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                            Text(verbatim: occupant.directory ?? "—")
                            Text(verbatim: occupant.processes.map { "\($0.name) · PID \($0.id.pid)" }.joined(separator: "\n"))
                            Divider()
                        }
                        Text(verbatim: target.root.directory.path).foregroundStyle(.secondary)
                        Text(verbatim: target.command.text).font(.system(.body, design: .monospaced))
                        if let endpoint = target.command.expectedEndpoint {
                            Text(verbatim: endpoint.address + " · " + (target.command.serviceProtocol ?? .tcp).rawValue.uppercased())
                        }
                        Text("Runs in zsh without user startup files. Commands are saved locally in plain text. Do not include secrets.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            }
            if let error { Text(verbatim: error).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { pending?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if pending != nil { ProgressView().controlSize(.small) }
                Button(occupant != nil ? localized("Stop and Start Again") :
                        (replacing == nil ? localized("Start") : localized("Restart"))) {
                    if let target { launch(target) }
                }.buttonStyle(.borderedProminent).disabled(target == nil || pending != nil)
            }
        }
        .padding(18).frame(width: min(520, max(280, model.windowWidth - 40)), height: 340)
        .onAppear {
            do {
                guard let project = row.project, let command = row.command else { throw WorkspaceCommandsError.changed }
                if row.state.live || row.state == .starting || row.state == .notReady || row.state == .unreadable {
                    guard let run = row.run, run.state == .running else { throw WorkspaceServiceError.identity }
                    replacing = run
                }
                let reviewed = try row.target ?? WorkspaceServiceTarget(
                    project: project, command: command, root: row.run?.root ?? WorkspaceFilesRoot(project.directory)
                )
                try reviewed.check(in: .shared, commands: .shared)
                target = reviewed
            } catch { self.error = error.localizedDescription }
        }
        .onDisappear { pending?.cancel() }
    }

    private func launch(_ target: WorkspaceServiceTarget) {
        guard pending == nil else { return }
        let previousFailure = WorkspaceCommandsStore.shared.serviceFailures[target.key]?.id
        pending = Task { @MainActor in
            defer { pending = nil }
            do {
                if let occupant {
                    guard let expected = row.command?.expectedEndpoint,
                          let endpoint = occupant.endpoints.first(where: expected.conflicts),
                          occupant.run != nil else { throw WorkspaceServiceError.identity }
                    _ = try await WorkspaceServices.shared.verify(occupant, endpoint: endpoint)
                }
                let run = try await WorkspaceCommandsStore.shared.startService(
                    target, in: .shared, replacing: replacing, occupant: occupant?.run
                ) {
                    guard model.mode == .workspace, WorkspaceServices.shared.outputAllowed() else {
                        throw WorkspaceServiceError.privateOutput
                    }
                }
                WorkspaceServices.shared.refresh()
                reveal(run.instanceID)
                dismiss()
            } catch {
                self.error = error.localizedDescription
                WorkspaceServices.shared.refresh()
                if !Task.isCancelled, let failure = WorkspaceCommandsStore.shared.serviceFailures[target.key],
                   failure.id != previousFailure {
                    reveal(failure.id)
                    dismiss()
                }
            }
        }
    }

    private func reveal(_ instance: UUID) {
        let page = model.servicePage
        if let current = WorkspaceServices.shared.rows.first(where: { $0.id == .instance(instance) }),
           !current.matches(page.filter, search: page.search) { page.resetFilter() }
        page.selected = .instance(instance)
    }
}
