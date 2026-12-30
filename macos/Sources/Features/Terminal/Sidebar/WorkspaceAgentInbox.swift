import SwiftUI

struct WorkspaceAgentInbox: View {
    let sessions: [WorkspaceOverview.Session]
    let hidden: Bool
    let open: (Ghostty.SurfaceView) -> Void

    private struct Entry: Identifiable {
        let session: WorkspaceOverview.Session
        let notice: WorkspaceAgentActivity.Notice
        var id: UUID { notice.id }
    }

    var unreadCount: Int {
        sessions.reduce(0) { $0 + ($1.surface.workspaceAgent?.activity.unreadCount ?? 0) }
    }

    func markAllRead() {
        for session in sessions { session.surface.workspaceAgent?.markNotificationsRead() }
    }

    var body: some View {
        let pending = sessions.compactMap { session in
            session.surface.workspaceAgent?.activity.pending.map { Entry(session: session, notice: $0) }
        }.sorted { $0.notice.date < $1.notice.date }
        let recent = sessions.flatMap { session in
            (session.surface.workspaceAgent?.activity.recent ?? []).map { Entry(session: session, notice: $0) }
        }.sorted { $0.notice.date > $1.notice.date }
        if pending.isEmpty && recent.isEmpty {
            Text("No notifications").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !pending.isEmpty {
                        Text("Needs Attention").font(.headline).padding(.vertical, 12)
                        ForEach(pending) { row($0) }
                    }
                    if !recent.isEmpty {
                        HStack {
                            Text("Recent").font(.headline)
                            Spacer()
                            Button("Mark All as Read", action: markAllRead)
                                .disabled(!recent.contains { $0.notice.unread })
                        }
                        .padding(.vertical, 12)
                        ForEach(recent) { row($0) }
                    }
                }
                .padding(.horizontal, 14)
            }
        }
    }

    private func row(_ entry: Entry) -> some View {
        let title = entry.session.title(hidden: hidden)
        let notice = entry.notice
        let needsResponse = notice.phase.needsResponse
        let symbol = needsResponse ? "questionmark.bubble" : (notice.failed ? "exclamationmark.triangle" : "checkmark.circle")
        return VStack(spacing: 0) {
            Button {
                if !needsResponse { entry.session.surface.workspaceAgent?.markNotificationsRead(notice.id) }
                open(entry.session.surface)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .foregroundStyle(needsResponse || notice.failed ? Color.orange : .secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                            .fontWeight(notice.unread ? .semibold : .regular)
                        Text(verbatim: notice.title).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if notice.unread && !needsResponse {
                        Image(systemName: "circle.fill").font(.system(size: 7))
                            .foregroundStyle(.tint).accessibilityLabel("Unread")
                    }
                    Text(notice.date, style: .time).font(.caption).foregroundStyle(.secondary)
                        .help(notice.date.formatted())
                    Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.feedback)
            .help(localized("Open \(title)"))
            Divider()
        }
    }
}
