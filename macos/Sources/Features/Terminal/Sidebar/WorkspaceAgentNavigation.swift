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
            WorkspaceAgentLink(model: model, sessions: agents)
                .contextMenu {
                    ForEach(WorkspaceOverview.Section.allCases.filter { $0.available(hidden: hidden) }, id: \.self) { section in
                        Button(section.title) {
                            model.overviewStart = section
                            model.showsAgentOverview = true
                        }
                    }
                }
                .padding(.horizontal, model.workspaceRowInset)
                .padding(.vertical, 8)
            Divider().padding(.horizontal, model.usesGlass ? 15 : 10)
        }
    }
}

struct WorkspacePendingButton: View {
    @ObservedObject private var center = WorkspacePendingCenter.shared

    var body: some View {
        WorkspacePendingBell(count: center.snapshot.pending.count, action: center.togglePanel)
    }
}

struct WorkspacePendingBell: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let count: Int
    let action: () -> Void

    var badgeText: String? {
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : String(count)
    }

    var body: some View {
        Button(action: action) { icon }
            .accessibilityLabel(localized("Pending, \(count)"))
            .help(pendingPanelText("Pending Across Windows"))
    }

    private var icon: some View {
        Image(systemName: "bell")
            .offset(x: count > 0 ? -3 : 0, y: count > 0 ? 2 : 0)
            .workspaceIconFrame()
            .overlay(alignment: .topTrailing) {
                if let badgeText {
                    Text(verbatim: badgeText)
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 2)
                        .frame(minWidth: 12, minHeight: 12)
                        .background(.orange, in: Capsule())
                        .allowsHitTesting(false)
                }
            }
    }
}

struct WorkspaceAgentLink: View {
    @Environment(\.workspaceMetrics) private var metrics
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let model: TerminalSidebarModel
    let sessions: [Ghostty.SurfaceView]
    var compact = false

    private var helpText: String {
        compact ? localized("Go to a split that needs your attention") : localized("Agent sessions in this window")
    }

    @State private var showList = false
    @State private var hovered = false

    var body: some View {
        let count = sessions.count
        Button {
            if !compact {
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
                    .workspaceIconFrame()
            } else {
                WorkspaceRowLabel(glass: model.usesGlass, icon: Image(systemName: "square.grid.2x2").foregroundStyle(model.foreground)) {
                    Text(localized("All Agents"))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 0)
                    Text("\(count)")
                        .font(.system(size: metrics.labelSize - 1, weight: .semibold))
                        .monospacedDigit()
                        .frame(minWidth: 18, minHeight: 18)
                        .foregroundStyle(model.foreground)
                        .background(model.foreground.opacity(model.usesGlass ? 0 : 0.12), in: Capsule())
                }
                .background {
                    if model.usesGlass { GlassSidebarSelection(selected: false, hovered: hovered) }
                }
                .onHover { hovered = $0 }
            }
        }
        .buttonStyle(FeedbackButtonStyle(cornerRadius: 8, showsHover: compact || !model.usesGlass, color: model.foreground))
        .focusable(false)
        .accessibilityLabel(compact ? localized("Pending, \(count)") : localized("All agents, \(count)"))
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
