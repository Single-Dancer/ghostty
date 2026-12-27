import SwiftUI

struct WorkspaceCommandsOutput: View {
    @ObservedObject var run: WorkspaceCommandRun
    let runs: [WorkspaceCommandRun]
    let root: WorkspaceFilesRoot?
    let directory: URL
    @Binding var selected: ObjectIdentifier?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if runs.count == 1 {
                    Label {
                        Text(verbatim: summary(run)).lineLimit(1).truncationMode(.middle)
                    } icon: { Image(systemName: "clock") }
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Recent Runs", selection: Binding(get: { run.id }, set: { selected = $0 })) {
                        ForEach(runs) { item in
                            Text(verbatim: summary(item)).tag(item.id)
                        }
                    }.labelsHidden().lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(run.state.title).font(.callout).fontWeight(.medium).layoutPriority(1)
                if run.state.active && root != run.root {
                    Button("Stop") { run.stop() }.disabled(run.state == .stopping)
                }
            }
            if !usesHeaderPath(run) {
                Text(verbatim: run.root.directory.path).font(.caption).foregroundStyle(.secondary)
                    .truncationMode(.middle).lineLimit(1).help(run.root.directory.path)
            }
            if run.truncated { Text("Showing the last 64 KiB").font(.caption).foregroundStyle(.secondary) }
            if !run.output.isEmpty {
                ScrollView {
                    Text(verbatim: run.output).textSelection(.enabled)
                        .font(.system(.callout, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
        }.padding(12)
    }

    private func usesHeaderPath(_ item: WorkspaceCommandRun) -> Bool {
        if let root { return item.root == root }
        return item.root.directory.path == directory.path
    }

    private func summary(_ item: WorkspaceCommandRun) -> String {
        let time = item.date.formatted(date: .omitted, time: .standard)
        if usesHeaderPath(item) { return "\(item.command.name) · \(time)" }
        return "\(item.command.name) · \(item.root.directory.lastPathComponent) · \(time)"
    }
}
