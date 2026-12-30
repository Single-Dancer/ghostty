import SwiftUI

extension TerminalSidebarTab {
    var agents: [Ghostty.SurfaceView] {
        guard let tree = window?.terminalController?.surfaceTree else { return [] }
        // A finished CLI can still have reviewable changes while its tab exists.
        return tree.filter { $0.workspaceAgent != nil }
    }
}

extension TerminalSidebarModel {
    var returnTarget: Ghostty.SurfaceView? {
        guard let previousSession, previousSession !== focusedSession,
              let window = TerminalController.controller(owning: previousSession)?.window,
              windowTabs.contains(where: { $0.window === window }) else { return nil }
        return previousSession
    }

    func visitAgent(_ surface: Ghostty.SurfaceView, review: WorkspaceReviewRequest? = nil) {
        guard let owner = TerminalController.controller(owning: surface) as? TerminalController,
              let window = owner.window, windowTabs.contains(where: { $0.window === window }) else { return }
        if let current = focusedSession, current !== surface {
            owner.sidebar.previousSession = current
            owner.sidebar.objectWillChange.send()
        }
        selectSession(surface, review: review)
    }

    func returnToSession(_ surface: Ghostty.SurfaceView) {
        previousSession = nil
        objectWillChange.send()
        selectSession(surface)
    }
}

struct WorkspaceAgentShortcuts: View {
    @ObservedObject var model: TerminalSidebarModel
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false

    var body: some View {
        let agents = model.tabs.flatMap(\.agents)
        if !agents.isEmpty {
            WorkspaceAgentLink(model: model, sessions: agents, all: true)
                .contextMenu {
                    ForEach(WorkspaceOverview.Section.allCases.filter { $0.available(hidden: hidden) }, id: \.self) { section in
                        Button(section.title) {
                            model.overviewStart = section
                            model.showsAgentOverview = true
                        }
                    }
                }
                .padding(.horizontal, model.usesGlass && model.contentWidth >= 200 ? 14 : 7)
                .padding(.vertical, 8)
            Divider().padding(.horizontal, model.usesGlass ? 15 : 10)
        }
    }
}

struct WorkspacePendingLink: View {
    let model: TerminalSidebarModel
    @ObservedObject private var center = WorkspacePendingCenter.shared

    var body: some View {
        WorkspaceAgentLink(model: model, sessions: [], pendingCount: center.snapshot.pending.count)
            .padding(.horizontal, model.usesGlass && model.contentWidth >= 200 ? 14 : 7)
    }
}

struct WorkspaceAgentLink: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let model: TerminalSidebarModel
    let sessions: [Ghostty.SurfaceView]
    var all = false
    var compact = false
    var pendingCount: Int?

    private var helpText: String {
        if pendingCount != nil { return localized("Pending") + " · " + localized("All Windows") }
        return all ? localized("Agent sessions in this window") : localized("Go to a split that needs your attention")
    }

    @State private var showList = false
    @State private var hovered = false

    var body: some View {
        let count = pendingCount ?? sessions.count
        let tint = all || count == 0 ? model.foreground : Color.orange
        Button {
            if pendingCount != nil {
                WorkspacePendingCenter.shared.togglePanel()
            } else if all {
                model.overviewStart = .sessions
                model.showsAgentOverview = true
            } else if sessions.count == 1, let only = sessions.first {
                model.visitAgent(only)
            } else {
                showList = true
            }
        } label: {
            if compact {
                Image(systemName: "questionmark.circle.fill")
                    .foregroundStyle(.orange)
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            } else {
                HStack(spacing: model.usesGlass ? 12 : 9) {
                    Image(systemName: all ? "square.grid.2x2" : "bell")
                        .foregroundStyle(tint)
                        .frame(width: 16)
                    if all {
                        Text(localized("All Agents"))
                            .lineLimit(model.usesGlass ? 1 : nil)
                            .minimumScaleFactor(model.usesGlass ? 0.85 : 1)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            Text(pendingPanelText("Pending Across Windows")).fixedSize()
                            Text(localized("Pending")).lineLimit(1).minimumScaleFactor(0.85)
                        }
                    }
                    Spacer(minLength: 0)
                    Text("\(count)")
                        .font(.system(size: model.usesGlass ? 13 : 11, weight: .semibold))
                        .monospacedDigit()
                        .frame(minWidth: 18, minHeight: 18)
                        .foregroundStyle(tint)
                        .background(tint.opacity(model.usesGlass ? 0 : 0.12), in: Capsule())
                }
                .font(.system(size: model.usesGlass ? 14 : 13, weight: .medium))
                .padding(.horizontal, model.usesGlass ? 7 : 8)
                .frame(minHeight: model.usesGlass ? 30 : 28)
                .contentShape(Rectangle())
                .background {
                    if model.usesGlass { GlassSidebarSelection(selected: false, hovered: hovered) }
                }
                .onHover { hovered = $0 }
            }
        }
        .buttonStyle(FeedbackButtonStyle(cornerRadius: 8, showsHover: compact || !model.usesGlass, color: model.foreground))
        .focusable(false)
        .accessibilityLabel(all ? localized("All agents, \(count)") : localized("Pending, \(count)"))
        .help(helpText)
        .popover(isPresented: $showList, arrowEdge: .trailing) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(sessions) { surface in
                        Button {
                            showList = false
                            model.visitAgent(surface)
                        } label: {
                            if let agent = surface.workspaceAgent {
                                WorkspaceAgentListRow(surface: surface, agent: agent)
                            }
                        }
                        .buttonStyle(FeedbackButtonStyle(showsHover: false))
                    }
                }
                .padding(8)
            }
            .frame(width: 268, height: min(CGFloat(sessions.count) * 50 + 12, 362))
            .interfaceLanguage()
        }
    }
}

private struct WorkspaceAgentListRow: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var surface: Ghostty.SurfaceView
    @ObservedObject var agent: WorkspaceAgentSession
    @State private var hovered = false

    var body: some View {
        let project = WorkspaceCatalog.shared.projects.first { $0.id == surface.workspaceSession.projectID }
        HStack {
            WorkspaceAgentBadge(status: agent.status)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: surface.title.isEmpty ? agent.tool.rawValue : surface.title)
                    .font(.system(size: 13, weight: .medium))
                Text(verbatim: "\(project?.name ?? localized("Ungrouped")) · \(agent.tool.rawValue) · \(agent.status.phase.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .background(Color.primary.opacity(hovered ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

struct WorkspaceAgentBadge: View {
    let status: WorkspaceAgentStatus
    var compact = false
    var reservesUnreadSpace = false

    var body: some View {
        HStack(spacing: 4) {
            if status.unread || reservesUnreadSpace {
                Circle().fill(status.unread ? Color.blue : .clear)
                    .frame(width: 6, height: 6)
                    .accessibilityLabel("New Reply")
                    .accessibilityHidden(!status.unread)
            }
            if compact && (status.phase.needsResponse || status.phase == .running) {
                Circle().fill(color).frame(width: 8, height: 8)
                    .accessibilityHidden(true)
            } else if !compact || status.phase != .idle {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
            }
        }
    }

    private var icon: String {
        switch status.phase {
        case .approval, .reply: return "questionmark.circle.fill"
        case .running: return "circle.dotted"
        case .idle: return "circle"
        case .failed, .turnFailed: return "exclamationmark.triangle.fill"
        case .exited: return "stop.circle"
        case .unknown: return "minus"
        }
    }

    private var color: Color {
        switch status.phase {
        case .approval, .reply: return .orange
        case .running: return .green
        case .failed, .turnFailed: return .red
        default: return .secondary
        }
    }
}
