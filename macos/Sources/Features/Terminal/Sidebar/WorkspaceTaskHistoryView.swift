import SwiftUI

struct WorkspaceTaskHistoryView: View {
    @ObservedObject private var history = WorkspaceTaskHistory.shared
    @State private var query = ""
    @State private var archived = false
    @State private var expanded: UUID?
    var filter: String?

    var body: some View {
        let records = history.records.filter { $0.archived == archived && $0.matches(filter ?? query) }
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { controls }
                VStack { controls }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if let failure = history.failure {
                Text(verbatim: failure).foregroundStyle(.red).padding()
            }
            if records.isEmpty {
                Text("No matching tasks").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(records) { task in
                            row(task)
                            Divider()
                        }
                    }.padding(.horizontal, 14)
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        Picker("Task History", selection: $archived) {
            Text("Recent Tasks").tag(false)
            Text("Archived").tag(true)
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
        if filter == nil {
            TextField("Search tasks, branches or files", text: $query)
                .textFieldStyle(.roundedBorder).frame(minWidth: 132, maxWidth: 270)
        }
    }

    private func row(_ task: WorkspaceTaskRecord) -> some View {
        let selected = expanded == task.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { expanded = selected ? nil : task.id } label: {
                    HStack(spacing: 8) {
                        Image(systemName: selected ? "chevron.down" : "chevron.right").frame(width: 12)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: task.title).fontWeight(.medium).lineLimit(selected ? nil : 1)
                            Text(verbatim: "\(task.project) · \(task.tool.rawValue) · \(task.updated.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }.lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text(verbatim: task.decision?.title ?? task.phase.title).font(.callout)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.feedback)
                let label = archived ? localized("Unarchive") : localized("Archive")
                Button { history.archive(task.id, archived: !archived) } label: {
                    Label(label, systemImage: archived ? "tray.and.arrow.up" : "archivebox").labelStyle(.iconOnly)
                }.help(label).disabled(history.failure != nil)
            }
            if selected { details(task).padding(.leading, 20) }
        }.padding(.vertical, 10)
    }

    private func delta(_ title: String, _ changes: WorkspaceTaskRecord.Changes.Delta) -> some View {
        Text("\(title) · \(changes.count) files · +\(changes.added) −\(changes.removed)")
    }

    private func details(_ task: WorkspaceTaskRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if task.decision != nil { Text("Last recorded status · \(task.phase.title)") }
            if let changes = task.changes {
                Label {
                    Text(verbatim: [changes.branch, changes.head].compactMap { $0 }.joined(separator: " · "))
                } icon: { Image(systemName: "arrow.triangle.branch") }
                if let committed = changes.committed {
                    delta(localized("Committed since session start"), committed)
                }
                delta(localized("Working Tree"), changes.working)
                if changes.untracked > 0 { Text("\(changes.untracked) untracked files") }
                if !changes.paths.isEmpty {
                    Text(verbatim: changes.paths.joined(separator: "\n")).font(.caption.monospaced())
                    if changes.count > changes.paths.count {
                        Text("Showing the first \(changes.paths.count) files").foregroundStyle(.secondary)
                    }
                }
            } else if task.changesUnavailable == true {
                Text("Could not capture task changes").foregroundStyle(.secondary)
            } else {
                Text("No recorded changes").foregroundStyle(.secondary)
            }
            if let test = task.test {
                Label {
                    Text(verbatim: [test.name, test.status, test.commit.map { String($0.prefix(10)) }]
                        .compactMap { $0 }.joined(separator: " · "))
                } icon: { Image(systemName: "testtube.2") }
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}
