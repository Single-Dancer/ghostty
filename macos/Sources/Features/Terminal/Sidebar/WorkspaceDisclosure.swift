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

/// Disclosure and navigation keep separate actions, but share one highlight
/// across the row. Accessory buttons still track their own square labels.
struct WorkspaceHeader<Primary: View, Actions: View>: View {
    let model: TerminalSidebarModel
    var actionSpacing: CGFloat = 2
    var highlightsPrimary = true
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let actions: (Bool) -> Actions
    @State private var hovered = false
    @State private var headerHovered = false

    var body: some View {
        HStack(spacing: actionSpacing) {
            HStack(spacing: 0, content: primary)
                .buttonStyle(RowButtonStyle())
                // Hover responders can outlive a project update. Capturing the
                // header also retains its row builders and their terminals.
                .onHover { [hovered = $hovered] in hovered.wrappedValue = $0 }
            actions(headerHovered)
        }
        .padding(.trailing, model.usesGlass ? 2 : 0)
        .contentShape(Rectangle())
        .onHover { [headerHovered = $headerHovered] in headerHovered.wrappedValue = $0 }
        .overlayPreferenceValue(RowPressed.self) { pressed in
            ButtonFeedbackOverlay(
                pressed: pressed, hovered: hovered,
                style: FeedbackButtonStyle(cornerRadius: 8, showsHover: highlightsPrimary, color: model.foreground)
            )
        }
    }

    private struct RowButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.preference(key: RowPressed.self, value: configuration.isPressed)
        }
    }

    private struct RowPressed: PreferenceKey {
        static var defaultValue: Bool { false }

        static func reduce(value: inout Bool, nextValue: () -> Bool) {
            value = value || nextValue()
        }
    }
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
        let animation: Animation
    }

    var body: some View {
        let animated = !reduceMotion && click?.target == target && click?.collapsed == collapsed
        Group {
            header {
                if !reduceMotion, let animation = WorkspaceMotion.disclosureSpring(rowCount: rowCount()) {
                    // Queued clicks can still be using the previous header.
                    let previous = click?.collapsed ?? collapsed
                    click = Click(target: target, collapsed: !previous, animation: animation)
                } else {
                    click = nil
                }
                toggle()
            }
            if hasRows {
                WorkspaceDisclosureRows(fraction: collapsed ? 0 : 1, animated: animated, spacing: spacing, rows: rows)
            }
        }
        .animation(animated ? click?.animation : nil, value: click)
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
        let progress = animated ? WorkspaceMotion.disclosureProgress(animatableData, target: fraction) : fraction
        if progress > 0 {
            RevealedHeight(fraction: progress) {
                RowStack(spacing: spacing, rows: rows)
            }
            .clipped()
            .contentShape(Rectangle())
            .opacity(progress)
            .transition(.identity)
        }
    }

    // Keep the row builder outside the per-frame body. A nested disclosure
    // can still change its natural height while its parent is moving.
    private struct RowStack: View {
        let spacing: CGFloat
        let rows: () -> Rows

        var body: some View {
            VStack(alignment: .leading, spacing: spacing, content: rows)
                // Nested groups animate their own clicks, independently of
                // the parent's reveal.
                .transaction { $0.animation = nil }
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
