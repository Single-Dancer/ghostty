import SwiftUI

/// Returning to a cached sidebar must reveal its focused row even if the
/// session and tab order are unchanged. Ordinary focus confirmations do not.
struct WorkspaceScrollTarget: Equatable {
    let id: UUID
    let tabs: [ObjectIdentifier]
    var projectID: UUID?
    var groupID: UUID?
    var reactivation: UInt64 = 0
}

/// The catalog is shared, but only the window receiving the click should
/// animate. Other windows may have many more rows in the same project.
struct WorkspaceDisclosure<Header: View, Rows: View>: View {
    let target: WorkspaceScrollTarget?
    let collapsed: Bool
    let spacing: CGFloat
    let hasRows: Bool
    let rowCount: () -> Int
    let toggle: () -> Void
    @ViewBuilder let header: (@escaping () -> Void) -> Header
    @ViewBuilder let rows: () -> Rows
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var click: Click?

    private struct Click: Equatable {
        let target: WorkspaceScrollTarget?
        let collapsed: Bool
    }

    var body: some View {
        let animated = !reduceMotion && click == Click(target: target, collapsed: collapsed)
        Group {
            header {
                // Twenty session rows already span about 840 pt. Repeated
                // layout of longer lists can stall input.
                click = !reduceMotion && rowCount() <= 20 ? Click(target: target, collapsed: !collapsed) : nil
                toggle()
            }
            if hasRows {
                WorkspaceDisclosureRows(fraction: collapsed ? 0 : 1, animated: animated, spacing: spacing, rows: rows)
            }
        }
        .animation(animated ? .easeOut(duration: 0.17) : nil, value: click)
        .onChange(of: click != nil && !animated) { invalidated in
            // Returning to the previous split must not resume a cancelled reveal.
            if invalidated { click = nil }
        }
    }
}

/// Moving a stack using SwiftUI's implicit position animation can cause a
/// button to miss a click between its displayed and final positions. Reveal
/// the stack at its natural row heights and lay out its neighbours in sync.
private struct WorkspaceDisclosureRows<Rows: View>: View, Animatable {
    let fraction: CGFloat
    let animated: Bool
    var presentation: CGFloat?
    let spacing: CGFloat
    @ViewBuilder let rows: () -> Rows

    var animatableData: CGFloat {
        get { presentation ?? fraction }
        set { presentation = newValue }
    }

    var body: some View {
        // Navigation must see the final height in the same layout pass as
        // scrollTo. A later scroll could override a subsequent user gesture.
        let progress = animated ? animatableData : fraction
        if progress > 0 {
            RevealedHeight(fraction: progress) {
                VStack(alignment: .leading, spacing: spacing, content: rows)
            }
            .clipped()
            .contentShape(Rectangle())
            .opacity(progress)
            .transition(.identity)
        }
    }

    private struct RevealedHeight: Layout {
        let fraction: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let stack = subviews.first else { return .zero }
            let size = stack.sizeThatFits(.init(width: proposal.width, height: nil))
            return CGSize(width: size.width, height: size.height * fraction)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: .init(width: bounds.width, height: nil))
        }
    }
}
