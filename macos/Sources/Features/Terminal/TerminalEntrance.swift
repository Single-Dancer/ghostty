import SwiftUI

/// Only the incoming content moves. Layout, input focus and dismissal take
/// effect immediately, including when a second action interrupts the first.
struct TerminalEntrance: ViewModifier {
    static let sidebar = Self(offset: CGSize(width: -8, height: 0), opacity: 0.6, duration: 0.14)
    static let panel = Self(offset: CGSize(width: 0, height: -4), opacity: 0.6, duration: 0.14)
    static let splitShade = Self(offset: .zero, opacity: 0.45, duration: 0.10)

    static func sidebar(animated: Bool) -> Self {
        var entrance = Self.sidebar
        entrance._appeared = State(initialValue: !animated)
        return entrance
    }

    private let offset: CGSize
    private let opacity: Double
    private let duration: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    func body(content: Content) -> some View {
        let entering = !appeared && !reduceMotion
        content
            .opacity(entering ? opacity : 1)
            // A regular offset also moves hit targets between mouse down and up.
            .modifier(VisualOffset(offset: entering ? offset : .zero).ignoredByLayout())
            .animation(reduceMotion ? nil : .easeOut(duration: duration), value: appeared)
            .onAppear { appeared = true }
    }

    private struct VisualOffset: GeometryEffect {
        var offset: CGSize

        var animatableData: CGSize.AnimatableData {
            get { offset.animatableData }
            set { offset.animatableData = newValue }
        }

        func effectValue(size: CGSize) -> ProjectionTransform {
            ProjectionTransform(CGAffineTransform(translationX: offset.width, y: offset.height))
        }
    }
}
