import SwiftUI

struct TerminalSidebarDivider: View {
    @ObservedObject var model: TerminalSidebarModel

    var body: some View {
        Handle(model: model)
            // Include the rule drawn at the terminal's leading edge.
            .frame(width: TerminalSidebarModel.inset + 1)
            .offset(x: 1)
            .help("Drag to resize the sidebar. Double-click to reset its width.")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Sidebar width")
            .accessibilityValue("\(Int(model.layoutWidth)) pt")
            .accessibilityAdjustableAction(adjustWidth)
            .accessibilityAction { model.resetWidth() }
    }

    func adjustWidth(_ direction: AccessibilityAdjustmentDirection) {
        let step: CGFloat
        switch direction {
        case .increment: step = 10
        case .decrement: step = -10
        @unknown default: return
        }
        if model.resize(to: model.layoutWidth + step) { model.saveWidth() }
    }

    private struct Handle: NSViewRepresentable {
        let model: TerminalSidebarModel

        func makeNSView(context: Context) -> DividerView { DividerView() }

        func updateNSView(_ view: DividerView, context: Context) {
            view.model = model
        }
    }

    private final class DividerView: NSView {
        weak var model: TerminalSidebarModel?
        private var dragOrigin: (offset: CGFloat, preferredWidth: CGFloat)?

        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: CursorStyle.resizeLeftRight.cursor)
        }

        override func mouseDown(with event: NSEvent) {
            guard let model else { return }
            if event.clickCount == 2 {
                dragOrigin = nil
                model.resetWidth()
                return
            }
            // The divider moves with the pointer. Keep the grab offset in window coordinates.
            dragOrigin = (model.layoutWidth - event.locationInWindow.x, model.preferredLayoutWidth)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragOrigin else { return }
            model?.resize(to: event.locationInWindow.x + dragOrigin.offset)
        }

        override func mouseUp(with event: NSEvent) {
            defer { dragOrigin = nil }
            guard let model, let dragOrigin, model.preferredLayoutWidth != dragOrigin.preferredWidth else { return }
            model.saveWidth()
        }
    }
}
