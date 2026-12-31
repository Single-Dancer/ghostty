import Combine
import SwiftUI

struct WorkspaceCanvasTerminal: View {
    let surface: Ghostty.SurfaceView
    let size: CGSize
    let hidden: Bool
    var live = false

    var body: some View {
        let session = surface.workspaceSession
        let project = WorkspaceCatalog.shared.projects.first { $0.id == session.projectID }
        let group = project?.group(session.groupID)
        let path = [project?.name ?? localized("Ungrouped"), group?.name].compactMap { $0 }.joined(separator: "  /  ")
        let minimum = WorkspaceCanvasInline.minimumCardSize
        let detailed = size.width >= minimum.width && size.height >= minimum.height
        CanvasPreview { _ in
            let locked = hidden || WorkspaceServices.shared.hidden || WorkspacePendingCenter.protectsOutput(surface)
            let agent = surface.workspaceAgent
            let name = locked ? surface.titleOverride ?? "" : surface.title
            let title = name.isEmpty || name == "👻" ? agent?.tool.rawValue ?? "Shell" : name
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: locked ? "lock" : agent == nil ? "terminal" : "sparkles")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title).font(.system(size: 13, weight: .semibold))
                        if size.height >= 50 { Text(verbatim: path).font(.caption).foregroundStyle(.secondary) }
                    }
                    .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let agent { WorkspaceCanvasStatus(agent: agent, compact: size.width < 190) }
                }
                .padding(.horizontal, size.width < 130 ? 6 : 12)
                .frame(height: min(52, size.height))
                .background(Color.primary.opacity(0.045))
                if detailed && !live {
                    Divider()
                    if locked {
                        Label("Terminal output is hidden.", systemImage: "eye.slash").foregroundStyle(.secondary).padding(12)
                    } else {
                        let output = surface.cachedVisibleContents.get().trimmingCharacters(in: .newlines)
                        let lines = max(1, Int((size.height - 76) / 18))
                        let excerpt = output.suffix(8192).split(separator: "\n", omittingEmptySubsequences: false)
                            .suffix(lines).joined(separator: "\n")
                        Text(verbatim: excerpt)
                            .font(.system(size: 12, design: .monospaced))
                            .lineSpacing(3)
                            .lineLimit(lines)
                            .truncationMode(.head)
                            .padding(12)
                    }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }
}

private struct WorkspaceCanvasStatus: View {
    @ObservedObject var agent: WorkspaceAgentSession
    let compact: Bool

    var body: some View {
        HStack(spacing: 4) {
            WorkspaceAgentBadge(status: agent.status)
            if !compact {
                Text(verbatim: agent.status.phase.title)
                    .font(.caption).lineLimit(1)
                    .foregroundStyle(agent.status.phase.needsResponse ? Color.orange : .secondary)
            }
        }
        .fixedSize()
        .accessibilityLabel(agent.status.phase.title)
    }
}

// Per-card TimelineViews caused periodic long updates when panning a dense
// canvas. Share one clock while any preview is mounted, and keep its ticks
// local to the preview so the board and its layout stay unchanged.
@MainActor private let previewClock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

private struct CanvasPreview<Content: View>: View {
    @ViewBuilder let content: (Date) -> Content
    @State private var tick = Date()

    var body: some View {
        content(tick)
            .onReceive(previewClock) { tick = $0 }
    }
}
