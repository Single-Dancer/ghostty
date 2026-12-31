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
            case pan, box, move(UUID, Set<UUID>), resize(UUID)
        }
        private var drag: (gesture: Gesture, point: CGPoint, layout: WorkspaceCanvasLayout)?
        var isDragging: Bool { drag != nil }
        private var zoomWheel = false
        private var navigationKeys = Set<UInt16>()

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

        // AppKit can deliver the rest of a gesture to its original view
        // after Return has already moved focus into a terminal.
        private func beginViewportChange(_ phase: NSEvent.Phase, momentum: NSEvent.Phase = []) -> Bool {
            guard drag == nil else { return false }
            if canvas.inline != nil, phase != .began, !phase.isEmpty || !momentum.isEmpty {
                if phase == .ended || phase == .cancelled || momentum == .ended { canvas.save() }
                return false
            }
            canvas.endInline()
            return true
        }

        override func magnify(with event: NSEvent) {
            guard beginViewportChange(event.phase) else { return }
            canvas.layout.zoom(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil), in: bounds.size)
            if event.phase.isEmpty || event.phase == .ended { canvas.save() }
        }

        override func scrollWheel(with event: NSEvent) {
            guard beginViewportChange(event.phase, momentum: event.momentumPhase) else { return }
            if event.phase == .began || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
                zoomWheel = event.modifierFlags.contains(.command)
            }
            let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 14
            let dx = event.scrollingDeltaX * step
            let dy = event.scrollingDeltaY * step
            if zoomWheel {
                if dy != 0 {
                    canvas.layout.zoom(by: exp(dy * 0.008), at: convert(event.locationInWindow, from: nil), in: bounds.size)
                }
            } else if dx != 0 || dy != 0 {
                // Publish both axes together, without a partial viewport between them.
                let layout = canvas.layout
                canvas.layout.center = CGPoint(
                    x: layout.center.x - dx / layout.scale,
                    y: layout.center.y - dy / layout.scale)
            }
            // Avoid invalidating every native tab on each trackpad sample.
            if event.phase == .ended || event.momentumPhase == .ended || !event.hasPreciseScrollingDeltas {
                canvas.save()
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard drag == nil else { return nil }
            let point = convert(event.locationInWindow, from: nil)
            guard let id = card(at: point), canvas.sessions.contains(where: { $0.id == id }) else { return nil }
            canvas.endInline()
            canvas.selection = [id]
            canvas.model?.objectWillChange.send()
            let menu = NSMenu()
            let full = menu.addItem(withTitle: localized("Open in Full Terminal"),
                                    action: #selector(openFullTerminal), keyEquivalent: "\r")
            full.keyEquivalentModifierMask = [.command, .control]
            full.target = self
            if !WorkspaceServices.shared.hidden {
                menu.addItem(withTitle: localized("New Shell Beside Session"),
                             action: #selector(newNeighbor), keyEquivalent: "").target = self
            }
            return menu
        }

        @objc private func openFullTerminal() { canvas.openFullTerminal() }
        @objc private func newNeighbor() { canvas.newNeighbor() }

        private func card(at point: CGPoint) -> UUID? {
            let layout = canvas.layout
            return canvas.orderedIDs.reversed().first {
                guard let frame = layout.frames[$0] else { return false }
                return layout.screen(frame, in: bounds.size).contains(point)
            }
        }

        override func mouseDown(with event: NSEvent) {
            let returning = canvas.inline != nil
            canvas.endInline()
            window?.makeFirstResponder(self)
            let point = convert(event.locationInWindow, from: nil)
            let layout = canvas.layout
            let multi = !event.modifierFlags.isDisjoint(with: [.shift, .command])
            guard let id = card(at: point), let frame = layout.frames[id] else {
                canvas.selection = []
                drag = (multi ? .box : .pan, point, layout)
                canvas.model?.objectWillChange.send()
                return
            }
            if returning {
                canvas.selection = [id]
                canvas.model?.objectWillChange.send()
                return
            }
            let rect = layout.screen(frame, in: bounds.size)
            if multi {
                canvas.selection.formSymmetricDifference([id])
                if canvas.selection.contains(id) { canvas.endpoint = id }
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
                drag = (.move(id, canvas.movingIDs), point, layout)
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
            case .move(let id, let moving):
                (layout, canvas.guides) = layout.move(moving, anchor: id, delta: delta,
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
            finishDrag()
        }

        private func finishDrag() {
            guard let drag else { return }
            self.drag = nil
            guard canvas.model?.canvas === canvas else { return }
            canvas.marquee = nil
            canvas.guides = []
            if case .resize(let id) = drag.gesture { canvas.applySize(id) }
            if case .box = drag.gesture { canvas.model?.objectWillChange.send() }
            canvas.save()
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            finishDrag()
            // Allow repeats while browsing, but never finish the same physical
            // key press in a terminal after an activation or a tab switch.
            (window as? TerminalWindow)?.consumedShortcutKeys.formUnion(navigationKeys)
            navigationKeys.removeAll()
            return true
        }

        override func keyUp(with event: NSEvent) {
            if navigationKeys.remove(event.keyCode) == nil { super.keyUp(with: event) }
        }

        override func keyDown(with event: NSEvent) {
            guard let window, event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else {
                super.keyDown(with: event)
                return
            }
            guard window.firstResponder === self, canvas.inline == nil, canvas.editing == nil,
                  canvas.model?.canvas === canvas else { return }
            switch event.keyCode {
            case 36, 76, 53:
                guard !event.isARepeat else { return }
                (window as? TerminalWindow)?.consumeCanvasShortcut(event)
                if event.keyCode == 53 {
                    canvas.model?.closeCanvas()
                    return
                }
                canvas.enter()
            case 48, 123...126:
                guard drag == nil else {
                    navigationKeys.remove(event.keyCode)
                    (window as? TerminalWindow)?.consumeCanvasShortcut(event)
                    return
                }
                if navigationKeys.insert(event.keyCode).inserted {
                    for case let tab as TerminalWindow in window.tabGroup?.windows ?? [] where tab !== window {
                        tab.consumeShortcutPress(event)
                    }
                }
                canvas.navigate(keyCode: event.keyCode, extending: event.modifierFlags.contains(.shift))
            default: break
            }
        }
    }
}

extension WorkspaceCanvas {
    var orderedIDs: [UUID] {
        let order = ids
        let selected = order.filter(selection.contains)
        guard let endpoint, selected.count > 1, selected.contains(endpoint) else {
            return order.filter { !selection.contains($0) } + selected
        }
        return order.filter { !selection.contains($0) } + selected.filter { $0 != endpoint } + [endpoint]
    }

    func applySize(_ id: UUID) {
        guard layout.resized.contains(id), let frame = layout.frames[id],
              let surface = sessions.first(where: { $0.id == id }) else { return }
        surface.canvasContentSize = CGSize(width: frame.width, height: frame.height - 52)
    }
}
