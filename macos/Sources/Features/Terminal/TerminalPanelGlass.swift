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
