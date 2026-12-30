import AppKit
import GhosttyKit

/// The overlay never becomes the terminal's text selection (which may
/// automatically write to the pasteboard), or a hit target.
@MainActor
final class TimelineHighlight: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    private var block = NSRect.zero
    private var hits = [NSRect]()

    func show(_ status: ghostty_timeline_status_s, match: TimelineMatch?, in view: Ghostty.SurfaceView?) {
        guard let view, let handle = view.surface else { return }
        if superview !== view {
            view.addSubview(self)
            setAccessibilityElement(false)
        }
        frame = view.bounds
        let grid = ghostty_surface_size(handle)
        let scale = view.window?.backingScaleFactor ?? 1
        let cellWidth = CGFloat(grid.cell_width_px) / scale
        let cellHeight = CGFloat(grid.cell_height_px) / scale
        let left = CGFloat(status.left) / scale
        let top = CGFloat(status.top) / scale
        let first = max(0, status.first)
        let last = min(Int64(grid.rows) - 1, status.last)
        var rect = NSRect.zero
        var matches = [NSRect]()
        if last >= first {
            rect = NSRect(x: left, y: top + CGFloat(first) * cellHeight, width: cellWidth * CGFloat(grid.columns),
                          height: CGFloat(last - first + 1) * cellHeight)
            if let match {
                let start = status.first + Int64(match.start.row)
                let end = status.first + Int64(match.end.row)
                for row in first...last where row >= start && row <= end {
                    let from = row == start ? CGFloat(match.start.column) : 0
                    let to = row == end ? CGFloat(match.end.column) + CGFloat(match.end.width) : CGFloat(grid.columns)
                    matches.append(NSRect(x: left + from * cellWidth, y: top + CGFloat(row) * cellHeight,
                                          width: cellWidth * (to - from), height: cellHeight))
                }
            }
        }
        guard rect != block || matches != hits else { return }
        block = rect
        hits = matches
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !block.isEmpty else { return }
        NSColor.systemTeal.withAlphaComponent(0.14).setFill()
        block.fill()
        NSColor.systemTeal.setFill()
        NSRect(x: block.minX, y: block.minY, width: 3, height: block.height).fill()
        NSColor.systemOrange.withAlphaComponent(0.55).setFill()
        for hit in hits { hit.fill() }
    }
}
