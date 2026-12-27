import SwiftUI

struct WorkspaceDispatchView: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    let cancel: (() -> Void)?
    @State private var drafts: [WorkspaceTaskDraft]
    @State private var context: String
    @State private var groupID: UUID?
    @State private var preview: WorkspaceDispatch?
    @State private var errorText: String?
    @State private var submitting = false
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject private var catalog = WorkspaceCatalog.shared

    init(model: TerminalSidebarModel, project: WorkspaceProject, context: String = "", cancel: (() -> Void)? = nil) {
        self.model = model
        self.project = project
        self.cancel = cancel
        _context = State(initialValue: context)
        _drafts = State(initialValue: context.isEmpty ? [.init(), .init()] : [.init()])
    }

    var body: some View {
        let size = model.current.window?.contentView?.bounds.size ?? CGSize(width: 720, height: 640)
        let trees = model.dispatchTrees(in: project)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(preview == nil ? localized("Assign Agent Tasks") : localized("Review Tasks"))
                    .font(.title3.weight(.semibold))
                Spacer()
                Text(verbatim: project.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let preview {
                        review(preview)
                    } else {
                        editor(trees: trees)
                    }
                }
                .padding(.horizontal, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(preview != nil)
            if let errorText {
                Text(verbatim: errorText).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button("Cancel") {
                    if let cancel { cancel() } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                if submitting { ProgressView().controlSize(.small) }
                if let preview {
                    Button("Edit") { self.preview = nil; errorText = nil }
                    Button("Start \(preview.recipients.count) Agents") { send(preview) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Preview Tasks") { prepare(trees: trees) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(16)
        .frame(width: min(600, max(288, size.width - 36)), height: min(cancel == nil ? 610 : 540, max(282, size.height - 72)))
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
        .task(id: submitting) {
            guard submitting, var dispatch = preview else { return }
            do {
                try await dispatch.captureBases()
                try Task.checkCancellation()
                try dispatch.check(in: catalog)
                model.pendingDispatch = dispatch
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                submitting = false
                errorText = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func editor(trees: [WorkspaceWorktree]) -> some View {
        if let groups = project.groups, !groups.isEmpty {
            Picker("Task Group", selection: $groupID) {
                Text("No Group").tag(UUID?.none)
                ForEach(groups) { Text(verbatim: $0.name).tag(Optional($0.id)) }
            }
        }
        Text("Shared Context").font(.headline)
        TextField("Optional context sent to every agent", text: $context, axis: .vertical)
            .lineLimit(2...6).textFieldStyle(.roundedBorder)
        ForEach($drafts) { $draft in
            Divider()
            HStack {
                Picker("Agent", selection: $draft.tool) {
                    ForEach(WorkspaceAgent.allCases, id: \.self) { Text(verbatim: $0.rawValue).tag($0) }
                }
                .labelsHidden().frame(maxWidth: 132)
                TextField("Task Name", text: $draft.name)
                Button { drafts.removeAll { $0.id == draft.id } } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless).disabled(drafts.count == 1).accessibilityLabel("Remove Task")
            }
            if !trees.isEmpty || draft.checkout != nil {
                Picker("Workspace", selection: $draft.checkout) {
                    Text(verbatim: project.directory.path).tag(URL?.none)
                    ForEach(trees, id: \.directory) { tree in
                        Text(verbatim: tree.directory.path).tag(Optional(tree.directory))
                    }
                }.lineLimit(1).truncationMode(.head)
            }
            TextField("Instructions for this agent", text: $draft.instruction, axis: .vertical)
                .lineLimit(2...8).textFieldStyle(.roundedBorder)
        }
        Button { drafts.append(.init()) } label: { Label("Add Task", systemImage: "plus") }
    }

    @ViewBuilder
    private func review(_ dispatch: WorkspaceDispatch) -> some View {
        if dispatch.sharesDirectory {
            Label("Some agents will share a directory. Their changes may overlap.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
        Text("Each task opens a new tab. The prompt goes to the selected CLI and may appear in its history and process arguments.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        ForEach(dispatch.recipients) { recipient in
            Divider()
            Text(verbatim: "\(recipient.tool.rawValue) · \(recipient.name)").font(.headline)
            Text(verbatim: (recipient.tree?.directory ?? project.directory).path)
                .font(.caption.monospaced()).foregroundStyle(.secondary)
            Text(verbatim: recipient.prompt).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func prepare(trees: [WorkspaceWorktree]) {
        do {
            let dispatch = try WorkspaceDispatch(project: project, groupID: groupID, trees: trees, drafts: drafts, context: context)
            try dispatch.check(in: catalog)
            errorText = nil
            preview = dispatch
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func send(_ dispatch: WorkspaceDispatch) {
        guard !submitting, model.pendingDispatch == nil else { return }
        do {
            try dispatch.check(in: catalog)
            guard let controller = model.current.window?.terminalController else { throw WorkspaceLaunchError.cannotCreateTab }
            if let style = controller.fullscreenStyle, style.isFullscreen && !style.supportsTabs {
                errorText = localized("New tabs are unsupported while in non-native fullscreen. Exit fullscreen and try again.")
                return
            }
            errorText = nil
            submitting = true
        } catch {
            errorText = error.localizedDescription
        }
    }
}
