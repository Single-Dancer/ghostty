import SwiftUI

struct TerminalWorkspaceView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var duplicateShellLabels = Set<WorkspaceShellLabel>()

    var body: some View {
        let sections = model.workspaceSections(in: catalog)
        let selection = model.focusedSession?.id
        VStack(spacing: 0) {
            WorkspaceAgentShortcuts(model: model)
            HStack {
                Text("Projects")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.foreground.opacity(0.7))
                Spacer()
                Button { model.toolRequest = .init(page: .snapshots()) } label: {
                    Image(systemName: "square.stack.3d.up").frame(width: 24, height: 24)
                }
                .help("Workspace Snapshots")
                .accessibilityLabel("Workspace Snapshots")
                if !model.showsGlassToolbar {
                    Button { model.current.window?.terminalController?.showSessionSwitcher(nil) } label: {
                        Image(systemName: "magnifyingglass").frame(width: 24, height: 24)
                    }
                    .help(model.sessionSwitcherShortcut.map { localized("Quick Switch Session (\($0))") } ?? localized("Quick Switch Session"))
                    .accessibilityLabel("Quick Switch Session")
                    WorkspaceLayoutButton(model: model)
                }
                if model.usesGlass {
                    Button { model.chooseDirectory() } label: {
                        Image(systemName: "plus").frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .help("Add Project")
                    .accessibilityLabel("Add Project")
                    .disabled(catalog.storageError != nil)
                }
            }
            .padding(.leading, model.usesGlass ? 15 : 14)
            .padding(.trailing, model.usesGlass ? 10 : 8)
            .padding(.vertical, model.usesGlass ? 4 : 6)

            if let error = catalog.storageError {
                Text(verbatim: error).font(.caption).padding(10)
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: model.usesGlass ? 4 : 8) {
                        ForEach(sections) { section in
                            projectSection(section, selection: selection)
                        }
                    }
                    .padding(.leading, model.usesGlass ? 15 : 7)
                    .padding(.trailing, model.usesGlass ? 8 : 7)
                    .padding(.bottom, 6)
                    .onPreferenceChange(WorkspaceShellLabelCounts.self) { counts in
                        let duplicates = WorkspaceShellLabelCounts.duplicates(in: counts)
                        if duplicates != duplicateShellLabels { duplicateShellLabels = duplicates }
                    }
                }
                .onAppear { if let selection { proxy.scrollTo(selection) } }
                .onChange(of: selection) { if let id = $0 { proxy.scrollTo(id) } }
                .onChange(of: model.tabs.map(\.id)) { _ in
                    if let selection { proxy.scrollTo(selection) }
                }
                .contentShape(Rectangle())
                .contextMenu {
                    Button("Add Project…") { model.chooseDirectory() }
                    if let focused = model.focusedSession, focused.pwd?.hasPrefix("/") == true {
                        Button("Add Current Directory as Project") { model.addDirectory(of: focused) }
                    }
                    Divider()
                    Button("Compact Mode") { model.current.window?.terminalController?.showLightSidebar(nil) }
                    Button("Hide Sidebar") { model.current.window?.terminalController?.toggleTerminalSidebar(nil) }
                }
            }
            Button { model.chooseDirectory() } label: {
                Label("Add Project", systemImage: "folder.badge.plus")
                    .font(.system(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: model.usesGlass ? 48 : 36, alignment: .leading)
                    .padding(.horizontal, model.usesGlass ? 20 : 14)
                    .contentShape(Rectangle())
            }
            .disabled(catalog.storageError != nil)
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func projectSection(_ section: WorkspaceSection, selection: UUID?) -> some View {
        VStack(alignment: .leading, spacing: model.usesGlass ? 0 : 2) {
            if let project = section.project {
                projectHeader(project, section: section)
            } else {
                Text("Ungrouped")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(model.foreground.opacity(0.65))
                    .padding(.horizontal, model.usesGlass ? 0 : 7)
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
                status: entry.surface.workspaceAgent?.status, duplicateShellLabels: duplicateShellLabels
            )
        }
    }

    private func folderColor(selected: Bool) -> Color {
        if model.usesGlass { return colorScheme == .dark ? .cyan : .accentColor }
        return selected ? .accentColor : model.foreground.opacity(0.75)
    }

    private func projectHeader(_ project: WorkspaceProject, section: WorkspaceSection) -> some View {
        let selected = section.entries.contains { $0.surface === model.focusedSession }
        let selectedHeader = project.isCollapsed && selected
        return HStack(spacing: 2) {
            Button { catalog.setCollapsed(!project.isCollapsed, for: project.id) } label: {
                Image(systemName: project.isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(project.isCollapsed ? localized("Expand Project") : localized("Collapse Project"))
            Button {
                catalog.setCollapsed(false, for: project.id)
                if let session = section.mostRecent {
                    model.selectSession(session)
                } else {
                    model.openSession(in: project)
                }
            } label: {
                HStack(spacing: model.usesGlass ? 11 : 7) {
                    Image(systemName: model.usesGlass && selectedHeader ? "folder.fill" : "folder")
                        .frame(width: model.usesGlass ? 18 : nil)
                        .foregroundStyle(folderColor(selected: selected))
                    Text(verbatim: project.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: model.usesGlass ? 14 : 13, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: model.usesGlass ? 31 : 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(verbatim: project.name))
            .accessibilityAddTraits(selectedHeader ? .isSelected : [])
            .help(project.directory.path)
            Menu {
                WorkspaceToolMenu(model: model, project: project)
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 24, height: 28)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Project Tools")
            .accessibilityLabel(localized("Tools for \(project.name)"))
            if project.conversations?.isEmpty == false {
                Button { model.historyProject = project } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13))
                        .frame(width: 24, height: 28)
                        .contentShape(Rectangle())
                }
                .help("Recent Conversations")
                .accessibilityLabel(localized("Recent conversations in \(project.name)"))
            }
            Button { model.newSessionRequest = .init(project: project) } label: {
                Image(systemName: "plus")
                    .font(.system(size: model.usesGlass ? 13 : 12, weight: .medium))
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(localized("New session in \(project.name)"))
            .help("Start a Codex, Claude Code, or shell session")
        }
        .padding(.trailing, model.usesGlass ? 2 : 0)
        .background {
            if model.usesGlass && selectedHeader {
                GlassSidebarSelection(selected: true, hovered: false)
            }
        }
        .contextMenu {
            Button("New Session…") { model.newSessionRequest = .init(project: project) }
            Button("New Shell") { model.openSession(in: project) }
            Button("New Task Group…") { model.groupRequest = .init(project: project) }
            Divider()
            WorkspaceToolMenu(model: model, project: project)
            Divider()
            Button("Rename Project…") { model.renameProject(project) }
            Button("Locate…") { model.chooseDirectory(for: project) }
            Divider()
            Button("Move Project Up") { catalog.move(project.id, by: -1) }
                .disabled(project.id == catalog.projects.first?.id)
            Button("Move Project Down") { catalog.move(project.id, by: 1) }
                .disabled(project.id == catalog.projects.last?.id)
            Divider()
            Button("Remove Project…") { model.removeProject(project) }
        }
    }
}
