import SwiftUI

@MainActor
final class WorkspaceCanvasNoteDraft: ObservableObject {
    @Published private(set) var text: String
    private let groupID: UUID
    private let catalog: WorkspaceCatalog
    private var pending: Task<Void, Never>?

    init(group: WorkspaceTaskGroup, catalog: WorkspaceCatalog) {
        text = group.note ?? ""
        groupID = group.id
        self.catalog = catalog
    }

    func edit(_ value: String) {
        guard value != text else { return }
        text = value
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.flush()
        }
    }

    func flush() {
        guard let pending else { return }
        pending.cancel()
        self.pending = nil
        catalog.setCanvasNote(text, for: groupID)
    }

    func sync(_ value: String) {
        if pending == nil, value != text { text = value }
    }
}

struct WorkspaceCanvasNote: View {
    let group: WorkspaceTaskGroup
    let done: () -> Void
    @StateObject private var draft: WorkspaceCanvasNoteDraft
    @FocusState private var focused: Bool

    init(group: WorkspaceTaskGroup, done: @escaping () -> Void) {
        self.group = group
        self.done = done
        _draft = StateObject(wrappedValue: WorkspaceCanvasNoteDraft(group: group, catalog: .shared))
    }

    var body: some View {
        VStack {
            HStack {
                Label(group.name, systemImage: "note.text").font(.headline)
                Spacer()
                Button("Done") {
                    draft.flush()
                    done()
                }
            }
            TextEditor(text: Binding(get: { draft.text }, set: draft.edit))
                .focused($focused)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel("Task Group Note")
            if let error = WorkspaceCatalog.shared.storageError { Text(verbatim: error).foregroundStyle(.red) }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 12)
        .onAppear { focused = true }
        .onChange(of: group.note) { draft.sync($0 ?? "") }
        .onDisappear { draft.flush() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in draft.flush() }
    }
}
