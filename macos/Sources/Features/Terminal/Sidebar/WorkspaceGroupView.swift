import SwiftUI

struct WorkspaceGroupHeader: View {
    @Environment(\.workspaceMetrics) private var metrics
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject private var center = WorkspacePendingCenter.shared
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    let group: WorkspaceTaskGroup
    let section: WorkspaceSection
    let toggle: () -> Void

    var body: some View {
        let selected = section.sessions.contains { $0 === model.focusedSession }
        let instances = Set(section.sessions.compactMap { $0.workspaceAgent?.instanceID })
        let pending = center.snapshot.pending.filter { instances.contains($0.id) }.count
        WorkspaceHeader(model: model) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: metrics.labelSize - 4, weight: .semibold))
                        .rotationEffect(.degrees(group.isCollapsed ? 0 : 90))
                        .frame(width: 14)
                    Image(systemName: "square.stack")
                        .foregroundStyle(selected ? Color.accentColor : model.foreground.opacity(0.7))
                    Text(verbatim: group.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if group.isCollapsed && pending > 0 {
                        Label("\(pending)", systemImage: "bell.fill")
                            .font(.caption).foregroundStyle(.orange)
                            .accessibilityLabel(localized("Pending sessions: \(pending)"))
                    } else {
                        Text("\(section.entries.count)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: metrics.labelSize - 1, weight: .medium))
                .padding(.leading, 3)
                .frame(minHeight: metrics.rowHeight)
                .contentShape(Rectangle())
            }
            .accessibilityHint(group.isCollapsed ? localized("Expand Task Group") : localized("Collapse Task Group"))
        } actions: { _ in
            Button(action: newSession) {
                Image(systemName: "plus")
                    .font(.system(size: metrics.labelSize - 1, weight: .medium))
                    .workspaceIconFrame()
            }
            .accessibilityLabel(localized("New session in \(group.name)"))
            .help("New Session in Task Group")
        }
        .padding(.leading, 19)
        .contextMenu {
            Button("New Session…", action: newSession)
            Button("New Shell") { model.openSession(in: project, groupID: group.id) }
            Button("Edit Task Group…") {
                model.groupRequest = .init(project: project, group: group, selected: Set(section.entries.map(\.id)))
            }
            Divider()
            Button("Dissolve Task Group") { model.dissolveGroup(group, in: project) }
        }
    }

    private func newSession() {
        model.newSessionRequest = .init(project: project, groupID: group.id)
    }
}

struct WorkspaceGroupEditor: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel
    let request: WorkspaceGroupRequest
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selected: Set<UUID>
    @State private var failure: Error?

    init(model: TerminalSidebarModel, request: WorkspaceGroupRequest) {
        self.model = model
        self.request = request
        _name = State(initialValue: request.group?.name ?? "")
        _selected = State(initialValue: request.selected)
    }

    var body: some View {
        let section = model.workspaceSections(in: catalog).first { $0.id == request.project.id }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(request.group == nil ? localized("New Task Group") : localized("Edit Task Group")).font(.title2.weight(.semibold))
                Label(request.project.name, systemImage: "folder").lineLimit(1).foregroundStyle(.secondary)
            }
            TextField("Task Group Name", text: $name)
            if let section, !section.entries.isEmpty {
                Text("Sessions in This Window").font(.callout).foregroundStyle(.secondary)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Self.rows(in: section, editing: request.group?.id)) { row in
                            sessionRow(row)
                        }
                    }
                }
                .frame(height: min(CGFloat(section.entries.count) * 34, 238))
            }
            if let failure { Text(verbatim: failure.localizedDescription).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.group == nil ? localized("Create Task Group") : localized("Save"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || section == nil)
            }
        }
        .buttonStyle(.automatic)
        .padding(22)
        .frame(width: 400)
    }

    struct Row: Identifiable {
        let id: UUID
        let title: String
        let position: String?
        let otherGroup: String?
        let tool: String

        var accessibilityLabel: String {
            [title, position, otherGroup, tool].compactMap { $0 }.joined(separator: localized(", "))
        }
    }

    static func rows(in section: WorkspaceSection, editing groupID: UUID?) -> [Row] {
        let titles = section.entries.map { $0.surface.title.isEmpty ? localized("Terminal") : $0.surface.title }
        let counts = Dictionary(titles.map { ($0, 1) }, uniquingKeysWith: +)
        return zip(section.entries, titles).map { entry, title in
            let group = section.project?.group(entry.surface.workspaceSession.groupID)
            let position = counts[title] == 1 ? nil : entry.location.detail(directory: nil, project: nil, title: title)
            return Row(
                id: entry.id, title: title, position: position,
                otherGroup: group?.id == groupID ? nil : group?.name,
                tool: entry.surface.workspaceAgent?.tool.rawValue ?? "Shell"
            )
        }
    }

    private func sessionRow(_ row: Row) -> some View {
        let checked = Binding(get: { selected.contains(row.id) }, set: { value in
            if value { selected.insert(row.id) } else { selected.remove(row.id) }
        })
        return Toggle(isOn: checked) {
            HStack(spacing: 8) {
                Text(verbatim: row.title)
                if let position = row.position {
                    Text(verbatim: position).font(.caption).fixedSize().foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let other = row.otherGroup { Text(verbatim: other).foregroundStyle(.secondary) }
                Text(verbatim: row.tool).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel(Text(verbatim: row.accessibilityLabel))
        .frame(height: 34)
    }

    private func save() {
        do {
            try model.saveGroup(request, name: name, selected: selected)
            dismiss()
        } catch {
            failure = error
        }
    }
}
