import AppKit
import GhosttyKit

/// Borrow only the renderer. SwiftUI keeps ownership of the original split
/// and its scroll view, including the position of a tab that isn't selected.
@MainActor
final class WorkspaceCanvasInline {
    static let minimumCardSize = CGSize(width: 232, height: 132)

    let surface: Ghostty.SurfaceView
    private weak var original: NSView?
    private let originalFrame: CGRect
    private let originalSize: CGSize?
    private let host: SurfaceScrollView

    init(surface: Ghostty.SurfaceView, in input: NSView, frame: CGRect) {
        self.surface = surface
        original = surface.superview
        originalFrame = surface.frame
        originalSize = surface.canvasContentSize
        host = SurfaceScrollView(contentSize: frame.size, surfaceView: surface)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        input.addSubview(host)
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        // The live viewport is in screen points. The saved manual size is
        // restored on exit, independent of the camera's scale.
        surface.canvasContentSize = nil
        surface.pendingTabFrameRelease?.cancel()
        surface.pendingTabFrameRelease = nil
        if let core = surface.surface {
            ghostty_surface_set_occlusion(core, true)
            surface.isWindowVisible = true
        }
    }

    static func contentFrame(for card: CGRect, in bounds: CGRect) -> CGRect? {
        guard card.width >= minimumCardSize.width, card.height >= minimumCardSize.height else { return nil }
        let content = CGRect(x: card.minX + 3, y: card.minY + 52, width: card.width - 6, height: card.height - 56)
        return bounds.contains(content) ? content : nil
    }

    // Moving the host preserves the responder, marked text and PTY grid.
    // A clipped or scaled viewport still needs a safe return to browsing.
    func reposition(card: CGRect, in size: CGSize) -> Bool {
        guard surface.isCanvasInput, !surface.processExited, !WorkspaceServices.shared.hidden,
              !WorkspacePendingCenter.protectsOutput(surface),
              let frame = Self.contentFrame(for: card, in: CGRect(origin: .zero, size: size)),
              host.frame.size == frame.size else { return false }
        host.setFrameOrigin(frame.origin)
        // A window resize changes the candidate anchor without another key event.
        if surface.hasMarkedText() { surface.inputContext?.invalidateCharacterCoordinates() }
        return true
    }

    func restore() {
        if surface.hasMarkedText() {
            surface.inputContext?.discardMarkedText()
            surface.unmarkText()
        }
        if surface.window?.firstResponder === surface { surface.window?.makeFirstResponder(nil) }
        host.isHidden = true
        if surface.isDescendant(of: host) {
            surface.removeFromSuperview()
            original?.addSubview(surface)
            surface.frame = originalFrame
            surface.canvasContentSize = originalSize
            surface.sizeDidChange(originalFrame.size)
            original?.enclosingScrollView?.superview?.needsLayout = true
        }
        host.removeFromSuperview()
        BaseTerminalController.controller(owning: surface)?.syncSurfaceTreeOcclusionState()
    }
}

extension WorkspaceCanvas {
    func beginInline(_ surface: Ghostty.SurfaceView) {
        guard inline == nil, editing == nil, let inputView, let window = inputView.window,
              window === model?.current.window, window.attachedSheet == nil,
              window.isKeyWindow, !surface.processExited, surface.surface != nil,
              let frame = layout.frames[surface.id] else { return }
        let rect = layout.screen(frame, in: size)
        guard let content = WorkspaceCanvasInline.contentFrame(for: rect, in: inputView.bounds),
              WorkspaceServices.shared.outputAllowed(), !WorkspacePendingCenter.protectsOutput(surface) else {
            inlineUnavailable = true
            return
        }

        let mounted = WorkspaceCanvasInline(surface: surface, in: inputView, frame: content)
        inline = mounted
        guard surface.window === window, window.isKeyWindow, window.makeFirstResponder(surface),
              window.firstResponder === surface else {
            endInline()
            inlineUnavailable = true
            return
        }
    }

    func endInline() {
        guard let mounted = inline else { return }
        inline = nil
        mounted.restore()
        restoreBrowsingFocus()
    }

    func openFullTerminal() {
        guard inputView?.isDragging != true, let model, model.canvas === self,
              editing == nil, let surface = selected else { return }
        endInline()
        model.selectSession(surface, enteringFromCanvas: true)
    }
}

extension Ghostty.SurfaceView {
    var isCanvasInput: Bool {
        window?.firstResponder === self && (window as? TerminalWindow)?.terminalController?.sidebar.canvas?.inline?.surface === self
    }
}
