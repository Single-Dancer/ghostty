import CoreGraphics
import Foundation

/// One sidebar group, or the ungrouped members of one project.
struct WorkspaceCanvasGroup {
    let members: [UUID]
    var note: UUID?
    var ids: [UUID] { members + (note.map { [$0] } ?? []) }
}

extension WorkspaceCanvasLayout {
    private static let cardSize = CGSize(width: 460, height: 274)
    private static let noteSize = CGSize(width: 340, height: 232)
    private static let gap: CGFloat = 28

    /// Only new boards are packed. Valid saved rectangles are fixed obstacles,
    /// including those from old grid snapshots and manually positioned notes.
    mutating func reconcile(_ ids: [UUID], groups: [WorkspaceCanvasGroup] = [], width: CGFloat = 0) {
        let live = Set(ids)
        frames = frames.filter { live.contains($0.key) && Self.valid($0.value) }
        resized.formIntersection(frames.keys)
        guard frames.count < live.count else { return }

        let fresh = frames.isEmpty
        let batches = groups.isEmpty ? [WorkspaceCanvasGroup(members: ids)] : groups
        for group in batches {
            var anchor = group.members.last { frames[$0] != nil } ?? group.note
            for id in group.ids where frames[id] == nil {
                let size = id == group.note ? Self.noteSize : Self.cardSize
                if fresh {
                    frames[id] = CGRect(origin: .zero, size: size)
                } else {
                    insert(id, beside: anchor, size: size)
                }
                anchor = id
            }
        }
        if fresh { arrange(ids, groups: groups, width: width) }
    }

    mutating func insert(_ id: UUID, beside anchor: UUID?, size: CGSize? = nil) {
        let size = size ?? Self.cardSize
        if let anchor, let frame = frames[anchor] {
            let candidates = [
                CGPoint(x: frame.maxX + Self.gap, y: frame.minY),
                CGPoint(x: frame.minX, y: frame.maxY + Self.gap),
                CGPoint(x: frame.minX - size.width - Self.gap, y: frame.minY),
                CGPoint(x: frame.minX, y: frame.minY - size.height - Self.gap)
            ]
            for origin in candidates {
                let rect = CGRect(origin: origin, size: size)
                guard !frames.values.contains(where: { $0.insetBy(dx: -10, dy: -10).intersects(rect) }) else { continue }
                frames[id] = rect
                return
            }
            frames[id] = Self.freeSlot(at: candidates[0], size: size, obstacles: Array(frames.values))
        } else {
            let bounds = frames.values.reduce(CGRect.null) { $0.union($1) }
            let origin = bounds.isNull ? .zero : CGPoint(x: bounds.minX, y: bounds.maxY + Self.gap)
            frames[id] = CGRect(origin: origin, size: size)
        }
    }

    /// An empty grouping requests the original square grid for this operation only.
    mutating func arrange(_ ids: [UUID], groups: [WorkspaceCanvasGroup] = [], width: CGFloat = 0) {
        let targets = Set(ids)
        let fixed = frames.compactMap { targets.contains($0.key) ? nil : $0.value }
        let batches = groups.isEmpty ? [ids] : groups.map { $0.ids.filter(targets.contains) }
        let columns = max(1, Int(ceil(sqrt(Double(ids.count)))))
        // Keep ordinary terminals above the preview threshold when fitting horizontally.
        let wrap = max(Self.cardSize.width, (width - 48) * Self.cardSize.width / 232)
        var origin: CGPoint?
        var next = CGPoint.zero
        var rowHeight: CGFloat = 0
        for batch in batches where !batch.isEmpty {
            for (index, id) in batch.enumerated() {
                guard let frame = frames[id] else { continue }
                guard let start = origin else {
                    let point = fixed.isEmpty ? .zero : frame.origin
                    let first = Self.freeSlot(at: point, size: frame.size, obstacles: fixed)
                    frames[id] = first
                    origin = first.origin
                    next = CGPoint(x: first.maxX + Self.gap, y: first.minY)
                    rowHeight = first.height
                    continue
                }
                var slot = Self.freeSlot(at: next, size: frame.size, obstacles: fixed)
                if index == 0 || (groups.isEmpty ? index.isMultiple(of: columns) : slot.maxX > start.x + wrap) {
                    next = CGPoint(x: start.x, y: next.y + rowHeight + Self.gap)
                    rowHeight = 0
                    slot = Self.freeSlot(at: next, size: frame.size, obstacles: fixed)
                }
                frames[id] = slot
                next.x = slot.maxX + Self.gap
                rowHeight = max(rowHeight, slot.height)
            }
        }
    }

    private static func freeSlot(at point: CGPoint, size: CGSize, obstacles: [CGRect]) -> CGRect {
        var slot = CGRect(origin: point, size: size)
        for obstacle in obstacles.sorted(by: { $0.minX < $1.minX }) where obstacle.insetBy(dx: -10, dy: -10).intersects(slot) {
            slot.origin.x = obstacle.maxX + gap
        }
        return slot
    }
}
