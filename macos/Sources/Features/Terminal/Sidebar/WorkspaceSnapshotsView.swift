import SwiftUI

struct WorkspaceSnapshotsView: View {
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject private var store = WorkspaceSnapshotStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selection: UUID?
    @State private var resuming = Set<UUID>()
    @State private var failure: Error?
    @State private var pending: Task<Void, Never>?
    @State private var request: Request?

    init(model: TerminalSidebarModel, initialSelection: UUID? = nil) {
        self.model = model
        _selection = State(initialValue: initialSelection)
    }

    private struct Request: Identifiable {
        let id = UUID()
        let snapshot: WorkspaceSnapshot
        let confirmation: WorkspaceSnapshot.Confirmation?
    }

    private var selected: WorkspaceSnapshot? { store.snapshots.first { $0.id == selection } }

    var body: some View {
        let frame = model.current.window?.contentView?.bounds.size ?? CGSize(width: 640, height: 560)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Workspace Snapshots").font(.title2.weight(.semibold))
                Spacer()
                if pending != nil { ProgressView().controlSize(.small) }
                Button("Close") {
                    pending?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            Group {
                if let snapshot = selected {
                    details(snapshot)
                } else if store.unreadable {
                    Text(verbatim: WorkspaceSnapshotError.storageUnavailable.localizedDescription).foregroundStyle(.red)
                    Spacer()
                } else {
                    library
                }
            }
            .disabled(pending != nil)
            if let failure {
                Text(verbatim: failure.localizedDescription)
                    .foregroundStyle(.red).lineLimit(3).help(failure.localizedDescription)
            }
        }
        .padding(16)
        .frame(width: max(288, min(560, frame.width - 32)), height: max(262, min(460, frame.height - 60)))
        .buttonStyle(.automatic)
        .interfaceLanguage()
        .alert(item: $request) { prompt($0) }
        .onDisappear { pending?.cancel() }
    }

    @ViewBuilder private var library: some View {
        HStack {
            TextField("Snapshot Name", text: $name)
            Button("Save") {
                perform {
                    let snapshot = try await WorkspaceSnapshot.capture(name: name, from: model)
                    try Task.checkCancellation()
                    try store.insert(snapshot)
                    name = ""
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        Divider()
        if store.snapshots.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "rectangle.stack").font(.title)
                Text("Save the tabs, splits and working directories in this window.")
                    .multilineTextAlignment(.center).frame(maxWidth: 300)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(.secondary)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(store.snapshots) { snapshot in
                        HStack {
                            Button {
                                failure = nil
                                selection = snapshot.id
                                resuming = []
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: snapshot.name).font(.headline).help(snapshot.name)
                                        Text(snapshot.created, format: .dateTime.year().month().day().hour().minute())
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Label("\(snapshot.tabs.count)", systemImage: "rectangle.stack").fixedSize()
                                        .accessibilityLabel(localized("Tabs: \(snapshot.tabs.count)"))
                                    Image(systemName: "chevron.forward").foregroundStyle(.secondary)
                                }
                                .lineLimit(1)
                                .contentShape(Rectangle())
                                .padding(.vertical, 10)
                            }
                            .buttonStyle(.feedback)
                            Button { request = Request(snapshot: snapshot, confirmation: nil) } label: {
                                Image(systemName: "trash").frame(width: 26, height: 26)
                            }
                            .buttonStyle(.feedback)
                            .accessibilityLabel(localized("Remove snapshot “\(snapshot.name)”"))
                        }
                        Divider()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func details(_ snapshot: WorkspaceSnapshot) -> some View {
        Text(verbatim: snapshot.name).font(.headline).lineLimit(1).help(snapshot.name)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(snapshot.tabs.indices, id: \.self) { index in
                    let tab = snapshot.tabs[index]
                    HStack {
                        Text(localized("Tab \(index + 1)")).fontWeight(.medium)
                        if let title = tab.title { Text(verbatim: title).lineLimit(1) }
                    }
                    .foregroundStyle(.secondary)
                    ForEach(tab.root.panes) { pane in
                        WorkspaceSnapshotPaneRow(snapshot: snapshot, pane: pane, resuming: $resuming)
                    }
                    Divider()
                }
            }
        }
        if snapshot.panes.contains(where: { $0.agent != nil }) {
            Text("Unchecked conversations open as shells.")
                .font(.caption).foregroundStyle(.secondary)
        }
        HStack {
            Button("Back") { selection = nil; failure = nil; resuming = [] }
            Spacer()
            Button("Open in New Window") { open(snapshot) }.buttonStyle(.borderedProminent)
        }
    }

    private func prompt(_ request: Request) -> Alert {
        if let confirmation = request.confirmation {
            return Alert(title: Text("Review Snapshot Changes"), message: Text(verbatim: confirmation.message),
                         primaryButton: .default(Text("Open in New Window")) { open(request.snapshot, confirmed: confirmation) },
                         secondaryButton: .cancel())
        }
        return Alert(title: Text(localized("Remove snapshot “\(request.snapshot.name)”")),
                     message: Text("Open terminals and conversation history will be kept."),
                     primaryButton: .destructive(Text("Remove Snapshot")) {
                         do { try store.remove(request.snapshot.id) } catch { failure = error }
                     }, secondaryButton: .cancel())
    }

    private func open(_ snapshot: WorkspaceSnapshot, confirmed: WorkspaceSnapshot.Confirmation? = nil) {
        perform {
            if let result = try await snapshot.restore(from: model, resuming: resuming, confirmed: confirmed) {
                request = Request(snapshot: snapshot, confirmation: result)
            } else {
                dismiss()
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard pending == nil else { return }
        failure = nil
        pending = Task { @MainActor in
            defer { pending = nil }
            do { try await operation() } catch {
                if !Task.isCancelled { failure = error }
            }
        }
    }
}
