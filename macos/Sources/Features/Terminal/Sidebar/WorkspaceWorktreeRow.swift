import SwiftUI

struct WorkspaceWorktreeRow: View {
    let entry: WorkspaceWorktreeEntry
    let operations: WorkspaceGitOperations
    let remove: (GitLocalBranch, WorkspaceCheckoutIdentity) -> Void
    @State private var status: WorkspaceWorktreeEntry.Status?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(verbatim: entry.branch?.id ?? URL(fileURLWithPath: entry.path).lastPathComponent)
                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let branch = entry.branch, let identity = status?.removable {
                    Button("Remove…", role: .destructive) { remove(branch, identity) }
                        .controlSize(.small)
                }
            }
            Text(verbatim: entry.path).font(.caption.monospaced()).lineLimit(1)
                .truncationMode(.middle).help(entry.path).textSelection(.enabled)
            if let status {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if status.merged {
                        Label("Merged", systemImage: "checkmark.circle").fixedSize().foregroundStyle(.green)
                    }
                    Text(verbatim: status.label).fixedSize(horizontal: false, vertical: true)
                }.font(.callout).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, 10)
        .task {
            let result = await operations.inspect(entry)
            if !Task.isCancelled { status = result }
        }
    }
}
