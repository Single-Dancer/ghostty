import SwiftUI

struct WorkspaceShellLabel: Hashable {
    let projectID: UUID?
    let title: String
    let directory: String

    static func forShell(projectID: UUID?, title: String, directory: String?, terminalTitle: String) -> Self? {
        guard let directory, directory != title else { return nil }
        return Self(projectID: projectID, title: title.isEmpty ? terminalTitle : title, directory: directory)
    }

    func detail(at location: WorkspaceLocation, project: String?, duplicates: Set<Self>) -> String {
        guard duplicates.contains(self) else { return directory }
        return location.detail(directory: directory, project: project, title: title)
    }
}

/// Task groups contribute to their parent project's visible labels. Count the
/// original labels even when the row is displaying its tab number.
struct WorkspaceShellLabelCounts: PreferenceKey {
    typealias Value = [WorkspaceShellLabel: Int]
    static let defaultValue: Value = [:]

    static func reduce(value: inout Value, nextValue: () -> Value) {
        value.merge(nextValue(), uniquingKeysWith: +)
    }

    static func duplicates(in counts: Value) -> Set<WorkspaceShellLabel> {
        Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
    }
}

/// Keep the labels of offscreen shells in the count even when SwiftUI
/// has not built their buttons, menus and drag previews.
struct WorkspaceShellLabelReader: View {
    let surface: Ghostty.SurfaceView
    let projectID: UUID?
    let terminalTitle: String
    @State private var title: String
    @State private var directory: String?

    init(surface: Ghostty.SurfaceView, projectID: UUID?, terminalTitle: String) {
        self.surface = surface
        self.projectID = projectID
        self.terminalTitle = terminalTitle
        _title = State(initialValue: surface.title)
        _directory = State(initialValue: TerminalSidebarTab.directoryName(surface.pwd))
    }

    var body: some View {
        Color.clear
            .preference(key: WorkspaceShellLabelCounts.self, value: count)
            .onReceive(surface.$title) { title = $0 }
            .onReceive(surface.$pwd) { directory = TerminalSidebarTab.directoryName($0) }
    }

    private var count: WorkspaceShellLabelCounts.Value {
        guard let label = WorkspaceShellLabel.forShell(
            projectID: projectID, title: title, directory: directory, terminalTitle: terminalTitle
        ) else { return [:] }
        return [label: 1]
    }
}

struct WorkspaceSessionRow: View {
    @Environment(\.workspaceMetrics) private var metrics
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let model: TerminalSidebarModel
    let entry: WorkspaceSection.Entry
    // A cached hover or menu can outlive the row. Retaining a whole
    // section here would keep every closed terminal in the group alive.
    private let project: WorkspaceProject?
    private let isFirst: Bool
    private let isLast: Bool
    let projects: [WorkspaceProject]
    let selected: Bool
    let status: WorkspaceAgentStatus?
    let duplicateShellLabels: Set<WorkspaceShellLabel>
    let terminalTitle: String
    @State private var hovered = false
    @State private var title: String
    @State private var directory: String?
    @State private var commandState: SurfaceCommandState

    init(
        model: TerminalSidebarModel,
        entry: WorkspaceSection.Entry,
        section: WorkspaceSection,
        projects: [WorkspaceProject],
        selected: Bool,
        status: WorkspaceAgentStatus?,
        duplicateShellLabels: Set<WorkspaceShellLabel>,
        terminalTitle: String
    ) {
        self.model = model
        self.entry = entry
        project = section.project
        isFirst = entry.id == section.entries.first?.id
        isLast = entry.id == section.entries.last?.id
        self.projects = projects
        self.selected = selected
        self.status = status
        self.duplicateShellLabels = duplicateShellLabels
        self.terminalTitle = terminalTitle
        // Start at the values the subscriptions will deliver on attachment.
        // Placeholder labels force a second layout of every newly mounted row.
        _title = State(initialValue: entry.surface.title)
        _directory = State(initialValue: TerminalSidebarTab.directoryName(entry.surface.pwd))
        _commandState = State(initialValue: entry.surface.commandState)
    }

    private var surface: Ghostty.SurfaceView { entry.surface }
    private var displayTitle: String { title.isEmpty ? terminalTitle : title }

