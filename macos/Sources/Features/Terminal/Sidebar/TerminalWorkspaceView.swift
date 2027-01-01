import SwiftUI

private extension WorkspaceSection.Entry {
    // The UUID is the scroll target of the real row. SwiftUI can cache the
    // reader's identity after removal, so the key must not own the terminal.
    var shellLabelID: ObjectIdentifier { ObjectIdentifier(surface) }
}

struct TerminalWorkspaceView: View {
    @Environment(\.workspaceMetrics) private var metrics
    @ObservedObject var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel
    var catalog = WorkspaceCatalog.shared
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var presentation = ProjectPresentation()
    @State private var duplicateShellLabels = Set<WorkspaceShellLabel>()

    // Only the next inactive layout needs this count. Publishing it on
    // appearance would build all the newly mounted session rows a second time.
    private final class ProjectPresentation: ObservableObject {
        var eagerCount: Int?
    }

    private var isActive: Bool { !model.tabs.isEmpty || model.current.window == nil }

    var body: some View {
        // Keep previously shown headers for quick tab switches. Inactive tabs
        // have no session rows and read the latest catalog when tabs repopulate.
        if isActive || presentation.eagerCount != nil {
            projects
                .onReceive(catalog.objectWillChange) { _ in
                    // Catalog edits only affect this list. The titlebar and
                    // terminal background also observe the sidebar model.
                    if isActive { presentation.objectWillChange.send() }
                }
        }
    }

