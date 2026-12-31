import SwiftUI

/// Keep the field and its first responder alive when the user switches themes.
struct TerminalPanelGlass: ViewModifier {
    let enabled: Bool
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
#if compiler(>=6.2)
        if #available(macOS 27.0, *) {
            content.glassEffect(enabled ? .regular : .identity, in: .rect(cornerRadius: cornerRadius))
        } else {
            content
        }
#else
        content
#endif
    }
}

extension View {
    @ViewBuilder
    func terminalToolbarControl(glass: Bool, horizontalInset: CGFloat = 0) -> some View {
        let radius = TerminalDisplayOptions.buttonRadius
        if glass {
            self.buttonStyle(GlassToolbarButtonStyle(horizontalInset: horizontalInset))
                .clipShape(.rect(cornerRadius: radius))
                .modifier(TerminalPanelGlass(enabled: true, cornerRadius: radius))
        } else {
            self.buttonStyle(FeedbackButtonStyle(cornerRadius: radius))
        }
    }
}

private struct GlassToolbarButtonStyle: ButtonStyle {
    let horizontalInset: CGFloat
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = enabled && configuration.isPressed
        let shade = pressed ? 0.18 : enabled && hovered ? 0.075 : 0
        configuration.label
            // Include the glass margins in each button's hit area, up to the divider.
            .padding(.horizontal, horizontalInset)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.45)
            .background {
                Color.black.opacity(shade)
                    .allowsHitTesting(false)
                    .animation(reduceMotion || pressed ? nil : .easeOut(duration: 0.12), value: shade)
            }
            .onHover { hovered = $0 }
    }
}
