import SwiftUI

struct WorkspaceSessionRow: View {
    let model: TerminalSidebarModel
    let entry: WorkspaceSection.Entry
    let section: WorkspaceSection
    let projects: [WorkspaceProject]
    let selected: Bool
    let status: WorkspaceAgentStatus?
    @State private var hovered = false
    @State private var title = ""
    @State private var directory: String?

    private var surface: Ghostty.SurfaceView { entry.surface }

    var body: some View {
        Button { model.selectSession(surface) } label: {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundStyle(model.foreground.opacity(selected ? 1 : 0.7))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title.isEmpty ? "终端" : title)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    detail
                        .font(.system(size: 11))
                        .foregroundStyle(model.foreground.opacity(0.65))
                        .truncationMode(.head)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                if let status {
                    Spacer(minLength: 0)
                    WorkspaceAgentBadge(status: status)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 41, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                selected ? Color.accentColor.opacity(0.23) : model.foreground.opacity(hovered ? 0.07 : 0),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
        }
        .focusable(false)
        .padding(.leading, 13)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help([surface.pwd, surface.workspaceAgent?.worktree?.directory.path, status?.phase.rawValue]
            .compactMap { $0 }.joined(separator: "\n"))
        // Avoid invalidating the sidebar for unrelated surface changes such as mouse movement.
        .onReceive(surface.$title) { title = $0 }
        .onReceive(surface.$pwd) { directory = TerminalSidebarTab.directoryName($0) }
        .contextMenu {
            Button("重命名会话…") {
                model.selectSession(surface)
                surface.promptTitle()
            }
            if let project = section.project {
                Button("新建任务组…") { model.groupRequest = .init(project: project, selected: [entry.id]) }
                if let groups = project.groups, !groups.isEmpty {
                    Menu("移至任务组") {
                        ForEach(groups) { group in
                            Button(group.name) { model.assignGroup(surface, to: group.id) }
                                .disabled(surface.workspaceSession.groupID == group.id)
                        }
                    }
                    if project.group(surface.workspaceSession.groupID) != nil {
                        Button("移出任务组") { model.assignGroup(surface, to: nil) }
                    }
                }
            }
            Menu("移至项目") {
                ForEach(projects) { project in
                    Button(project.name) { model.assign(surface, to: project.id) }
                        .disabled(project.id == section.id)
                }
                Button("未分组") { model.assign(surface, to: nil) }
                    .disabled(section.project == nil)
            }
            if surface.pwd?.hasPrefix("/") == true {
                Button("将所在目录添加为项目") { model.addDirectory(of: surface) }
            }
            Divider()
            Button("上移会话") { model.moveSession(surface, in: section, by: -1) }
                .disabled(entry.id == section.entries.first?.id)
            Button("下移会话") { model.moveSession(surface, in: section, by: 1) }
                .disabled(entry.id == section.entries.last?.id)
            Divider()
            Button("关闭会话") {
                model.selectSession(surface)
                surface.closeSurface(nil)
            }
        }
    }

    private var icon: String {
        if surface.workspaceAgent?.worktree != nil { return "arrow.triangle.branch" }
        return surface.workspaceAgent == nil ? "terminal" : "sparkle"
    }

    @ViewBuilder
    private var detail: some View {
        if let agent = surface.workspaceAgent, let status {
            let label = "\(agent.tool.rawValue) · \(status.phase.rawValue)"
            if agent.tool == .claude {
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: label).fixedSize()
                    Text(verbatim: "Claude · \(status.phase.rawValue)").accessibilityLabel(label)
                }
            } else {
                Text(verbatim: label)
            }
        } else {
            Text(verbatim: entry.location.detail(directory: directory, project: section.project?.name, title: title))
        }
    }
}
