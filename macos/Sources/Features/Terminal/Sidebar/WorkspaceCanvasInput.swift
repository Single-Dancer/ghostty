import SwiftUI

/// AppKit owns pointer tracking only while browsing. Once entered, the
/// original SurfaceView handles all key, mouse, scroll and IME events.
struct WorkspaceCanvasInput: NSViewRepresentable {
    let canvas: WorkspaceCanvas

    func makeNSView(context: Context) -> InputView { InputView(canvas: canvas) }

    func updateNSView(_ view: InputView, context: Context) {
        view.canvas = canvas
        canvas.inputView = view
    }

    final class InputView: NSView {
        var canvas: WorkspaceCanvas
        private enum Gesture {
            case pan, box, move(UUID), resize(UUID)
        }
        private var drag: (gesture: Gesture, point: CGPoint, layout: WorkspaceCanvasLayout)?
        private var zoomWheel = false

        init(canvas: WorkspaceCanvas) {
            self.canvas = canvas
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            canvas.inputView = self
            canvas.restoreBrowsingFocus()
        }

        override func magnify(with event: NSEvent) {
            guard drag == nil else { return }
            canvas.layout.zoom(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil), in: bounds.size)
            if event.phase.isEmpty || event.phase == .ended { canvas.save() }
        }

        override func scrollWheel(with event: NSEvent) {
            guard drag == nil else { return }
            if event.phase == .began || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
                zoomWheel = event.modifierFlags.contains(.command)
            }
            let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 14
            let dy = event.scrollingDeltaY * step
            if zoomWheel {
                canvas.layout.zoom(by: exp(dy * 0.008), at: convert(event.locationInWindow, from: nil), in: bounds.size)
            } else {
                canvas.layout.center.x -= event.scrollingDeltaX * step / canvas.layout.scale
                canvas.layout.center.y -= dy / canvas.layout.scale
            }
            // Avoid invalidating every native tab on each trackpad sample.
            if event.phase == .ended || event.momentumPhase == .ended || !event.hasPreciseScrollingDeltas {
                canvas.save()
            }
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            let point = convert(event.locationInWindow, from: nil)
            let layout = canvas.layout
            let multi = !event.modifierFlags.isDisjoint(with: [.shift, .command])
            guard let id = canvas.orderedIDs.reversed().first(where: {
                guard let frame = layout.frames[$0] else { return false }
                return layout.screen(frame, in: bounds.size).contains(point)
            }), let frame = layout.frames[id] else {
                canvas.selection = []
                drag = (multi ? .box : .pan, point, layout)
                canvas.model?.objectWillChange.send()
                return
            }
            let rect = layout.screen(frame, in: bounds.size)
            if multi {
                canvas.selection.formSymmetricDifference([id])
            } else if !canvas.selection.contains(id) || event.clickCount == 2 {
                canvas.selection = [id]
            }
            canvas.model?.objectWillChange.send()
            guard canvas.selection.contains(id) else { return }
            if event.clickCount == 2 {
                canvas.enter()
            } else if point.x >= rect.maxX - 14 || point.y >= rect.maxY - 14 {
                drag = (.resize(id), point, layout)
            } else if point.y <= rect.minY + 52 {
                drag = (.move(id), point, layout)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let drag else { return }
            let point = convert(event.locationInWindow, from: nil)
            var layout = drag.layout
            let delta = CGSize(width: (point.x - drag.point.x) / layout.scale, height: (point.y - drag.point.y) / layout.scale)
            switch drag.gesture {
            case .pan:
                layout.center.x -= delta.width
                layout.center.y -= delta.height
            case .box:
                let box = CGRect(x: drag.point.x, y: drag.point.y, width: point.x - drag.point.x, height: point.y - drag.point.y).standardized
                canvas.marquee = box
                canvas.selection = Set(layout.frames.filter { layout.screen($0.value, in: bounds.size).intersects(box) }.keys)
                return
            case .move(let id):
                (layout, canvas.guides) = layout.move(canvas.selection, anchor: id, delta: delta,
                                                      snap: !event.modifierFlags.contains(.option))
            case .resize(let id):
                guard let frame = layout.frames[id] else { return }
                let rect = layout.screen(frame, in: bounds.size)
                if drag.point.x >= rect.maxX - 14 {
                    layout.frames[id]?.size.width = min(4096, max(240, frame.width + delta.width))
                }
                if drag.point.y >= rect.maxY - 14 {
                    layout.frames[id]?.size.height = min(2160, max(140, frame.height + delta.height))
                }
                layout.resized.insert(id)
            }
            canvas.layout = layout
        }

        override func mouseUp(with event: NSEvent) {
            guard let drag else { return }
            self.drag = nil
            canvas.marquee = nil
            canvas.guides = []
            if case .resize(let id) = drag.gesture { canvas.applySize(id) }
            if case .box = drag.gesture { canvas.model?.objectWillChange.send() }
            canvas.save()
        }

        override func keyDown(with event: NSEvent) {
            guard let window, event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else {
                super.keyDown(with: event)
                return
            }
            switch event.keyCode {
            case 36, 76, 53:
                guard !event.isARepeat else { return }
                (window as? TerminalWindow)?.consumeShortcutPress(event)
                if event.keyCode == 53 {
                    canvas.model?.closeCanvas()
                    return
                }
                canvas.enter()
                // Native tabs have separate responder chains. Repeats and key-up
                // now arrive at the selected tab, possibly over a shell draft.
                if let selected = window.tabGroup?.selectedWindow as? TerminalWindow, selected !== window {
                    selected.consumeShortcutPress(event)
                }
            case 48:
                let ids = canvas.ids
                guard !ids.isEmpty else { return }
                let index = canvas.selection.first.flatMap { ids.firstIndex(of: $0) } ?? -1
                let next = ids[(index + (event.modifierFlags.contains(.shift) ? -1 : 1) + ids.count) % ids.count]
                canvas.selection = [next]
                canvas.layout.locate(next, in: bounds.size)
                canvas.model?.objectWillChange.send()
                canvas.save()
            default: break
            }
        }
    }
}

extension WorkspaceCanvas {
    var orderedIDs: [UUID] {
        let order = ids
        return order.filter { !selection.contains($0) } + order.filter(selection.contains)
    }

    func applySize(_ id: UUID) {
        guard layout.resized.contains(id), let frame = layout.frames[id],
              let surface = sessions.first(where: { $0.id == id }) else { return }
        surface.canvasContentSize = CGSize(width: frame.width, height: frame.height - 52)
    }
}
