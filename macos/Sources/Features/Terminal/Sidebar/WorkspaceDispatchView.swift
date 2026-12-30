import SwiftUI

struct WorkspaceDispatchView: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    let cancel: (() -> Void)?
    let serviceLog: WorkspaceServiceLogHandoff?
    let timeline: TimelineHandoff?
    @State private var drafts: [WorkspaceTaskDraft]
    @State private var context: String
    @State private var groupID: UUID?
    @State private var preview: WorkspaceDispatch?
    @State private var errorText: String?
    @State private var separate = false
    @State private var isolation: WorkspaceIsolation?
    @State private var pending: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject private var catalog = WorkspaceCatalog.shared

    init(
        model: TerminalSidebarModel, project: WorkspaceProject, context: String = "",
        initialDraft: WorkspaceTaskDraft? = nil, serviceLog: WorkspaceServiceLogHandoff? = nil,
        timeline: TimelineHandoff? = nil, cancel: (() -> Void)? = nil
    ) {
        self.model = model
        self.project = project
        self.cancel = cancel
        self.serviceLog = serviceLog
        self.timeline = timeline
        _context = State(initialValue: context)
        _drafts = State(initialValue: initialDraft.map { [$0] } ?? (context.isEmpty ? [.init(), .init()] : [.init()]))
    }

    var body: some View {
        let size = model.current.window?.contentView?.bounds.size ?? CGSize(width: 720, height: 640)
        let trees = model.dispatchTrees(in: project, including: serviceLog?.tree ?? timeline?.checkout?.worktree)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(preview == nil ? localized("Assign Agent Tasks") : localized("Review Tasks"))
                    .font(.title3.weight(.semibold))
                Spacer()
                Text(verbatim: project.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Divider()
            if timeline?.truncated == true {
                Text(timelineText("Context truncated to 24 KiB. Review before sending.")).foregroundStyle(.secondary)
            }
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
                Text(verbatim: errorText).foregroundStyle(.red).lineLimit(4).help(errorText).textSelection(.enabled)
            }
            Divider()
            HStack {
                Button("Cancel") {
                    if let cancel { cancel() } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                if pending != nil { ProgressView().controlSize(.small) }
                if let preview {
                    Button("Edit") { self.preview = nil; isolation = nil; errorText = nil }
                    Button(sendLabel(preview)) {
                        send(preview)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Preview Tasks") { prepare(trees: trees) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(16)
        .frame(width: min(600, max(288, size.width - 36)), height: min(cancel == nil ? 610 : 540, max(282, size.height - 72)))
        .disabled(pending != nil)
        .interactiveDismissDisabled(pending != nil)
        .onDisappear { pending?.cancel() }
        .task {
            guard let timeline else { return }
            while !Task.isCancelled {
                guard timeline.isCurrent else {
                    pending?.cancel()
                    dismiss()
                    return
                }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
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
        if separate || FileManager.default.fileExists(atPath: project.directory.appendingPathComponent(".git").path) {
            Toggle("Create a separate Git worktree for each task", isOn: $separate)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text("Shared Context").font(.headline)
        TextField("Optional context sent to every agent", text: $context, axis: .vertical)
            .lineLimit(2...(timeline == nil ? 6 : 10)).textFieldStyle(.roundedBorder)
        ForEach($drafts) { $draft in
            let required = drafts.contains { $0.prerequisites.contains(draft.id) }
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
                .buttonStyle(.borderless).disabled(drafts.count == 1 || required).accessibilityLabel("Remove Task")
                .help(required ? localized("Remove this task from its dependents first.") : localized("Remove Task"))
            }
            if !separate && (!trees.isEmpty || draft.checkout != nil) {
                Picker("Workspace", selection: $draft.checkout) {
                    Text(verbatim: project.directory.path).tag(URL?.none)
                    ForEach(trees, id: \.directory) { tree in
                        Text(verbatim: tree.directory.path).tag(Optional(tree.directory))
                    }
                }.lineLimit(1).truncationMode(.head)
            }
            if !separate, let directory = draft.workingDirectory?.directory,
               directory.path != (draft.checkout ?? project.directory).path {
                Text(verbatim: directory.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            TextField("Instructions for this agent", text: $draft.instruction, axis: .vertical)
                .lineLimit(2...8).textFieldStyle(.roundedBorder)
            if drafts.count > 1 {
                WorkspaceDependencyPicker(draft: $draft, drafts: drafts)
            }
        }
        Button { drafts.append(.init()) } label: { Label("Add Task", systemImage: "plus") }
    }

    private func sendLabel(_ dispatch: WorkspaceDispatch) -> String {
        let count = dispatch.recipients.count
        if dispatch.recipients.contains(where: { !$0.prerequisites.isEmpty }) {
            return isolation == nil ? localized("Assign Tasks (\(count))") : localized("Create and Assign (\(count))")
        }
        return isolation == nil ? localized("Start \(count) Agents") : localized("Create and Start (\(count))")
    }

    @ViewBuilder
    private func review(_ dispatch: WorkspaceDispatch) -> some View {
        if let isolation {
            let repository = isolation.repository
            Label {
                Text(verbatim: "\(repository.branch) · \(repository.commit.prefix(12))")
            } icon: { Image(systemName: "arrow.triangle.branch") }
            Text("New worktrees exclude uncommitted changes. Created branches and directories are kept even if you cancel after an error.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if dispatch.sharesDirectory {
            Label("Some agents will share a directory. Their changes may overlap.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
        Text("Each task opens a new tab. The prompt goes to the selected CLI and may appear in its history and process arguments.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        let queued = dispatch.recipients.filter { !$0.prerequisites.isEmpty }.count
        if queued > 0 {
            Label("\(dispatch.recipients.count - queued) start now · \(queued) wait for acceptance", systemImage: "clock")
            Text("Keep prerequisite tabs open. Accept all prerequisites in Task Results, then close the overview to start dependent tasks. Only task names, Git references and file counts are forwarded. No changes are merged.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        ForEach(dispatch.recipients) { recipient in
            Divider()
            Text(verbatim: "\(recipient.tool.rawValue) · \(recipient.name)").font(.headline)
            if !recipient.prerequisites.isEmpty {
                let names = WorkspaceDependencyPicker.names(for: recipient.prerequisites, in: drafts)
                Label("Wait for \(names)", systemImage: "clock")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let isolation, let branch = isolation.branch(for: recipient) {
                Label {
                    Text(verbatim: branch)
                } icon: {
                    Image(systemName: isolation.created[recipient.id] == nil ? "plus" : "checkmark")
                }
                .textSelection(.enabled)
                Text(verbatim: isolation.repository.destination(for: branch).path)
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            } else {
                Text(verbatim: recipient.root.directory.path)
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Text(verbatim: recipient.prompt).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func prepare(trees: [WorkspaceWorktree]) {
        perform {
            try timeline?.check()
            var tasks = drafts
            if separate {
                for index in tasks.indices {
                    tasks[index].checkout = nil
                    tasks[index].workingDirectory = nil
                    tasks[index].replacingSessionID = nil
                }
            }
            let dispatch = try WorkspaceDispatch(
                project: project, groupID: groupID, trees: trees, drafts: tasks, context: context,
                servicePrivacyGeneration: serviceLog?.privacyGeneration ?? timeline?.privacyGeneration
            )
            try dispatch.check(in: catalog)
            isolation = separate ? try await WorkspaceIsolation(dispatch: dispatch) : nil
            try Task.checkCancellation()
            try dispatch.checkServicePrivacy()
            try timeline?.check()
            preview = dispatch
        }
    }

    private func send(_ dispatch: WorkspaceDispatch) {
        guard model.pendingDispatch == nil else { return }
        perform {
            try timeline?.check()
            // Worktree provisioning has persistent side effects. Check the
            // launch mode before provisioning and again after awaiting Git.
            guard model.mode.canDispatchAgentTasks else { throw WorkspaceDispatchError.workspaceRequired }
            try dispatch.check(in: catalog)
            guard let controller = model.current.window?.terminalController else { throw WorkspaceLaunchError.cannotCreateTab }
            if let style = controller.fullscreenStyle, style.isFullscreen && !style.supportsTabs {
                errorText = localized("New tabs are unsupported while in non-native fullscreen. Exit fullscreen and try again.")
                return
            }
            var ready = dispatch
            if let isolation {
                ready = try await isolation.provision(dispatch, in: catalog)
            } else {
                try await ready.captureBases()
            }
            try Task.checkCancellation()
            guard model.mode.canDispatchAgentTasks else { throw WorkspaceDispatchError.workspaceRequired }
            try ready.check(in: catalog)
            guard model.pendingDispatch == nil else { throw WorkspaceLaunchError.cannotCreateTab }
            try timeline?.check()
            model.pendingDispatch = ready
            dismiss()
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard pending == nil else { return }
        errorText = nil
        pending = Task { @MainActor in
            defer { pending = nil }
            do {
                try await action()
            } catch {
                guard !Task.isCancelled else { return }
                errorText = error.localizedDescription
            }
        }
    }
}
