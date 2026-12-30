import SwiftUI

struct WorkspaceTaskBoard: View {
    let sessions: [WorkspaceOverview.Session]
    let width: CGFloat
    let hidden: Bool
    let open: (Ghostty.SurfaceView) -> Void
    let review: (UUID) -> Void
    @ObservedObject private var acceptance = WorkspaceAcceptanceStore.shared

    var body: some View {
        let grouped = Dictionary(grouping: sessions) { session -> WorkspaceTaskStage in
            guard let agent = session.surface.workspaceAgent else { return .waiting }
            return WorkspaceTaskStage(status: agent.status, decision: acceptance.decision(for: agent))
        }
        let wide = width >= 720
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 12)) : AnyLayout(VStackLayout(spacing: 18))
        ScrollView {
            layout {
                ForEach(WorkspaceTaskStage.allCases, id: \.self) { stage in
                    let items = grouped[stage] ?? []
                    if wide || !items.isEmpty {
                        VStack(alignment: .leading, spacing: 9) {
                            HStack(spacing: 6) {
                                Image(systemName: stage.icon).accessibilityHidden(true)
                                Text(verbatim: stage.title).fontWeight(.semibold)
                                Spacer(minLength: 0)
                                Text("\(items.count)").foregroundStyle(.secondary).monospacedDigit()
                            }
                            .font(.callout)
                            .frame(minHeight: wide ? 32 : nil)
                            Divider()
                            ForEach(items) { session in
                                if let agent = session.surface.workspaceAgent {
                                    card(session, agent: agent, stage: stage)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
            }
            .padding(14)
        }
    }

    private func card(_ session: WorkspaceOverview.Session, agent: WorkspaceAgentSession, stage: WorkspaceTaskStage) -> some View {
        let decision = acceptance.decision(for: agent)
        let title = session.title(hidden: hidden)
        let project = WorkspaceCatalog.shared.projects.first { $0.id == session.surface.workspaceSession.projectID }
        return VStack(alignment: .leading, spacing: 7) {
            Button { open(session.surface) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: title).fontWeight(.semibold).lineLimit(2).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(verbatim: [agent.tool.rawValue, project?.name].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.feedback)
            .help(title)
            .accessibilityLabel(localized("Open \(title)"))
            if stage == .attention || stage == .waiting {
                HStack(spacing: 5) {
                    WorkspaceAgentBadge(status: agent.status)
                    Text(verbatim: decision?.title ?? agent.status.phase.title).font(.callout)
                }
            }
            if !hidden, stage == .review || decision != nil || [.failed, .turnFailed].contains(agent.status.phase) {
                Button(stage == .review ? localized("Review Changes") : localized("View Results")) { review(session.id) }
                    .buttonStyle(.link)
                    .foregroundStyle(.tint)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}
