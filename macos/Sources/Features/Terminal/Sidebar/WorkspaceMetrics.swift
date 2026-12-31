import SwiftUI

/// The sidebar preference changes text and row spacing together. Independent
/// actions keep a square target even at the smallest sidebar setting.
struct WorkspaceMetrics {
    let size: SidebarRowSize

    static let buttonSide: CGFloat = 28

    var rowHeight: CGFloat {
        switch size {
        case .small: return 28
        case .large: return 34
        default: return 30
        }
    }

    var labelSize: CGFloat {
        switch size {
        case .small: return 13
        case .large: return 16
        default: return 14
        }
    }

    /// The session list uses this same height to position a row during a swap.
    var sessionHeight: CGFloat {
        switch size {
        case .small: return 40
        case .large: return 48
        default: return 42
        }
    }
}

extension EnvironmentValues {
    var workspaceMetrics: WorkspaceMetrics { WorkspaceMetrics(size: sidebarRowSize) }
}

extension View {
    func workspaceIconFrame() -> some View {
        frame(width: WorkspaceMetrics.buttonSide, height: WorkspaceMetrics.buttonSide)
            .contentShape(Rectangle())
    }
}

/// Use one icon column for navigation even when a symbol has a wide badge.
struct WorkspaceRowLabel<Icon: View, Content: View>: View {
    @Environment(\.workspaceMetrics) private var metrics
    let glass: Bool
    let icon: Icon
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: glass ? 12 : 9) {
            icon.frame(width: 16).accessibilityHidden(true)
            content()
        }
        .font(.system(size: metrics.labelSize, weight: .medium))
        .padding(.horizontal, glass ? 7 : 8)
        .frame(maxWidth: .infinity, minHeight: metrics.rowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }
}
