import CoreGraphics
import Foundation

/// Positions are in points at 100%. Only the camera depends on the viewport.
struct WorkspaceCanvasLayout: Codable, Equatable {
    var frames: [UUID: CGRect] = [:]
    var resized: Set<UUID> = []
    var center = CGPoint.zero
    var scale: CGFloat = 1

    func screen(_ rect: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: size.width / 2 + (rect.minX - center.x) * scale,
               y: size.height / 2 + (rect.minY - center.y) * scale,
               width: rect.width * scale, height: rect.height * scale)
    }

    mutating func zoom(by factor: CGFloat, at point: CGPoint, in size: CGSize) {
        let next = min(3, max(0.02, scale * factor))
        center.x += (point.x - size.width / 2) * (1 / scale - 1 / next)
        center.y += (point.y - size.height / 2) * (1 / scale - 1 / next)
        scale = next
    }

    mutating func fit(in size: CGSize) {
        let bounds = frames.values.reduce(CGRect.null) { $0.union($1) }
        guard !bounds.isNull, size.width > 0, size.height > 0 else { return }
        center = CGPoint(x: bounds.midX, y: bounds.midY)
        scale = min(1, max(1, size.width - 48) / bounds.width, max(1, size.height - 48) / bounds.height)
    }

    mutating func locate(_ id: UUID, in size: CGSize) {
        guard let frame = frames[id] else { return }
        center = CGPoint(x: frame.midX, y: frame.midY)
        scale = min(1, max(1, size.width - 32) / frame.width, max(1, size.height - 32) / frame.height)
    }

    enum Guide {
        case vertical(CGFloat)
        case horizontal(CGFloat)
    }

    /// Align the grabbed pane, applying the same displacement to its peers.
    func move(_ ids: Set<UUID>, anchor: UUID, delta: CGSize, snap: Bool) -> (layout: Self, guides: [Guide]) {
        guard let frame = frames[anchor] else { return (self, []) }
        var result = self
        var offset = delta
        var guides = [Guide]()
        if snap {
            let proposed = frame.offsetBy(dx: delta.width, dy: delta.height)
            let others = frames.filter { !ids.contains($0.key) }.values
            func match(_ edge: KeyPath<CGRect, CGFloat>) -> CGFloat? {
                let distances = others.map { $0[keyPath: edge] - proposed[keyPath: edge] }
                guard let nearest = distances.min(by: { abs($0) < abs($1) }),
                      abs(nearest * scale) <= 7 else { return nil }
                return nearest
            }
            if let dx = match(\.minX) {
                offset.width += dx
                guides.append(.vertical(proposed.minX + dx))
            }
            if let dy = match(\.minY) {
                offset.height += dy
                guides.append(.horizontal(proposed.minY + dy))
            }
        }
        for id in ids { result.frames[id] = frames[id]?.offsetBy(dx: offset.width, dy: offset.height) }
        return (result, guides)
    }

    /// Snapshot pane IDs are historical. Map only panes materialized by this restore.
    func restored(panes: [UUID: UUID], groups: Set<UUID>) -> Self {
        var result = Self()
        if scale > 0 && scale <= 3 && center.x.isFinite && center.y.isFinite {
            result.center = center
            result.scale = scale
        }
        for (old, frame) in frames where Self.valid(frame) {
            guard let id = panes[old] ?? (groups.contains(old) ? old : nil) else { continue }
            result.frames[id] = frame
            if resized.contains(old) { result.resized.insert(id) }
        }
        return result
    }

    static func valid(_ frame: CGRect) -> Bool {
        frame.minX.isFinite && frame.minY.isFinite && (240...4096).contains(frame.width) && (140...2160).contains(frame.height)
    }
}
