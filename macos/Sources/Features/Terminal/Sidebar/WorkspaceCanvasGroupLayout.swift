import CoreGraphics
import Foundation

/// One sidebar group, or the ungrouped members of one project.
struct WorkspaceCanvasGroup {
    let members: [UUID]
    var note: UUID?
    var task: WorkspaceTaskGroup?
    var ids: [UUID] { members + (note.map { [$0] } ?? []) }
}

extension WorkspaceCanvasLayout {
    private static let cardSize = CGSize(width: 460, height: 274)
    private static let noteSize = CGSize(width: 340, height: 232)
    static let gap: CGFloat = 28

    /// Only new boards are packed. Valid saved rectangles are fixed obstacles,
    /// including those from old grid snapshots and manually positioned notes.
    mutating func reconcile(_ ids: [UUID], groups: [WorkspaceCanvasGroup] = [], width: CGFloat = 0) {
        let live = Set(ids)
        frames = frames.filter { live.contains($0.key) && Self.valid($0.value) }
        resized.formIntersection(frames.keys)
        if let outlinedGroups {
            setOutlines(outlinedGroups.intersection(groups.compactMap { $0.task?.id }))
        }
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
        if fresh {
            let limit: RowLimit = groups.isEmpty
                ? .columns(Int(ceil(sqrt(Double(ids.count)))))
                : .width(Self.previewWrap(width: width))
            placeRows(batches.map(\.ids), limit: limit)
        }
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

    /// Keep ordinary terminals above the preview threshold when fitting horizontally.
    static func previewWrap(width: CGFloat) -> CGFloat {
        max(cardSize.width, (width - 48) * cardSize.width / 232)
    }

    enum RowLimit {
        case columns(Int)
        case width(CGFloat)

        func wraps(index: Int, nextEdge: CGFloat) -> Bool {
            switch self {
            case .columns(let count): return index.isMultiple(of: count)
            case .width(let width): return nextEdge > width
            }
        }
    }

    /// Keep row-major order even when later cards would fit holes in previous rows.
    mutating func placeRows(
        _ batches: [[UUID]], limit: RowLimit, at origin: CGPoint = .zero, avoiding fixed: [CGRect] = []
    ) {
        var next = origin
        var rowHeight: CGFloat = 0
        for batch in batches {
            for (index, id) in batch.enumerated() {
                guard var frame = frames[id] else { continue }
                if rowHeight > 0 && (index == 0 || limit.wraps(index: index, nextEdge: next.x + frame.width - origin.x)) {
                    next = CGPoint(x: origin.x, y: next.y + rowHeight + Self.gap)
                    rowHeight = 0
                }
                frame.origin = next
                frame.origin.x = Self.clearedRight(frame, avoiding: fixed)
                frames[id] = frame
                next.x = frame.maxX + Self.gap
                rowHeight = max(rowHeight, frame.height)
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
