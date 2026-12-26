import SwiftUI

struct WorkspaceNewSessionView: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var tool: WorkspaceAgent? = .codex
    @State private var name = ""
    @State private var location = WorkspaceLaunchDirectory()
    @State private var splitRight = false
    @State private var failure: String?
    @State private var groupID: UUID?
    @State private var repository: WorkspaceRepository?
    @State private var gitFailure: String?
    @State private var separate = false
    @State private var branch = ""
    @State private var creating = false
    private var created: WorkspaceWorktree? { location.worktree }

    init(model: TerminalSidebarModel, request: WorkspaceSessionRequest) {
        self.model = model
        project = request.project
        _groupID = State(initialValue: request.groupID)
    }

    private var groups: [WorkspaceTaskGroup] {
        catalog.projects.first { $0.id == project.id }?.groups ?? []
    }

    private var action: String {
        if creating { return "正在创建…" }
        if created != nil { return "重试启动" }
        return separate ? "创建工作树并启动" : "创建会话"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Text("新建会话").font(.title2.weight(.semibold))
                Label(project.name, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                GridRow {
                    Text("类型")
                    Picker("类型", selection: $tool) {
                        ForEach(WorkspaceAgent.allCases, id: \.self) { agent in
                            Text(verbatim: agent.rawValue).tag(Optional(agent))
                        }
                        Text("Shell").tag(WorkspaceAgent?.none)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                GridRow {
                    Text("名称")
                    TextField("可选，留空时使用终端标题", text: $name)
                        .accessibilityLabel("会话名称")
                }
                if !groups.isEmpty || groupID != nil {
                    GridRow {
                        Text("任务组")
                        Picker("任务组", selection: $groupID) {
                            Text("不分组").tag(UUID?.none)
                            ForEach(groups) { group in Text(verbatim: group.name).tag(Optional(group.id)) }
                            if let groupID, !groups.contains(where: { $0.id == groupID }) {
                                Text("已解散，请重新选择").tag(Optional(groupID)).disabled(true)
                            }
                        }
                        .labelsHidden()
                    }
                }
                GridRow {
                    Text("位置")
                    Picker("打开位置", selection: $splitRight) {
                        Text("新标签").tag(false)
                        Text("右侧分屏").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                GridRow {
                    Text("目录")
                    Button(action: chooseDirectory) {
                        HStack {
                            Image(systemName: "folder")
                            Text(verbatim: (location.directory ?? project.directory).path)
                                .lineLimit(1).truncationMode(.head)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    .help(created == nil ? "选择项目目录或子目录" : "在已创建的工作树内选择启动目录")
                }
                if let repository {
                    GridRow {
                        Text("工作区")
                        Picker("工作区", selection: $separate) {
                            Text("共用目录").tag(false)
                            Text("新建 Git 工作树").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .disabled(created != nil)
                    }
                    if separate {
                        GridRow {
                            Text("新分支")
                            TextField("例如 feature/search", text: $branch)
                                .accessibilityLabel("新分支")
                                .disabled(created != nil)
                        }
                        WorkspaceWorktreePreview(repository: repository, branch: branch, directory: location.directory,
                                                 created: created != nil)
                    }
                }
            }
            if let gitFailure {
                Text(verbatim: gitFailure).font(.callout).foregroundStyle(.secondary)
                if separate {
                    Button("改用共用目录") { separate = false }
                }
            }
            if let failure {
                Text(verbatim: failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if tool == .codex {
                Text("首次在 Codex 的 /hooks 中信任事件钩子后，侧栏才会显示状态。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(created == nil ? "取消" : "关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, action: create).keyboardShortcut(.defaultAction)
                    .disabled(separate && (branch.isEmpty || repository == nil))
            }
        }
        .buttonStyle(.automatic)
        .padding(22)
        .frame(width: 464)
        .disabled(creating)
        .interactiveDismissDisabled(creating)
        .task { await inspectRepository() }
        .onChange(of: branch) { _ in failure = nil }
        .onChange(of: separate) { _ in failure = nil }
    }

    private func inspectRepository() async {
        do {
            repository = try await WorkspaceRepository.inspect(project.sessionDirectory(nil, in: catalog))
            gitFailure = separate && repository == nil ? "此目录已不是 Git 仓库。" : nil
        } catch {
            repository = nil
            gitFailure = "无法新建工作树。\(error.localizedDescription)"
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = created?.directory ?? location.directory ?? project.directory
        if created != nil { panel.message = "请在已创建的工作树内选择启动目录。" }
        panel.prompt = "选择目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try location.select(url, in: project, catalog: catalog)
            failure = nil
        } catch {
            failure = error.localizedDescription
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
            if separate && created == nil {
                guard let repository else { throw WorkspaceGitError.invalidWorktree }
                let source = try location.validated(in: project, catalog: catalog)
                let relative = try repository.relativePath(of: source)
                let tree = try await repository.create(branch: branch, sessionDirectory: source)
                location.use(tree, subdirectory: relative)
            }
            let destination = try location.validated(in: project, catalog: catalog)
            guard try model.newSession(
                in: project, agent: tool, name: name, directory: destination, splitRight: splitRight,
                groupID: groupID, worktree: created
            ) != nil else {
                failure = "无法在当前窗口新建标签。"
                return
            }
            dismiss()
        } catch WorkspaceGitError.repositoryChanged {
            await inspectRepository()
            failure = repository == nil ? nil : "仓库已更换，请核对新的基准提交和目录后再创建。"
        } catch WorkspaceCatalog.DirectoryError.unavailable where created != nil {
            failure = "所选目录未检出或不可访问，请在新工作树内重新选择目录。"
        } catch {
            failure = error.localizedDescription
        }
    }
}

private struct WorkspaceWorktreePreview: View {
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
                Label("基准提交", systemImage: "arrow.triangle.branch")
                Text(verbatim: base).lineLimit(1).truncationMode(.middle)
                Text(verbatim: String(repository.commit.prefix(10))).monospaced().help(repository.commit)
            }
            if !branch.isEmpty {
                Text(verbatim: target.path).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let relative, !relative.isEmpty {
                    Text(verbatim: "启动子目录　\(relative.joined(separator: "/"))").lineLimit(2)
                }
            }
            Text(created ? "工作树已创建，关闭面板将保留目录和分支。" : "新工作树不包含未提交的改动，关闭会话后会保留。")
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
