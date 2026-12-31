import SwiftUI

struct WorkspaceSnapshotPaneRow: View {
    let snapshot: WorkspaceSnapshot
    let pane: WorkspaceSnapshot.Pane
    @Binding var resuming: Set<UUID>
    @ObservedObject private var registry = WorkspaceConversationRegistry.shared

    var body: some View {
        let project = snapshot.projects.first { $0.id == pane.session.projectID }
        let group = project?.groups.first { $0.id == pane.session.groupID }
        let title = [project?.name, group?.name, pane.title].compactMap { $0 }.joined(separator: " › ")
        VStack(alignment: .leading, spacing: 5) {
            if !title.isEmpty { Text(verbatim: title).fontWeight(.medium).help(title) }
            Label {
                Text(verbatim: pane.directory.path).truncationMode(.head)
            } icon: { Image(systemName: "folder") }
            .help(pane.directory.path)
            if let repository = snapshot.repositories[pane.directory.path] {
                Label(repository.head, systemImage: "arrow.triangle.branch")
                    .foregroundStyle(.secondary).help(repository.head)
            }
            if pane.persistent != nil { Label("Persistent Shell", systemImage: "link") }
            if let agent = pane.agent { conversation(agent) }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func conversation(_ agent: WorkspaceSnapshot.Agent) -> some View {
        let selected = Binding(
            get: { resuming.contains(pane.id) },
            set: { enabled in
                if enabled { resuming.insert(pane.id) } else { resuming.remove(pane.id) }
            }
        )
        return HStack {
            Text(verbatim: agent.tool.rawValue)
            if let id = agent.sessionID, agent.projectID != nil {
                Text(verbatim: String(id.uuidString.suffix(8))).monospaced().help(id.uuidString)
                Spacer(minLength: 0)
                if registry.surface(for: agent.tool, sessionID: id) != nil {
                    Text("In Use").foregroundStyle(.secondary)
                        .onAppear { resuming.remove(pane.id) }
                } else {
                    Toggle("Resume", isOn: selected).fixedSize()
                }
            } else {
                Text("No saved conversation").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }
}
