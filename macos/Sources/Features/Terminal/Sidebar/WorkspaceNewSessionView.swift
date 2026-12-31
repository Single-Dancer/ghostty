import SwiftUI

struct WorkspaceNewSessionView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var tool: WorkspaceAgent? = .codex
    @State private var name = ""
    @State private var persistent = false
    @State private var managing = false
    @State private var location = WorkspaceLaunchDirectory()
    @State private var splitRight = false
    @State private var failure: Error?
    @State private var groupID: UUID?
    @State private var repository: WorkspaceRepository?
    @State private var gitFailure: WorktreeFailure?
    @State private var separate = false
    @State private var branch = ""
    @State private var creating = false
    private var created: WorkspaceWorktree? { location.worktree }

    init(model: TerminalSidebarModel, request: WorkspaceSessionRequest) {
        self.model = model
        project = request.project
        _managing = State(initialValue: request.persistent)
        _groupID = State(initialValue: request.groupID)
        _separate = State(initialValue: request.separateWorktree)
    }

    private var groups: [WorkspaceTaskGroup] {
        catalog.projects.first { $0.id == project.id }?.groups ?? []
    }

    private var actionLabel: some View {
        let session = localized("Create Session")
        let worktree = localized("Create Worktree and Start")
        let retry = localized("Retry Launch")
        let progress = localized("Creating…")
        let start = created != nil ? retry : (separate ? worktree : session)
        return StableButtonTitle(creating ? progress : start, fitting: [session, worktree, retry, progress])
    }

    var body: some View {
        if managing {
            WorkspacePersistentSessionsView(model: model, project: project, failure: failure) {
                failure = nil
                tool = nil
                persistent = true
                managing = false
            }
        } else {
            form
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Text("New Session").font(.title2.weight(.semibold))
                Label(project.name, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                GridRow {
                    Text("Type")
                    Picker("Type", selection: $tool) {
                        ForEach(WorkspaceAgent.allCases, id: \.self) { agent in
                            Text(verbatim: agent.rawValue).tag(Optional(agent))
                        }
                        Text("Shell").tag(WorkspaceAgent?.none)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                if tool == nil {
                    GridRow {
                        Color.clear.frame(width: 0, height: 0)
                        Toggle("Keep running with tmux", isOn: $persistent)
                    }
                }
                GridRow {
                    Text("Name")
                    TextField("Optional, defaults to the terminal title", text: $name)
                        .accessibilityLabel("Session Name")
                }
                if !groups.isEmpty || groupID != nil {
                    GridRow {
                        Text("Task Group")
                        Picker("Task Group", selection: $groupID) {
                            Text("No Group").tag(UUID?.none)
                            ForEach(groups) { group in Text(verbatim: group.name).tag(Optional(group.id)) }
                            if let groupID, !groups.contains(where: { $0.id == groupID }) {
                                Text("Group removed. Choose another.").tag(Optional(groupID)).disabled(true)
                            }
                        }
                        .labelsHidden()
                    }
                }
                GridRow {
                    Text("Position")
                    Picker("Open In", selection: $splitRight) {
                        Text("New Tab").tag(false)
                        Text("Split Right").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                GridRow {
                    Text("Directory")
                    Button(action: chooseDirectory) {
                        HStack {
                            Image(systemName: "folder")
                            Text(verbatim: (location.directory ?? project.directory).path)
                                .lineLimit(1).truncationMode(.head)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    .help(created == nil ? localized("Select the project directory or a subdirectory") : localized("Select a starting directory in the new worktree"))
                }
                if let repository {
                    GridRow {
                        Text("Workspace")
                        Picker("Workspace", selection: $separate) {
                            Text("Shared Directory").tag(false)
                            Text("New Git Worktree").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .disabled(created != nil)
                    }
                    if separate {
                        GridRow {
                            Text("New Branch")
                            TextField("For example, feature/search", text: $branch)
                                .accessibilityLabel("New Branch")
                                .disabled(created != nil)
                        }
                        WorkspaceWorktreePreview(repository: repository, branch: branch, directory: location.directory,
                                                 created: created != nil)
                    }
                }
            }
            if let gitFailure {
                Text(verbatim: gitFailure.localizedDescription).font(.callout).foregroundStyle(.secondary)
                if separate {
                    Button("Use Shared Directory") { separate = false }
                }
            }
            if let failure {
                Text(verbatim: failure.localizedDescription).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if tool == nil && persistent {
                Text("Closing disconnects this terminal. Its shell and jobs keep using resources until ended.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if tool == .codex {
                Text("In Codex, use /hooks to trust event hooks and show sidebar status.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button { dismiss() } label: {
                    StableButtonTitle(title: localized("Cancel"), alternate: localized("Close"), showAlternate: created != nil)
                }
                .keyboardShortcut(.cancelAction)
                Button(action: create) { actionLabel }
                    .keyboardShortcut(.defaultAction)
                    .disabled(separate && (branch.isEmpty || repository == nil))
            }
        }
        .buttonStyle(.automatic)
        .padding(22)
        .frame(width: 464)
        .disabled(creating)
        .interactiveDismissDisabled(creating)
        .task { await inspectRepository() }
        .onChange(of: tool) { _ in persistent = false; failure = nil }
        .onChange(of: persistent) { _ in failure = nil }
        .onChange(of: branch) { _ in failure = nil }
        .onChange(of: separate) { _ in failure = nil }
    }

    private enum WorktreeFailure: LocalizedError {
        case missingRepository, inspection(Error), repositoryChanged, missingDirectory

        var errorDescription: String? {
            switch self {
            case .missingRepository: return localized("This directory is no longer a Git repository.")
            case .inspection(let error): return localized("Cannot create a worktree. \(error.localizedDescription)")
            case .repositoryChanged: return localized("The repository changed. Check the new base commit and directory before creating the worktree.")
            case .missingDirectory: return localized("The selected directory is missing or inaccessible. Choose another directory in the new worktree.")
            }
        }
    }

    private func inspectRepository() async {
        do {
            repository = try await WorkspaceRepository.inspect(project.sessionDirectory(nil, in: catalog))
            gitFailure = separate && repository == nil ? .missingRepository : nil
        } catch {
            repository = nil
            gitFailure = .inspection(error)
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = created?.directory ?? location.directory ?? project.directory
        if created != nil { panel.message = localized("Select a starting directory in the new worktree.") }
        panel.prompt = localized("Choose Directory")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try location.select(url, in: project, catalog: catalog)
            failure = nil
        } catch {
            failure = error
        }
    }

    private func create() {
        guard !creating else { return }
        creating = true
        failure = nil
        Task { @MainActor in
            defer { creating = false }
            await launch()
        }
    }

    private func launch() async {
        do {
            if let groupID, !groups.contains(where: { $0.id == groupID }) { throw WorkspaceGroupError.changed }
            let backend = try (tool == nil && persistent) ? WorkspacePersistentTool() : nil
            if separate && created == nil {
                guard let repository else { throw WorkspaceGitError.invalidWorktree }
                let source = try location.validated(in: project, catalog: catalog)
                let relative = try repository.relativePath(of: source)
                let tree = try await repository.create(branch: branch, sessionDirectory: source)
                location.use(tree, subdirectory: relative)
            }
            let destination = try location.validated(in: project, catalog: catalog)
            if let backend {
                guard model.mode == .workspace else { throw WorkspaceLaunchError.cannotCreateTab }
                let record = try await WorkspacePersistentStore.shared.create(
                    project: project, group: groupID, directory: destination, worktree: created, name: name, using: backend
                )
                do {
                    try record.open(in: model, splitRight: splitRight)
                    dismiss()
                } catch {
                    managing = true
                    failure = WorkspacePersistentError.created
                }
                return
            }
            guard try model.newSession(
                in: project, agent: tool, name: name, directory: destination, splitRight: splitRight,
                groupID: groupID, worktree: created
            ) != nil else {
                failure = WorkspaceLaunchError.cannotCreateTab
                return
            }
            dismiss()
        } catch WorkspaceGitError.repositoryChanged {
            await inspectRepository()
            failure = repository == nil ? nil : WorktreeFailure.repositoryChanged
        } catch WorkspaceCatalog.DirectoryError.unavailable where created != nil {
            failure = WorktreeFailure.missingDirectory
        } catch {
            failure = error
        }
    }
}

private struct WorkspaceWorktreePreview: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let repository: WorkspaceRepository
    let branch: String
    let directory: URL?
    let created: Bool

    var body: some View {
        let base = repository.branch.isEmpty ? "HEAD" : repository.branch
        let target = repository.destination(for: branch)
        let relative = directory?.pathComponents.dropFirst(repository.directory.pathComponents.count)
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("Base Commit", systemImage: "arrow.triangle.branch")
                Text(verbatim: base).lineLimit(1).truncationMode(.middle)
                Text(verbatim: String(repository.commit.prefix(10))).monospaced().help(repository.commit)
            }
            if !branch.isEmpty {
                Text(verbatim: target.path).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let relative, !relative.isEmpty {
                    Text(verbatim: localized("Start in subdirectory  \(relative.joined(separator: "/"))")).lineLimit(2)
                }
            }
            Text(created ? localized("The worktree is ready. Closing this panel keeps its directory and branch.") : localized("The new worktree excludes uncommitted changes and will remain after the session ends."))
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .gridCellColumns(2)
        .gridCellUnsizedAxes(.horizontal)
    }
}
