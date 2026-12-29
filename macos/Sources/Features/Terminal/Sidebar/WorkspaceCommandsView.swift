import SwiftUI

struct WorkspaceCommandsView: View {
    private enum Page { case commands, edit, run, remove }

    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject private var store = WorkspaceCommandsStore.shared
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    let directory: URL
    var directoryError: Error?
    var tree: WorkspaceWorktree?
    var editingService = false
    var service: WorkspaceCommand?
    @Environment(\.dismiss) private var dismiss
    @State private var destination: WorkspaceCommandDestination?
    @State private var page = Page.commands
    @State private var original: WorkspaceCommand?
    @State private var draft = WorkspaceCommand()
    @State private var failure: Error?
    @State private var selectedRun: ObjectIdentifier?
    @State private var portText = ""
    @State private var pending: Task<Void, Never>?

    private var root: WorkspaceFilesRoot? { destination?.root }
    private var runs: [WorkspaceCommandRun] { store.runs.filter { $0.projectID == project.id } }

    private var selected: WorkspaceCommandRun? {
        destination?.selected(in: runs, id: selectedRun)
    }

    private var preferredHeight: CGFloat {
        guard page == .commands else { return 400 }
        let count = root == nil ? 0 : store.commands(for: project.id).count
        let rows = CGFloat(min(8, count)) * 62
        var results: CGFloat = 0
        if let selected {
            results = selected.state.active || !selected.output.isEmpty ? 290 : 80
        }
        return max(240, 90 + rows + results)
    }

