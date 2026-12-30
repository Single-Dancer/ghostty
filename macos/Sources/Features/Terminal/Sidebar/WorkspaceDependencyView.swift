import SwiftUI

struct WorkspaceDependencyPicker: View {
    @Binding var draft: WorkspaceTaskDraft
    let drafts: [WorkspaceTaskDraft]

    static func names(for ids: Set<UUID>, in drafts: [WorkspaceTaskDraft]) -> String {
        drafts.enumerated().compactMap { index, task in
            ids.contains(task.id) ? "#\(index + 1) \(task.displayName(at: index))" : nil
        }.joined(separator: ", ")
    }

    var body: some View {
        let excluded = WorkspaceDependencyGraph.excluded(for: draft.id, in: drafts)
        let selected = Self.names(for: draft.prerequisites, in: drafts)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Menu("Prerequisites") {
                ForEach(drafts.indices, id: \.self) { index in
                    let option = drafts[index]
                    if option.id != draft.id {
                        Toggle(isOn: binding(for: option.id)) {
                            Text(verbatim: "#\(index + 1) \(option.displayName(at: index))")
                        }
                        .disabled(excluded.contains(option.id))
                    }
                }
            }
            .controlSize(.small)
            .fixedSize()
            Text(selected.isEmpty ? localized("Start immediately") : selected)
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle).help(selected)
        }
    }

    private func binding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { draft.prerequisites.contains(id) },
            set: { selected in
                if selected {
                    draft.prerequisites.insert(id)
                } else {
                    draft.prerequisites.remove(id)
                }
            }
        )
    }
}

struct WorkspaceDependencyView: View {
    @ObservedObject var model: TerminalSidebarModel
    let projectID: UUID?
    let hidden: Bool
    @ObservedObject private var queue = WorkspaceDependencyQueue.shared
    @ObservedObject private var decisions = WorkspaceAcceptanceStore.shared
    @State private var showing = false

    var body: some View {
        let visible = model.dependencySessionIDs
        let batches = queue.batches.filter {
            (projectID == nil || $0.pending.project.id == projectID) && $0.belongs(to: visible)
        }
        if !batches.isEmpty {
            let count = batches.reduce(0) { $0 + $1.pending.recipients.count }
            let status = summary(batches, in: visible)
            Button { showing.toggle() } label: {
                HStack(spacing: 6) {
                    Label("Queued Tasks (\(count))", systemImage: "clock")
                    Spacer(minLength: 2)
                    Text(verbatim: status).foregroundStyle(.secondary).lineLimit(1).help(status)
                    Image(systemName: "chevron.down").font(.caption)
                }
                .font(.callout)
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.feedback)
            .popover(isPresented: $showing) {
                details(batches, in: visible).interfaceLanguage()
            }
            Divider()
        }
    }

    private func summary(_ batches: [WorkspaceDependencyBatch], in visible: Set<UUID>) -> String {
        var ready = 0
        for batch in batches {
            let states = batch.states(in: visible, decisions: decisions)
            if batch.failure != nil || batch.pending.recipients.contains(where: { task in
                task.prerequisites.contains { states[$0] == .blocked }
            }) {
                return localized("Needs Attention")
            }
            ready += batch.ready(states).recipients.count
        }
        return ready > 0 ? localized("Ready (\(ready))") : localized("Waiting")
    }

    private func details(_ batches: [WorkspaceDependencyBatch], in visible: Set<UUID>) -> some View {
        let size = model.current.window?.contentView?.bounds.size ?? CGSize(width: 440, height: 420)
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Accept all prerequisites in Task Results, then close the overview. Failed tasks need another turn or reassignment in the same directory.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(batches) { batch in
                    let states = batch.states(in: visible, decisions: decisions)
                    Divider()
                    HStack {
                        Text(verbatim: batch.pending.project.name).font(.headline)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button("Cancel Queued Tasks", role: .destructive) {
                            if batches.count == 1 { showing = false }
                            queue.cancel(batch)
                        }
                        .controlSize(.small)
                    }
                    if let failure = batch.failure, !hidden {
                        Text(verbatim: failure).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        Button("Retry Launch") {
                            showing = false
                            model.showsAgentOverview = false
                        }
                        .disabled(batch.processing || batch.ready(states).recipients.isEmpty)
                        .controlSize(.small)
                    }
                    ForEach(batch.pending.recipients) { task in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: task.name).fontWeight(.medium)
                            ForEach(batch.tasks.filter { task.prerequisites.contains($0.id) }) { input in
                                let state = states[input.id] ?? .blocked
                                HStack(alignment: .firstTextBaseline) {
                                    Image(systemName: state == .accepted ? "checkmark.circle" : "clock")
                                    Text(verbatim: input.name)
                                    Spacer(minLength: 4)
                                    Text(verbatim: state.title).foregroundStyle(state == .blocked ? Color.orange : .secondary)
                                }
                                .font(.callout)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
        .frame(width: min(380, max(265, size.width - 54)), height: min(316, max(160, size.height - 120)))
    }
}
