import SwiftUI

struct TerminalWorkspaceView: View {
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject private var catalog = WorkspaceCatalog.shared

    var body: some View {
        let sections = model.workspaceSections(in: catalog)
        let selection = model.focusedSession?.id
        VStack(spacing: 0) {
            WorkspaceAgentShortcuts(model: model)
            HStack {
                Text("项目")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.foreground.opacity(0.7))
                Spacer()
                Button { model.current.window?.terminalController?.showSessionSwitcher(nil) } label: {
                    Image(systemName: "magnifyingglass").frame(width: 24, height: 24)
                }
                .help(model.sessionSwitcherShortcut.map { "快速切换会话 (\($0))" } ?? "快速切换会话")
                .accessibilityLabel("快速切换会话")
                WorkspaceLayoutButton(model: model)
                Button { model.current.window?.terminalController?.showLightSidebar(nil) } label: {
                    Image(systemName: "sidebar.left").frame(width: 24, height: 24)
                }
                .help("切换至轻量侧栏")
                .accessibilityLabel("切换至轻量侧栏")
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.vertical, 6)

            if let error = catalog.storageError {
                Text(verbatim: error).font(.caption).padding(10)
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(sections) { section in
                            projectSection(section, selection: selection)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.bottom, 6)
                }
                .onAppear { if let selection { proxy.scrollTo(selection) } }
                .onChange(of: selection) { if let id = $0 { proxy.scrollTo(id) } }
                .onChange(of: model.tabs.map(\.id)) { _ in
                    if let selection { proxy.scrollTo(selection) }
                }
                .contentShape(Rectangle())
                .contextMenu {
                    Button("添加项目…") { model.chooseDirectory() }
                    if let focused = model.focusedSession, focused.pwd?.hasPrefix("/") == true {
                        Button("将当前目录添加为项目") { model.addDirectory(of: focused) }
                    }
                    Divider()
                    Button("轻量侧栏") { model.current.window?.terminalController?.showLightSidebar(nil) }
                    Button("Hide Sidebar") { model.current.window?.terminalController?.toggleTerminalSidebar(nil) }
                }
            }
            Button { model.chooseDirectory() } label: {
                Label("添加项目", systemImage: "folder.badge.plus")
                    .font(.system(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .padding(.horizontal, 14)
                    .contentShape(Rectangle())
            }
            .disabled(catalog.storageError != nil)
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func projectSection(_ section: WorkspaceSection, selection: UUID?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let project = section.project {
                projectHeader(project, section: section)
            } else {
                Text("未分组")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(model.foreground.opacity(0.65))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
            }
            if section.project?.isCollapsed != true {
                let grouped = section.groupedEntries()
                if let project = section.project {
                    ForEach(project.groups ?? []) { group in
                        let subset = WorkspaceSection(project: project, entries: grouped[group.id] ?? [])
                        WorkspaceGroupHeader(model: model, project: project, group: group, section: subset)
                        if !group.isCollapsed {
                            rows(subset, selection: selection)
                                .padding(.leading, 17)
                        }
                    }
                }
                rows(WorkspaceSection(project: section.project, entries: grouped[nil] ?? []), selection: selection)
            }
        }
    }

    private func rows(_ section: WorkspaceSection, selection: UUID?) -> some View {
        ForEach(section.entries) { entry in
            WorkspaceSessionRow(
                model: model, entry: entry, section: section,
                projects: catalog.projects, selected: entry.id == selection,
                status: entry.surface.workspaceAgent?.status
            )
        }
    }

    private func projectHeader(_ project: WorkspaceProject, section: WorkspaceSection) -> some View {
        let selected = section.entries.contains { $0.surface === model.focusedSession }
        return HStack(spacing: 2) {
            Button { catalog.setCollapsed(!project.isCollapsed, for: project.id) } label: {
                Image(systemName: project.isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(project.isCollapsed ? "展开项目" : "折叠项目")
            Button {
                catalog.setCollapsed(false, for: project.id)
                if let session = section.mostRecent {
                    model.selectSession(session)
                } else {
                    model.openSession(in: project)
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "folder")
                        .foregroundStyle(selected ? Color.accentColor : model.foreground.opacity(0.75))
                    Text(verbatim: project.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .help(project.directory.path)
            if project.conversations?.isEmpty == false {
                Button { model.historyProject = project } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13))
                        .frame(width: 24, height: 28)
                        .contentShape(Rectangle())
                }
                .help("最近对话")
                .accessibilityLabel("\(project.name) 最近对话")
            }
            Button { model.newSessionRequest = .init(project: project) } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("在 \(project.name) 新建会话")
            .help("新建 Codex、Claude Code 或 Shell 会话")
        }
        .contextMenu {
            Button("新建会话…") { model.newSessionRequest = .init(project: project) }
            Button("新建 Shell") { model.openSession(in: project) }
            Button("新建任务组…") { model.groupRequest = .init(project: project) }
            Button("重命名项目…") { model.renameProject(project) }
            Button("重新定位…") { model.chooseDirectory(for: project) }
            Divider()
            Button("上移项目") { catalog.move(project.id, by: -1) }
                .disabled(project.id == catalog.projects.first?.id)
            Button("下移项目") { catalog.move(project.id, by: 1) }
                .disabled(project.id == catalog.projects.last?.id)
            Divider()
            Button("移除项目…") { model.removeProject(project) }
        }
    }
}