    @ViewBuilder private var projects: some View {
        let sections = model.workspaceSections(in: catalog)
        // Every possible scroll target and the headers above it need their
        // actual heights on the first layout, including the last split.
        let eagerCount = isActive
            ? sections.lastIndex(where: { !$0.entries.isEmpty }).map { $0 + 1 } ?? 0
            : presentation.eagerCount ?? 0
        let spacing: CGFloat = model.usesGlass ? 4 : 8
        let target = (model.canvas == nil ? model.focusedSession : model.canvas?.selected).map { surface in
            let session = surface.workspaceSession
            let project = catalog.projects.first { $0.id == session.projectID }
            return WorkspaceScrollTarget(
                id: surface.id,
                tabs: model.tabs.map(\.id),
                projectID: project?.id,
                groupID: project?.group(session.groupID)?.id,
                reactivation: model.workspaceReactivation
            )
        }
        VStack(spacing: 0) {
            WorkspaceAgentShortcuts(model: model)
            projectHeader
            if let restore = WorkspaceRestore.shared {
                WorkspaceRecoverySummaryBanner(restore: restore, model: model)
            }
            if let error = catalog.storageError {
                Text(verbatim: error).font(.caption).padding(10)
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: spacing) {
                        ForEach(sections.prefix(eagerCount)) { section in
                            projectSection(section, target: target)
                        }
                        if isActive && eagerCount < sections.count {
                            LazyVStack(alignment: .leading, spacing: spacing) {
                                ForEach(sections.dropFirst(eagerCount)) { section in
                                    projectSection(section, target: target)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, model.workspaceRowInset)
                    .padding(.bottom, 6)
                    .onPreferenceChange(WorkspaceShellLabelCounts.self) { counts in
                        let duplicates = WorkspaceShellLabelCounts.duplicates(in: counts)
                        if duplicates != duplicateShellLabels { duplicateShellLabels = duplicates }
                    }
                }
                .onAppear {
                    presentation.eagerCount = eagerCount
                    if let target { proxy.scrollTo(target.id) }
                }
                .onChange(of: eagerCount) { presentation.eagerCount = $0 }
                .onChange(of: target) { if let target = $0 { proxy.scrollTo(target.id) } }
                .contentShape(Rectangle())
                .contextMenu {
                    Button("Add Project…") { model.chooseDirectory() }
                    if let focused = model.focusedSession, focused.pwd?.hasPrefix("/") == true {
                        Button("Add Current Directory as Project") { model.addDirectory(of: focused) }
                    }
                    Divider()
                    Button("Persistent Sessions…") { model.toolRequest = .init(page: .persistentSessions) }
                    Button("Compact Mode") { model.current.window?.terminalController?.showLightSidebar(nil) }
                    Button("Hide Sidebar") { model.current.window?.terminalController?.toggleTerminalSidebar(nil) }
                }
            }
            Divider().padding(.horizontal, model.usesGlass ? 15 : 10)
            VStack(spacing: 0) {
                if !model.showsServices {
                    WorkspaceServiceSidebarError(page: model.servicePage)
                }
                Button { model.current.window?.terminalController?.toggleWorkspaceCanvas(nil) } label: {
                    WorkspaceRowLabel(glass: model.usesGlass, icon: Image(systemName: model.canvas == nil ? "rectangle.3.group" : "terminal")) {
                        Text(verbatim: model.canvasTitle).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
                .accessibilityIdentifier("WorkspaceCanvas")
                WorkspaceServiceLink(model: model)
            }
            .padding(.horizontal, model.workspaceRowInset)
            .padding(.vertical, 8)
        }
        .buttonStyle(FeedbackButtonStyle(color: model.foreground))
        .focusable(false)
    }

    private var projectHeader: some View {
        // Give the localized heading first use of space left by the fixed buttons.
        // Flexible gaps keep the same buttons and their sheets alive during a resize.
        let gap = Spacer(minLength: 0).frame(maxWidth: 4)
        return HStack(spacing: 0) {
            if !model.showsGlassToolbar {
                Spacer(minLength: 0).frame(maxWidth: model.usesGlass ? 8 : 7)
            }
            ViewThatFits(in: .horizontal) {
                Text("Projects")
                    .font(.system(size: metrics.labelSize - 2, weight: .semibold))
                    .foregroundStyle(model.foreground.opacity(0.7))
                    .fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            Button { model.toolRequest = .init(page: .snapshots()) } label: {
                Image(systemName: "square.stack.3d.up").workspaceIconFrame()
            }
            .help("Workspace Snapshots")
            .accessibilityLabel("Workspace Snapshots")
            if !model.showsGlassToolbar || !model.pendingFitsInTitlebar {
                gap
                WorkspacePendingButton()
            }
            if !model.showsGlassToolbar {
                gap
                Button { model.current.window?.terminalController?.showSessionSwitcher(nil) } label: {
                    Image(systemName: "magnifyingglass").workspaceIconFrame()
                }
                .help(model.sessionSwitcherShortcut.map { localized("Quick Switch Session (\($0))") } ?? localized("Quick Switch Session"))
                .accessibilityLabel("Quick Switch Session")
                gap
                WorkspaceLayoutButton(model: model)
            }
            gap
            Button { model.chooseDirectory() } label: {
                Image(systemName: "plus").workspaceIconFrame()
            }
            .help("Add Project")
            .accessibilityLabel("Add Project")
            .disabled(catalog.storageError != nil)
        }
        .font(.system(size: metrics.labelSize))
        .padding(.leading, model.showsGlassToolbar ? 15 : 7)
        .padding(.trailing, model.usesGlass ? model.workspaceRowInset + 2 : 8)
        .padding(.vertical, model.usesGlass ? 2 : 4)
    }

    private func projectSection(_ section: WorkspaceSection, target: WorkspaceScrollTarget?) -> some View {
        let spacing: CGFloat = model.usesGlass ? 0 : 2
        // When services are the only possible rows, their spacing must disappear with them.
        let hasSessionsOrGroups = !section.entries.isEmpty || section.project?.groups?.isEmpty == false
        return VStack(alignment: .leading, spacing: hasSessionsOrGroups ? spacing : 0) {
            if let project = section.project {
                WorkspaceDisclosure(
                    target: target, collapsed: project.isCollapsed, spacing: spacing,
                    hasRows: true
                ) {
                    let grouped = section.groupedEntries()
                    let serviceCount = WorkspaceServices.shared.rows.lazy.filter { $0.project?.id == project.id }.count
                    let serviceRows = serviceCount == 0 ? 0 : 1 + (model.servicePage.expanded.contains(project.id) ? serviceCount : 0)
                    let baseRowCount = (grouped[nil]?.count ?? 0) + serviceRows
                    return (project.groups ?? []).reduce(baseRowCount) { count, group in
                        count + 1 + (group.isCollapsed ? 0 : (grouped[group.id]?.count ?? 0))
                    }
                } toggle: {
                    catalog.toggleCollapsed(for: project.id)
                } header: { toggle in
                    projectHeader(project, section: section, toggle: toggle)
                } rows: {
                    WorkspaceServiceSidebar(model: model, project: project, page: model.servicePage)
                        .padding(.top, hasSessionsOrGroups ? 0 : spacing)
                    projectRows(project, section: section, target: target, spacing: spacing)
                }
            } else {
                ungroupedHeader
                rows(section, selection: target?.id)
            }
        }
    }

    @ViewBuilder
    private func projectRows(_ project: WorkspaceProject, section: WorkspaceSection, target: WorkspaceScrollTarget?, spacing: CGFloat) -> some View {
        let grouped = section.groupedEntries()
        ForEach(project.groups ?? []) { group in
            let subset = WorkspaceSection(project: project, entries: grouped[group.id] ?? [])
            WorkspaceDisclosure(
                target: target, collapsed: group.isCollapsed, spacing: spacing, hasRows: !subset.entries.isEmpty
            ) {
                subset.entries.count
            } toggle: {
                catalog.toggleCollapsed(for: project.id, groupID: group.id)
            } header: { toggle in
                WorkspaceGroupHeader(model: model, project: project, group: group, section: subset, toggle: toggle)
            } rows: {
                rows(subset, selection: target?.id)
                    .padding(.leading, 17)
            }
        }
        rows(WorkspaceSection(project: project, entries: grouped[nil] ?? []), selection: target?.id)
    }

    @ViewBuilder private func rows(_ section: WorkspaceSection, selection: UUID?) -> some View {
        if !section.entries.isEmpty {
            // An untitled shell's display name and duplicate key must change
            // together even when the shell is outside the lazy stack's viewport.
            let terminalTitle = String(localized: "Terminal", bundle: language.resources)
            WorkspaceSessionList(section.entries, model: model, selection: selection) { entry, selected in
                WorkspaceSessionRow(
                    model: model, entry: entry, section: section,
                    projects: catalog.projects, selected: selected,
                    status: entry.surface.workspaceAgent?.status, duplicateShellLabels: duplicateShellLabels,
                    terminalTitle: terminalTitle
                )
            }
            .background {
                if model.usesGlass {
                    ForEach(section.entries, id: \.shellLabelID) { entry in
                        if entry.location.split == nil, entry.surface.workspaceAgent == nil {
                            WorkspaceShellLabelReader(surface: entry.surface, projectID: section.id, terminalTitle: terminalTitle)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private func folderColor(selected: Bool) -> Color {
        if model.usesGlass { return colorScheme == .dark ? .cyan : .accentColor }
        return selected ? .accentColor : model.foreground.opacity(0.75)
    }

    private var ungroupedHeader: some View {
        let name = localized("Ungrouped")
        let tidyLabel = localized("Tidy terminals in \(name)")
        func tidy() { tidySection(nil) }

        return WorkspaceHeader(model: model, highlightsPrimary: false) {
            Text("Ungrouped")
                .font(.system(size: metrics.labelSize - 2, weight: .medium))
                .foregroundStyle(model.foreground.opacity(0.65))
                .padding(.leading, model.usesGlass ? 0 : 7)
                .frame(maxWidth: .infinity, minHeight: metrics.rowHeight, alignment: .leading)
                .accessibilityAction(named: Text(verbatim: tidyLabel), tidy)
        } actions: { hovered in
            tidyButton(tidyLabel, hovered: hovered, action: tidy)
        }
    }

    private func tidySection(_ id: UUID?) {
        guard let controller = model.current.window?.terminalController else { return }
        WorkspaceTidy(controller, scope: .section(id: id, catalog: catalog))?.perform()
    }

    private func tidyButton(_ label: String, hovered: Bool, action: @escaping () -> Void) -> some View {
        // Keep the title's width stable when the pointer enters the row.
        Button(action: action) {
            WorkspaceBroom()
                .stroke(style: StrokeStyle(lineWidth: metrics.labelSize / 10, lineCap: .round, lineJoin: .round))
                .frame(width: metrics.labelSize + 2, height: metrics.labelSize + 2)
                .workspaceIconFrame()
        }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityHidden(!hovered)
        .opacity(hovered ? 1 : 0)
        .disabled(!hovered)
        .allowsHitTesting(hovered)
    }

    private func projectHeader(_ project: WorkspaceProject, section: WorkspaceSection, toggle: @escaping () -> Void) -> some View {
        let selected = section.entries.contains { $0.surface === model.focusedSession }
        let selectedHeader = project.isCollapsed && selected
        let height = metrics.rowHeight
        let hasHistory = project.conversations?.isEmpty == false
        // Reserve space for all four actions before hover so the menu and plus never move.
        let rowWidth = model.contentWidth - 2 * model.workspaceRowInset
        let labelWidth = 20 + 2 + 3 * metrics.labelSize
        let actionWidth = WorkspaceMetrics.buttonSide + 2
        let compactHistory = hasHistory && rowWidth < labelWidth + 4 * actionWidth
        let spacing: CGFloat = rowWidth < labelWidth + 3 * actionWidth ? 0 : 2
        let tidyLabel = localized("Tidy terminals in \(project.name)")
        func tidy() { tidySection(project.id) }

        return WorkspaceHeader(model: model, actionSpacing: spacing) {
            Button(action: toggle) {
                Image(systemName: "chevron.right")
                    .font(.system(size: metrics.labelSize - 4, weight: .semibold))
                    .rotationEffect(.degrees(project.isCollapsed ? 0 : 90))
                    .frame(width: 20, height: height)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(project.isCollapsed ? localized("Expand Project") : localized("Collapse Project"))
            Button {
                // A previous click can add a native tab before SwiftUI redraws this header.
                let sections = model.workspaceSections(in: catalog, tabs: model.windowTabs)
                guard let current = sections.first(where: { $0.id == project.id }) else { return }
                catalog.setCollapsed(false, for: project.id)
                if let session = current.mostRecent {
                    model.selectSession(session)
                } else if let restore = WorkspaceRestore.shared, restore.canReopen(project.id) {
                    restore.reopen(project.id, from: model)
                } else {
                    model.openSession(in: project)
                }
            } label: {
                let name = Text(verbatim: project.name).lineLimit(1).truncationMode(.middle)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: model.usesGlass ? 11 : 7) {
                        Image(systemName: model.usesGlass && selectedHeader ? "folder.fill" : "folder")
                            .frame(width: model.usesGlass ? 18 : nil)
                            .foregroundStyle(folderColor(selected: selected))
                        // Give the name priority over the folder when actions leave little space.
                        name.frame(idealWidth: metrics.labelSize * 3, alignment: .leading)
                    }
                    name.minimumScaleFactor(0.85)
                }
                .font(.system(size: metrics.labelSize, weight: .semibold))
                .padding(.leading, 2)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(verbatim: project.name))
            .accessibilityAction(named: Text(verbatim: tidyLabel), tidy)
            .accessibilityAddTraits(selectedHeader ? .isSelected : [])
            .help(project.directory.path)
        } actions: { hovered in
            tidyButton(tidyLabel, hovered: hovered, action: tidy)
            Menu {
                if compactHistory {
                    Button("Recent Conversations") { model.historyProject = project }
                    Divider()
                }
                Button("Persistent Sessions…") {
                    model.newSessionRequest = .init(project: project, persistent: true)
                }
                WorkspaceToolMenu(model: model, project: project)
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: metrics.labelSize)).workspaceIconFrame()
            }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize()
            .help("Project Tools")
            .accessibilityLabel(localized("Tools for \(project.name)"))
            if hasHistory && !compactHistory {
                Button { model.historyProject = project } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: metrics.labelSize))
                        .workspaceIconFrame()
                }
                .help("Recent Conversations")
                .accessibilityLabel(localized("Recent conversations in \(project.name)"))
            }
            Button { model.newSessionRequest = .init(project: project) } label: {
                Image(systemName: "plus")
                    .font(.system(size: metrics.labelSize, weight: .medium))
                    .workspaceIconFrame()
            }
            .accessibilityLabel(localized("New session in \(project.name)"))
            .help("Start a Codex, Claude Code, or shell session")
        }
        .background {
            if model.usesGlass && selectedHeader {
                GlassSidebarSelection(selected: true, hovered: false)
            }
        }
        .contextMenu {
            Button("New Session…") { model.newSessionRequest = .init(project: project) }
            Button("Persistent Sessions…") { model.newSessionRequest = .init(project: project, persistent: true) }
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

private struct WorkspaceBroom: Shape {
    func path(in rect: CGRect) -> Path {
        var broom = Path()
        broom.move(to: CGPoint(x: 21.5, y: 2))
        broom.addLine(to: CGPoint(x: 13.5, y: 10))
        broom.move(to: CGPoint(x: 8, y: 11))
        broom.addCurve(to: CGPoint(x: 15, y: 16),
                       control1: CGPoint(x: 11, y: 6), control2: CGPoint(x: 18, y: 11))
        broom.addLine(to: CGPoint(x: 11.5, y: 22))
        broom.addQuadCurve(to: CGPoint(x: 2, y: 16), control: CGPoint(x: 5, y: 21))
        broom.addQuadCurve(to: CGPoint(x: 8, y: 11), control: CGPoint(x: 6, y: 16))
        broom.closeSubpath()
        broom.move(to: CGPoint(x: 8, y: 11))
        broom.addLine(to: CGPoint(x: 15, y: 16))
        broom.move(to: CGPoint(x: 7, y: 20.5))
        broom.addLine(to: CGPoint(x: 10, y: 17))
        return broom.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24))
    }
}
