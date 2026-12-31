import SwiftUI

/// The width belongs to the overlay, excluding the terminal's project sidebar.
struct WorkspaceTaskPanes: View {
    let model: TerminalSidebarModel
    @ObservedObject var page: WorkspaceServicePage
    let projects: [WorkspaceProject]
    let rows: [WorkspaceServiceRow]
    let tasks: [LittleTask]
    let protected: Bool
    let width: CGFloat
    let privacyGeneration: UInt64

    private enum SectionID: Hashable {
        case temporary, ungrouped, services(UUID?)

        init(_ row: WorkspaceServiceRow) {
            self = row.project == nil && row.source != nil ? .ungrouped : .services(row.project?.id)
        }
    }

    @State private var collapsed: Set<SectionID> = []
    @Environment(\.colorScheme) private var scheme

    private var split: Bool { width >= 740 }
    private var listWidth: CGFloat { split ? min(440, max(296, width * 0.36)) : width }
    private var selection: WorkspaceServiceRow? { rows.first { $0.id == page.selected } }
    private var temporary: LittleTask? { tasks.first { $0.id == page.littleSelection } }

    var body: some View {
        let showDetail = temporary != nil || selection != nil
        HStack(spacing: 0) {
            // Keep the scroll view mounted when drilling in, so Back restores its position.
            let covered = !split && showDetail
            list
                .frame(width: listWidth)
                .background(.primary.opacity(split ? (scheme == .dark ? 0.038 : 0.025) : 0))
                .frame(width: covered ? 0 : listWidth)
                .clipped()
                .disabled(covered)
                .allowsHitTesting(!covered)
                .accessibilityHidden(covered)
            if split { Divider() }
            if split || showDetail {
                detail.id(privacyGeneration).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: page.search) { _ in collapsed.removeAll() }
        .onChange(of: page.source) { _ in collapsed.removeAll() }
        .onChange(of: page.filter) { _ in collapsed.removeAll() }
        .onChange(of: page.selected) { _ in
            if let selection { collapsed.remove(SectionID(selection)) }
        }
        .onChange(of: page.littleSelection) { id in
            if id != nil { collapsed.remove(.temporary) }
        }
    }

    @ViewBuilder private var detail: some View {
        if let temporary {
            LittleTaskDetail(row: temporary, page: page, hidden: protected, split: split)
                .id(temporary.id)
        } else if let selection {
            WorkspaceServiceDetail(
                model: model, row: selection, protected: protected,
                width: split ? width - listWidth - 1 : width, split: split
            ).id(selection.id)
        } else {
            Text("Select a task to view details").foregroundStyle(.secondary)
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if !tasks.isEmpty {
                        heading(.temporary, title: localized("Temporary Tasks"), icon: "terminal",
                                count: tasks.count, abnormal: tasks.contains { $0.state.rank == 1 })
                        if !collapsed.contains(.temporary) {
                            ForEach(tasks) { task in
                                LittleTaskRow(row: task, page: page, hidden: protected)
                                    .id(task.id)
                            }
                        }
                    }
                    if page.source == .processes {
                        WorkspaceProcessTree(rows: rows, page: page)
                    } else if page.source != .temporary {
                        ForEach(projects) { project in
                            group(project, members: rows.filter { $0.project?.id == project.id })
                        }
                        group(nil, members: rows.filter { $0.project == nil && $0.source != nil })
                        group(nil, members: rows.filter { $0.project == nil && $0.source == nil })
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 7)
            }
            .onAppear {
                if let id = page.selected { proxy.scrollTo(id) }
                if let id = page.littleSelection { proxy.scrollTo(id) }
            }
            .onChange(of: page.selected) { if let id = $0 { proxy.scrollTo(id) } }
            .onChange(of: page.littleSelection) { if let id = $0 { proxy.scrollTo(id) } }
        }
    }

    @ViewBuilder private func group(_ project: WorkspaceProject?, members: [WorkspaceServiceRow]) -> some View {
        let section = members.first.map(SectionID.init) ?? .services(project?.id)
        if !members.isEmpty || (project != nil && page.source != .ended && page.filter == .all && page.search.isEmpty) {
            HStack(spacing: 0) {
                heading(section, title: project?.name ?? members.first?.groupTitle ?? "",
                        icon: members.first?.groupIcon ?? "folder",
                        count: members.count, abnormal: members.contains { $0.state.abnormal })
                if let project, !protected {
                    Button { model.toolRequest = .init(page: .templates(project)) } label: {
                        Image(systemName: "play.rectangle").frame(width: 28, height: 28)
                    }
                    .foregroundStyle(.secondary).buttonStyle(.feedback).help("Launch Templates")
                    .accessibilityLabel("Launch Templates")
                }
            }
            if !collapsed.contains(section) {
                ForEach(members) { row in
                    WorkspaceServiceTableRow(
                        model: model, row: row, width: listWidth - 16, protected: protected, selected: page.selected == row.id
                    ).id(row.id)
                }
            }
        }
    }

    private func heading(_ section: SectionID, title: String, icon: String, count: Int, abnormal: Bool) -> some View {
        let closed = collapsed.contains(section)
        return Button {
            if closed { collapsed.remove(section) } else { collapsed.insert(section) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: closed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .bold)).frame(width: 12).accessibilityHidden(true)
                Image(systemName: icon).accessibilityHidden(true)
                Text(verbatim: title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Text(verbatim: String(count)).monospacedDigit()
                Spacer(minLength: 0)
                if closed && abnormal {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Abnormal")
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 8).frame(height: 34)
        }
        .buttonStyle(.feedback)
        .accessibilityValue(closed ? localized("Collapsed") : localized("Expanded"))
    }
}

struct WorkspaceTaskBackButton: View {
    let page: WorkspaceServicePage
    let split: Bool

    var body: some View {
        let label = split ? localized("Close") : localized("Back")
        Button {
            page.cancelAccess()
            page.selected = nil
            page.littleSelection = nil
            page.error = nil
        } label: {
            Image(systemName: split ? "xmark" : "chevron.backward").frame(width: 28, height: 28)
        }
        .buttonStyle(.feedback).help(label).accessibilityLabel(label)
        .accessibilityIdentifier("WorkspaceTaskBack")
    }
}
