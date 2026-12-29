import SwiftUI

struct WorkspaceServiceBatchView: View {
    @ObservedObject var batch: WorkspaceServiceBatch
    @ObservedObject var commands: WorkspaceCommandsStore
    let back: () -> Void
    let retry: () -> Void
    @State private var preview: [WorkspaceServiceBatch.Stop]?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: batch.template.name).font(.headline)
            ScrollView {
                if let preview {
                    ForEach(preview) { item in
                        HStack {
                            Text(verbatim: item.name)
                            Spacer()
                            Text(item.reason ?? localized("Stop")).foregroundStyle(.secondary)
                        }.padding(.vertical, 6)
                    }
                } else {
                    ForEach(batch.entries) { entry in
                        HStack {
                            Text(verbatim: entry.name).fontWeight(.medium)
                            Spacer()
                            Text(verbatim: entry.status).foregroundStyle(entry.failure == nil ? Color.secondary : .red)
                            if let run = batch.run(for: entry, in: commands), entry.failure != run.state.title {
                                ServiceRunStatus(run: run).disabled(batch.launching || batch.stopping)
                            }
                        }.padding(.vertical, 6)
                    }
                }
            }
            if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            HStack {
                if let preview {
                    Button("Back") { self.preview = nil }
                    Spacer()
                    Button("Stop This Launch", role: .destructive) {
                        Task {
                            do {
                                try await batch.stop(preview, in: commands)
                            } catch { failure = error.localizedDescription }
                            self.preview = nil
                        }
                    }
                } else {
                    Button("Back", action: back).disabled(batch.launching)
                    Spacer()
                    if batch.launching {
                        Button("Cancel Launch") { batch.cancelled = true }.disabled(batch.cancelled)
                    } else {
                        if batch.canRetry {
                            Button("Retry…", action: retry)
                        }
                        Button("Stop This Launch…") {
                            failure = nil
                            preview = batch.stopPlan(in: commands)
                        }.disabled(batch.stopPlan(in: commands).isEmpty)
                    }
                }
            }.disabled(batch.stopping)
        }
    }
}

private struct ServiceRunStatus: View {
    @ObservedObject var run: WorkspaceCommandRun

    var body: some View {
        Text(run.state.title)
        if run.state.active {
            Button("Stop") { run.stop() }.disabled(run.state == .stopping)
        }
    }
}
