import SwiftUI

struct WorkspaceAgentUsageView: View {
    let sessions: [WorkspaceOverview.Session]
    let open: (Ghostty.SurfaceView) -> Void
    @AppStorage(WorkspaceUsageSample.claudeStatusKey) private var claudeStatusLine = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(sessions) { session in
                    if let agent = session.surface.workspaceAgent {
                        WorkspaceUsageRow(agent: agent, session: session, open: open)
                        Divider()
                    }
                }
                Text("Task time includes waiting for a reply. Missing values mean the CLI has not reported usage.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Show usage in new Claude Code sessions", isOn: $claudeStatusLine)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Uses Ghostty’s status line instead of your custom one in those sessions. Costs are estimates from Claude Code.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
        }
    }
}

private struct WorkspaceUsageRow: View {
    @ObservedObject var agent: WorkspaceAgentSession
    let session: WorkspaceOverview.Session
    let open: (Ghostty.SurfaceView) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button { open(session.surface) } label: {
                HStack {
                    Text(verbatim: session.title(hidden: false)).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: agent.tool.rawValue).foregroundStyle(.secondary).font(.caption)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.feedback)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 28) { metrics }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { metrics }
            }
        }
    }

    @ViewBuilder
    private var metrics: some View {
        let active = agent.status.phase == .running || agent.status.phase.needsResponse
        TimelineView(.animation(minimumInterval: 1, paused: !active)) { _ in
            let seconds = agent.activity.duration(at: ProcessInfo.processInfo.systemUptime)
            let duration = Duration.seconds(seconds).formatted(.time(pattern: .hourMinuteSecond))
            metric(localized("Task Time"), agent.activity.hasStarted ? duration : "—")
        }
        metric(agent.tool == .claude ? localized("Context Tokens") : localized("Reported Tokens"),
               agent.usage.tokens?.formatted() ?? "—")
        if agent.tool == .claude {
            metric(localized("Est. Session Cost"),
                   agent.usage.costUSD?.formatted(.currency(code: "USD").precision(.fractionLength(2...5))) ?? "—")
        }
    }

    private func metric(_ name: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: name).foregroundStyle(.secondary)
            Text(verbatim: value).monospacedDigit()
        }
        .font(.callout)
    }
}
