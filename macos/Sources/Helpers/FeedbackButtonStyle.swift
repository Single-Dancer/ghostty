import SwiftUI

/// Feedback for unbordered controls. Native buttons and segmented pickers
/// retain the system's tracking, focus rings and default-action treatment.
struct FeedbackButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 6
    var showsHover = true
    // Glass can change the label's vibrancy. Use a concrete color for the
    // feedback, including the terminal palette on a classic sidebar.
    var color: Color = .primary
    var preservesLabelShape = false

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if preservesLabelShape {
                configuration.label
            } else {
                // A framed symbol otherwise highlights padding that can't be clicked.
                configuration.label.contentShape(Rectangle())
            }
        }
        .modifier(ButtonFeedback(pressed: configuration.isPressed, style: self))
    }
}

extension ButtonStyle where Self == FeedbackButtonStyle {
    static var feedback: Self { Self() }
}

extension View {
    /// Terminal overlays must not take keyboard focus from the surface.
    func feedbackButton(cornerRadius: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) { self }
            .buttonStyle(FeedbackButtonStyle(cornerRadius: cornerRadius, preservesLabelShape: true))
            .focusable(false)
    }
}

/// Each label tracks its own pointer, even when a toolbar supplies the style.
struct ButtonFeedback: ViewModifier {
    let pressed: Bool
    var style = FeedbackButtonStyle()
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .opacity(enabled ? 1 : 0.45)
            .overlay {
                ButtonFeedbackOverlay(pressed: pressed, hovered: hovered, style: style)
            }
            .onHover { inside in
                if style.showsHover { hovered = inside }
            }
    }
}

struct ButtonFeedbackOverlay: View {
    let pressed: Bool
    let hovered: Bool
    let style: FeedbackButtonStyle
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private enum Phase { case idle, hover, down }

    private var state: Phase {
        guard enabled else { return .idle }
        if pressed { return .down }
        return style.showsHover && hovered ? .hover : .idle
    }

    var body: some View {
        let down = state == .down
        let increased = contrast == .increased
        let fill = down ? 0.18 : state == .hover ? 0.075 : 0
        let border = down ? (increased ? 0.7 : 0.22) : (state == .hover && increased ? 0.4 : 0)
        // Move only the background edge. Text, hit targets and selection
        // anchors must remain at their original size throughout a press.
        let shape = RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous)
            .inset(by: down && !reduceMotion ? 1 : 0)
        return shape.fill(style.color.opacity(fill))
            .overlay(shape.strokeBorder(style.color.opacity(border)))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .animation(reduceMotion || down ? nil : .easeOut(duration: state == .hover ? 0.10 : 0.14), value: state)
    }
}