    var body: some View {
        let isProjectSession = project != nil
        Button { model.selectSession(surface) } label: {
            HStack(spacing: model.usesGlass ? 11 : 9) {
                sessionIcon
                if surface.workspacePersistent != nil {
                    Image(systemName: "link")
                        .help("Disconnects on close and keeps running")
                        .accessibilityLabel("Disconnects on close and keeps running")
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: displayTitle)
                        .font(.system(size: metrics.labelSize - 1, weight: .medium))
                    detail
                        .font(.system(size: metrics.labelSize - 3))
                        .foregroundStyle(model.foreground.opacity(model.usesGlass ? 0.83 : 0.65))
                        .truncationMode(.head)
                }
                .accessibilityElement(children: .combine)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: model.usesGlass ? .infinity : nil, alignment: .leading)
                if let status {
                    if !model.usesGlass { Spacer(minLength: 0) }
                    // Focusing a live session can clear its unread dot without changing its phase.
                    WorkspaceAgentBadge(status: status, compact: model.usesGlass, reservesUnreadSpace: !status.phase.finished)
                } else if commandState.isRunning || commandState.failedExitCode != nil {
                    if !model.usesGlass { Spacer(minLength: 0) }
                    WorkspaceCommandBadge(state: commandState, compact: model.usesGlass)
                }
            }
            .padding(.horizontal, model.usesGlass ? 9 : 12)
            .padding(.leading, isProjectSession && model.usesGlass ? 15 : 0)
            .frame(maxWidth: .infinity, minHeight: metrics.sessionHeight, alignment: .leading)
            .contentShape(Rectangle())
            .anchorPreference(key: WorkspaceSessionSelection.self, value: .bounds) { selected ? $0 : nil }
            .background {
                let highlight = hovered && !selected
                if model.usesGlass {
                    GlassSidebarSelection(selected: false, hovered: highlight)
                } else {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(model.foreground.opacity(highlight ? 0.07 : 0))
                        .modifier(SidebarHighlightMotion(selected: false, hovered: highlight))
                }
            }
        }
        .buttonStyle(FeedbackButtonStyle(cornerRadius: 7, showsHover: false, color: model.foreground))
        .focusable(false)
        .padding(.leading, isProjectSession && !model.usesGlass ? 13 : 0)
        .onDrag {
            WorkspaceSessionDrag(surface: surface, in: model).itemProvider
        } preview: {
            Label(displayTitle, systemImage: icon)
                .lineLimit(1)
                .padding(8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
        }
        // AppKit can retain hover responders after removing a row.
        .onHover { [hovered = $hovered] in hovered.wrappedValue = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(helpText)
        // Avoid invalidating the sidebar for unrelated surface changes such as mouse movement.
        .onReceive(surface.$title) { title = $0 }
        .onReceive(surface.$pwd) { directory = TerminalSidebarTab.directoryName($0) }
        .onReceive(surface.$commandState) { commandState = $0 }
        .contextMenu {
            Button("Rename Session…") {
                model.selectSession(surface)
                surface.promptTitle()
            }
            if surface.workspaceAgent == nil, !surface.passwordInput {
                Button("Copy Last Command Output") {
                    surface.copyLastCommandOutput(nil)
                }
                Button("Send Last Command Output to Agent…") {
                    model.selectSession(surface)
                    surface.sendLastCommandOutputToAgent(nil)
                }
            }
            if let focused = model.focusedSession {
                let layout = WorkspaceLayout(id: focused.id)
                if focused !== surface {
                    Button("Move Right of Current Session") { layout.apply(.move(entry.id, .right), in: model) }
                    Button("Move Below Current Session") { layout.apply(.move(entry.id, .below), in: model) }
                }
                if entry.location.split != nil {
                    Button("Move to Separate Tab") { layout.apply(.detach(entry.id), in: model) }
                }
            }
            if let project {
                if surface.workspaceAgent != nil {
                    WorkspaceConductorMenu(model: model, project: project, surface: surface)
                }
                if let checkout = surface.workspaceCheckout, checkout.projectID == project.id {
                    WorkspaceToolMenu(model: model, project: project, tree: checkout.worktree)
                }
                Button("New Task Group…") { model.groupRequest = .init(project: project, selected: [entry.id]) }
                if let groups = project.groups, !groups.isEmpty {
                    Menu("Move to Task Group") {
                        ForEach(groups) { group in
                            Button(group.name) { model.assignGroup(surface, to: group.id) }
                                .disabled(surface.workspaceSession.groupID == group.id)
                        }
                    }
                    if project.group(surface.workspaceSession.groupID) != nil {
                        Button("Remove from Task Group") { model.assignGroup(surface, to: nil) }
                    }
                }
            }
            Menu("Move to Project") {
                ForEach(projects) { project in
                    Button(project.name) { model.assign(surface, to: project.id) }
                        .disabled(project.id == self.project?.id)
                }
                Button("Ungrouped") { model.assign(surface, to: nil) }
                    .disabled(project == nil)
            }
            if surface.pwd?.hasPrefix("/") == true {
                Button("Add Enclosing Directory as Project") { model.addDirectory(of: surface) }
            }
            Divider()
            Button("Move Session Up") { move(by: -1) }
                .disabled(isFirst)
            Button("Move Session Down") { move(by: 1) }
                .disabled(isLast)
            Divider()
            Button("Close Session") {
                model.selectSession(surface)
                surface.closeSurface(nil)
            }
        }
    }

    private func move(by offset: Int) {
        let sections = model.workspaceSections(in: .shared, tabs: model.windowTabs)
        guard let section = sections.first(where: { $0.id == project?.id }) else { return }
        let groupID = section.project?.group(surface.workspaceSession.groupID)?.id
        guard let entries = section.groupedEntries()[groupID] else { return }
        model.moveSession(surface, in: WorkspaceSection(project: section.project, entries: entries), by: offset)
    }

    private var helpText: String {
        let position = model.usesGlass ? entry.location.detail(directory: nil, project: nil, title: title) : nil
        let shellSummary = surface.workspaceAgent == nil ? commandState.summary() : nil
        return [surface.pwd, surface.workspaceAgent?.worktree?.directory.path, status?.phase.title, shellSummary, position]
            .compactMap { $0 }.joined(separator: "\n")
    }

    private var icon: String {
        if surface.workspaceAgent?.worktree != nil { return "arrow.triangle.branch" }
        if model.usesGlass, let status {
            return status.receivedStop && status.phase == .idle ? "checkmark.circle" : "sparkles"
        }
        return surface.workspaceAgent == nil ? "terminal" : "sparkle"
    }

    @ViewBuilder
    private var sessionIcon: some View {
        if model.usesGlass {
            Group {
                if surface.workspaceAgent == nil {
                    Text(verbatim: ">_").font(.system(size: metrics.labelSize, weight: .semibold, design: .monospaced))
                } else {
                    Image(systemName: icon).font(.system(size: metrics.labelSize))
                }
            }
            // The two-character prompt needs more than 18 points at the large size.
            .fixedSize()
            .frame(minWidth: 18)
            .accessibilityHidden(true)
        } else {
            Image(systemName: icon)
                .font(.system(size: metrics.labelSize))
                .foregroundStyle(model.foreground.opacity(selected ? 1 : 0.7))
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let agent = surface.workspaceAgent, let status {
            let label = "\(agent.tool.rawValue) · \(status.phase.title)"
            if model.usesGlass {
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: label).fixedSize()
                    if agent.tool == .claude {
                        Text(verbatim: "Claude · \(status.phase.title)").fixedSize().accessibilityLabel(label)
                    }
                    Text(verbatim: status.phase.title).accessibilityLabel(label)
                }
            } else if agent.tool == .claude {
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: label).fixedSize()
                    Text(verbatim: "Claude · \(status.phase.title)").accessibilityLabel(label)
                }
            } else {
                Text(verbatim: label)
            }
        } else if model.usesGlass, entry.location.split == nil,
                  let label = WorkspaceShellLabel.forShell(
                      projectID: project?.id, title: title, directory: directory, terminalTitle: terminalTitle
                  ) {
            Text(verbatim: label.detail(at: entry.location, project: project?.name, duplicates: duplicateShellLabels))
        } else {
            Text(verbatim: entry.location.detail(directory: directory, project: project?.name, title: title))
        }
    }
}
