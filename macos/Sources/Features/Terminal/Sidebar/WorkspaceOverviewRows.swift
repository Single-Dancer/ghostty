import SwiftUI

struct WorkspaceOverviewTile: View {
    let session: WorkspaceOverview.Session
    @ObservedObject var agent: WorkspaceAgentSession
    let hidden: Bool
    @State private var hovered = false

    var body: some View {
        let pending = agent.status.phase.needsResponse
        VStack(alignment: .leading, spacing: 10) {
            WorkspaceOverviewHeading(session: session, agent: agent, hidden: hidden)
            Rectangle().fill(pending ? Color.orange : Color.primary.opacity(0.12)).frame(height: 1)
            if !hidden {
                WorkspaceTerminalPreview(surface: session.surface)
            }
            Spacer(minLength: 0)
            if pending {
                Label("Review", systemImage: "arrow.up.right")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(hovered ? 0.06 : 0))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

struct WorkspaceOverviewList: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let sessions: [WorkspaceOverview.Session]
    let hidden: Bool
    let open: (Ghostty.SurfaceView) -> Void
    @State private var selection: UUID?
    @State private var preview: UUID?
    @FocusState private var focused: Bool

    var body: some View {
        List(selection: $selection) {
            ForEach(sessions) { session in
                VStack(alignment: .leading) {
                    HStack(spacing: 14) {
                        if let agent = session.surface.workspaceAgent {
                            WorkspaceOverviewHeading(session: session, agent: agent, hidden: hidden)
                        }
                        Button { open(session.surface) } label: {
                            Image(systemName: "arrow.up.right").frame(width: 22, height: 26)
                        }
                        .buttonStyle(.feedback)
                        .accessibilityLabel(localized("Open \(session.title(hidden: hidden))"))
                    }
                    if !hidden, preview == session.id {
                        WorkspaceTerminalPreview(surface: session.surface).frame(maxHeight: 142)
                    }
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
                .tag(session.id)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .focused($focused)
        .onChange(of: selection) { _ in preview = nil }
        .onChange(of: hidden) { _ in preview = nil }
        if let selected = sessions.first(where: { $0.id == selection }) {
            Divider()
            HStack {
                if !hidden {
                    Button { preview = preview == selection ? nil : selection } label: {
                        StableButtonTitle(title: localized("Preview"), alternate: localized("Hide Preview"), showAlternate: preview == selection)
                    }
                    .keyboardShortcut(focused ? KeyboardShortcut(.space, modifiers: []) : nil)
                }
                Spacer()
                Button("Open Session") { open(selected.surface) }
                    .keyboardShortcut(focused ? .defaultAction : nil)
            }
            .padding(.horizontal, 14).frame(height: 44)
        }
    }
}

private struct WorkspaceOverviewHeading: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let session: WorkspaceOverview.Session
    @ObservedObject var agent: WorkspaceAgentSession
    let hidden: Bool
    @State private var title: String?

    var body: some View {
        let project = WorkspaceCatalog.shared.projects.first { $0.id == session.surface.workspaceSession.projectID }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                origin(project)
                Text("/").foregroundStyle(.tertiary)
                titleAndStatus
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) { origin(project) }
                HStack(spacing: 8) { titleAndStatus }
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .onReceive(session.surface.$title) { title = $0 }
    }

    @ViewBuilder
    private func origin(_ project: WorkspaceProject?) -> some View {
        Text(verbatim: agent.tool.rawValue)
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
        Text(verbatim: project?.name ?? localized("Ungrouped")).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var titleAndStatus: some View {
        Text(verbatim: session.title(hidden: hidden, liveTitle: title)).fontWeight(.semibold)
        Spacer(minLength: 2)
        let unread = agent.status.unread && agent.status.phase == .idle
        WorkspaceAgentBadge(status: agent.status).accessibilityHidden(unread)
        Text(verbatim: unread ? localized("New Reply") : agent.status.phase.title)
            .foregroundStyle(unread ? Color.blue : agent.status.phase.needsResponse ? .orange : .secondary)
            .font(.callout)
    }
}

private struct WorkspaceTerminalPreview: View {
    let surface: Ghostty.SurfaceView

    var body: some View {
        // Only visible tiles read the existing viewport. No resize, second
        // terminal, key forwarding or persisted copy of the output.
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let output = WorkspaceOverview.preview(hidden: false) { surface.cachedVisibleContents.get() }
            Text(verbatim: output)
                .font(.system(size: 12, design: .monospaced))
                .lineSpacing(3)
                .lineLimit(8)
                .truncationMode(.head)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}
