import SwiftUI

struct WorkspacePersistentRecoveryView: View {
    @ObservedObject var surface: Ghostty.SurfaceView
    @EnvironmentObject private var ghostty: Ghostty.App

    var body: some View {
        VStack(spacing: 12) {
            Label("Persistent Shell", systemImage: "link").font(.headline)
            if let model = surface.persistentSidebar {
                WorkspacePersistentReconnectView(model: model, surface: surface)
            }
        }
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ghostty.config.backgroundColor)
        .environment(\.colorScheme, NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark)
    }
}

private struct WorkspacePersistentReconnectView: View {
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var surface: Ghostty.SurfaceView
    @State private var generation = 0
    @State private var status: WorkspacePersistentSession.State?

    var body: some View {
        if model.mode == .workspace {
            if let failure = surface.workspaceCheckFailure, failure != status?.label {
                Text(verbatim: failure).font(.callout)
            }
            if surface.restoreUnconfirmed || surface.restoreInvalidated {
                if surface.restoreUnconfirmed && !surface.restoreInvalidated {
                    Button("Verify Status") { surface.verifyUnconfirmedRestore() }
                        .onAppear { surface.reportUnavailableRestore() }
                }
                Button("Close") { BaseTerminalController.controller(owning: surface)?.closeSurface(surface) }
            } else if let record = surface.pendingWorkspaceLaunch?.restoration {
                Text(verbatim: status == .ready ? localized("Ready to reconnect") :
                         status?.label ?? (surface.workspaceCheckFailure == nil ? localized("Checking session…") : ""))
                    .font(.callout).foregroundStyle(.secondary)
                    .task(id: generation) { await refresh(record) }
                HStack {
                    if let change = surface.branchChange {
                        Button("Continue") { surface.confirmRestoredBranch(change) }
                            .buttonStyle(.borderedProminent)
                            .disabled(status != .ready && status != .running)
                    } else {
                        reconnect.disabled(status != .ready && status != .running)
                    }
                    Button {
                        surface.refreshPersistentStatus()
                        generation += 1
                    } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel(localized("Refresh"))
                }
            } else {
                reconnect
            }
        } else {
            Text("Switch to workspace mode to reconnect.").font(.callout)
        }
    }

    private var reconnect: some View {
        Button("Reconnect") { surface.reconnectPersistent() }.buttonStyle(.borderedProminent)
    }

    private func refresh(_ record: WorkspacePaneRecord) async {
        status = nil
        do {
            guard let session = record.workspacePersistent, let proof = record.persistentProof else {
                throw WorkspacePersistentError.changed
            }
            try proof.verifyBoot()
            let state = try await session.verifyDetached(using: WorkspacePersistentTool(), proof: proof)
            if !Task.isCancelled {
                surface.refreshPersistentStatus()
                status = state
            }
        } catch {
            if !Task.isCancelled { surface.failedRestoreCheck(error) }
        }
    }
}

struct WorkspacePersistentSessionsView: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject?
    let create: (() -> Void)?
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @ObservedObject private var store = WorkspacePersistentStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmation: WorkspacePersistentRecord?
    @State private var failure: Error?
    @State private var ending = false
    @State private var generation = 0

    init(model: TerminalSidebarModel, project: WorkspaceProject?, failure: Error? = nil, create: (() -> Void)? = nil) {
        self.model = model
        self.project = project
        self.create = create
        _failure = State(initialValue: failure)
    }

    private var records: [WorkspacePersistentRecord] {
        guard let project else { return store.records }
        return store.records.filter { $0.projectID == project.id }
    }

    var body: some View {
        let size = model.current.window?.contentView?.bounds.size ?? .init(width: 640, height: 540)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Persistent Sessions").font(.title2.weight(.semibold))
                Spacer()
                Button { generation += 1 } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 28, height: 28)
                }
                .accessibilityLabel(localized("Refresh"))
                .buttonStyle(.feedback)
            }
            Text("Closing disconnects this terminal. Its shell and jobs keep using resources until ended.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if store.unreadable {
                Text(verbatim: WorkspacePersistentError.storage.localizedDescription).foregroundStyle(.red)
                Spacer()
            } else if records.isEmpty {
                Text("No persistent sessions").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(records) { record in
                            let available = catalog.projects.contains { $0.id == record.projectID }
                            WorkspacePersistentRow(record: record, generation: generation, projectAvailable: available) {
                                do {
                                    try record.open(in: model)
                                    dismiss()
                                } catch { failure = error }
                            } end: {
                                confirmation = record
                            }
                            Divider()
                        }
                    }
                }
            }
            if let failure {
                Text(verbatim: failure.localizedDescription).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let create {
                    Button("New Persistent Shell", action: create).disabled(store.unreadable)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .buttonStyle(.automatic)
        .padding(16)
        .frame(width: max(288, min(520, size.width - 32)), height: max(300, min(424, size.height - 60)))
        .disabled(ending)
        .interactiveDismissDisabled(ending)
        .alert(item: $confirmation) { record in
            let detail = [record.label, record.directory.path, String(record.id.uuidString.suffix(8)),
                          localized("This ends its shell and running jobs.")].joined(separator: "\n")
            return Alert(title: Text("End this persistent session?"), message: Text(verbatim: detail),
                         primaryButton: .destructive(Text("End Session")) { end(record) }, secondaryButton: .cancel())
        }
    }

    private func end(_ record: WorkspacePersistentRecord) {
        guard !ending else { return }
        failure = nil
        ending = true
        Task { @MainActor in
            defer { ending = false }
            do {
                try await store.end(record, using: WorkspacePersistentTool())
            } catch {
                failure = error
            }
        }
    }
}

private struct WorkspacePersistentRow: View {
    let record: WorkspacePersistentRecord
    let generation: Int
    let projectAvailable: Bool
    let reconnect: () -> Void
    let end: () -> Void
    @State private var status: WorkspacePersistentSession.State?
    @State private var failure: Error?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(record.label, systemImage: "link").lineLimit(1).font(.headline)
                Text(verbatim: String(record.id.uuidString.suffix(8))).font(.caption.monospaced())
            }
            Text(verbatim: record.directory.path).lineLimit(1).truncationMode(.head)
            Text(verbatim: failure?.localizedDescription ?? status?.label ?? localized("Checking session…"))
                .foregroundStyle(.secondary).font(.callout)
            if !projectAvailable {
                Text("Restore the original project to reconnect.").font(.callout)
            }
            HStack {
                Button("Reconnect", action: reconnect)
                    .disabled(!projectAvailable || status == nil || status == .occupied || status == .exited)
                Button("End Session…", role: .destructive, action: end).disabled(status == nil)
            }
        }
        .task(id: generation) {
            status = nil
            failure = nil
            do {
                let current = try await record.session.state(using: WorkspacePersistentTool())
                if !Task.isCancelled { status = current }
            } catch {
                if !Task.isCancelled { failure = error }
            }
        }
    }
}