    var body: some View {
        let parent = model.current.window?.contentView?.bounds.size ?? CGSize(width: 760, height: 600)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(editingService ? localized("Local Services") : localized("Project Commands")).font(.headline)
                Text(verbatim: project.name).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if page == .commands {
                    if root != nil {
                        Button { present(.edit) } label: { Label("Add Command", systemImage: "plus").labelStyle(.iconOnly) }
                            .disabled(store.storageError != nil)
                    }
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Cancel") {
                        if editingService { dismiss() } else { present(.commands) }
                    }.keyboardShortcut(.cancelAction)
                }
            }.padding(12)
            Text(verbatim: directory.path).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(.secondary).textSelection(.enabled).help(directory.path)
                .padding(.horizontal, 12).padding(.bottom, 10)
            Divider()
            if let problem = destination?.failure {
                Text(verbatim: problem.localizedDescription)
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).padding(12)
                history
                Spacer(minLength: 0)
            } else if page == .commands {
                commands
                history
            } else {
                editor
            }
            if let error = store.storageError ?? failure {
                Text(verbatim: error.localizedDescription).foregroundStyle(.red).padding(12)
            }
        }
        .frame(width: min(740, max(288, parent.width - 32)), height: min(preferredHeight, 600, max(340, parent.height - 48)))
        .onAppear {
            if destination == nil {
                destination = WorkspaceCommandDestination(directory: directory, failure: directoryError)
                if editingService { present(.edit, service) }
            }
        }
        .disabled(pending != nil)
        .onDisappear { pending?.cancel() }
        .interfaceLanguage()
    }

    private var commands: some View {
        let items = store.commands(for: project.id)
        return Group {
            if items.isEmpty && store.storageError == nil {
                VStack(spacing: 12) {
                    Image(systemName: "terminal").font(.largeTitle).foregroundStyle(.secondary)
                    Text("Save build, test and start commands for this project.").multilineTextAlignment(.center)
                    Button("Add Command") { present(.edit) }.buttonStyle(.borderedProminent)
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { command in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(verbatim: command.name).fontWeight(.medium)
                                        Text(command.kind.title).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: command.text).font(.system(.callout, design: .monospaced))
                                        .foregroundStyle(.secondary).help(command.text)
                                }.lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                control(command)
                                Menu {
                                    Button("Edit…") { present(.edit, command) }
                                    Button("Remove Command…", role: .destructive) { present(.remove, command) }
                                } label: { Image(systemName: "ellipsis.circle") }
                                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                    .accessibilityLabel("Command Actions")
                            }.padding(12)
                            Divider()
                        }
                    }
                }.frame(maxHeight: selected == nil ? .infinity : max(62, CGFloat(items.count) * 62))
            }
        }
    }

    private func activeRun(_ command: WorkspaceCommand) -> WorkspaceCommandRun? {
        guard let root else { return nil }
        if command.kind == .start {
            return store.activeService(.init(project: project.id, command: command.id, root: root))
        }
        return store.runs.first {
            $0.projectID == project.id && $0.root == root && $0.command.id == command.id && $0.state.active
        }
    }

    @ViewBuilder private func control(_ command: WorkspaceCommand) -> some View {
        if let run = activeRun(command) {
            Button("Stop") { run.stop() }
                .disabled(run.state == .stopping)
        } else {
            Button { present(.run, command) } label: {
                Label("Run…", systemImage: "play.fill")
            }.disabled(root == nil)
        }
    }

    @ViewBuilder private var history: some View {
        if let selected {
            Divider()
            WorkspaceCommandsOutput(run: selected, runs: runs, root: root, directory: directory, selected: $selectedRun)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if page == .edit {
                        Text(original == nil ? localized("Add Command") : localized("Edit Command")).font(.headline)
                        TextField("Name", text: $draft.name)
                        if !editingService {
                            Picker("Type", selection: $draft.kind) {
                                ForEach(WorkspaceCommand.Kind.allCases, id: \.self) { kind in
                                    Text(kind.title).tag(kind)
                                }
                            }.pickerStyle(.segmented)
                        }
                        TextField("Shell command", text: $draft.text, axis: .vertical)
                            .font(.system(.body, design: .monospaced)).lineLimit(3...8)
                        if draft.kind == .start {
                            WorkspaceServiceFields(command: $draft, port: $portText)
                        }
                        Text("Runs in zsh without user startup files. Commands are saved locally in plain text. Do not include secrets.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text(page == .run ? localized("Run “\(draft.name)” here?") : localized("Remove command “\(draft.name)”?"))
                            .font(.headline)
                        if page == .run {
                            Text(verbatim: directory.path).textSelection(.enabled).foregroundStyle(.secondary)
                        }
                        Text(verbatim: draft.text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        if let address = draft.expectedEndpoint { Text(verbatim: address.address) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                switch page {
                case .edit: Button("Save", action: apply).keyboardShortcut(.defaultAction)
                case .run: Button("Run", action: apply).buttonStyle(.borderedProminent)
                case .remove: Button("Remove Command", role: .destructive, action: apply)
                case .commands: EmptyView()
                }
            }
        }.padding(16)
    }

    private func present(_ page: Page, _ command: WorkspaceCommand? = nil) {
        failure = nil
        original = command
        draft = command ?? WorkspaceCommand(kind: editingService ? .start : .build)
        portText = draft.expectedPort.map(String.init) ?? ""
        self.page = page
    }

    private func apply() {
        do {
            if page == .run {
                guard let root else { throw WorkspaceLaunchError.directoryChanged }
                if draft.kind == .start {
                    let target = try WorkspaceServiceTarget(project: project, command: draft, root: root, tree: tree)
                    pending = Task { @MainActor in
                        defer { pending = nil }
                        do {
                            selectedRun = try await store.startService(target, in: .shared) {
                                guard model.mode == .workspace, WorkspaceServices.shared.outputAllowed() else {
                                    throw WorkspaceServiceError.privateOutput
                                }
                            }.id
                            present(.commands)
                        } catch { failure = error }
                    }
                    return
                }
                selectedRun = try store.run(draft, projectID: project.id, root: root).id
            } else {
                if draft.kind == .start && !portText.isEmpty {
                    guard let port = Int(portText), (1...65535).contains(port) else {
                        throw WorkspaceServiceError.invalidPort
                    }
                    draft.expectedPort = port
                } else {
                    draft.expectedPort = nil
                    draft.serviceProtocol = nil
                    draft.serviceBind = nil
                }
                try store.change(projectID: project.id, from: original, to: page == .remove ? nil : draft)
                if editingService { dismiss(); return }
            }
            present(.commands)
        } catch {
            failure = error
        }
    }
}
