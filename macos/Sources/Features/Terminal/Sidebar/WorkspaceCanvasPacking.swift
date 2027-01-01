import CoreGraphics
import Foundation

extension WorkspaceCanvasLayout {
    /// A single MaxRects batch lets later tasks fill holes left by earlier ones.
    func compacted(_ ids: [UUID], groups: [WorkspaceCanvasGroup], in size: CGSize) -> Self? {
        arrangedWithoutGroups(ids, groups: groups, grid: false, in: size)
    }

    func arrangedInGrid(_ ids: [UUID], groups: [WorkspaceCanvasGroup] = [], in size: CGSize) -> Self? {
        arrangedWithoutGroups(ids, groups: groups, grid: true, in: size)
    }

    private func arrangedWithoutGroups(
        _ ids: [UUID], groups: [WorkspaceCanvasGroup], grid: Bool, in size: CGSize
    ) -> Self? {
        let live = ids.filter { frames[$0] != nil }
        let targets = Set(live)
        var layout = self
        if let outlinedGroups {
            let untouched = groups.filter { targets.isDisjoint(with: $0.ids) }
            layout.setOutlines(outlinedGroups.intersection(untouched.compactMap { $0.task?.id }))
        }
        let fixed = fixedFrames(excluding: targets, groups: groups).map { $0.value.occupied }
        return layout.bestArrangement([Batch(ids: live, fixed: fixed)], groups: groups, grid: grid, in: size)
    }

    func packed(_ targets: Set<UUID>, groups: [WorkspaceCanvasGroup], in size: CGSize) -> Self? {
        var layout = self
        var outlines = outlinedGroups ?? []
        var batches = [Batch]()
        let moving = targets.intersection(groups.flatMap(\.ids))
        let fixed = fixedFrames(excluding: moving, groups: groups)
        for group in groups {
            let ids = group.ids.filter(targets.contains)
            guard !ids.isEmpty else { continue }
            if let task = group.task { outlines.insert(task.id) }
            let siblings = Set(group.ids)
            let obstacles = fixed.map { id, frame in
                var obstacle = frame.occupied
                if group.task != nil && !siblings.contains(id) {
                    obstacle.size.height += WorkspaceCanvasRegion.headingSpace
                }
                return obstacle
            }
            let intact = group.task != nil && ids.count == siblings.count && !fixed.isEmpty
            batches.append(Batch(ids: ids, fixed: obstacles, outlined: group.task != nil, intact: intact))
        }
        layout.setOutlines(outlines)
        return layout.bestArrangement(batches, groups: groups, grid: false, in: size)
    }

    private func fixedFrames(
        excluding targets: Set<UUID>, groups: [WorkspaceCanvasGroup]
    ) -> [(key: UUID, value: CGRect)] {
        var pinned = self
        pinned.frames = frames.filter { !targets.contains($0.key) }
        guard !pinned.frames.isEmpty else { return [] }
        // Keep intact outlines free of moving cards, including the heading above the first row.
        // Ignore the selection here so repeating the operation sees the same obstacles.
        var fixed = pinned.frames
        let untouched = groups.filter { targets.isDisjoint(with: $0.ids) }
        pinned.forEachVisibleGroup(in: untouched, at: 1) { group, content in
            guard let first = group.members.first else { return }
            for id in group.ids { fixed[id] = nil }
            let space = WorkspaceCanvasRegion.headingSpace
            fixed[first] = CGRect(x: content.minX, y: content.minY - space,
                                  width: content.width, height: content.height + space)
        }
        return fixed.sorted {
            let lhs = $0.value, rhs = $1.value
            return (lhs.minX, lhs.minY, lhs.width, lhs.height) < (rhs.minX, rhs.minY, rhs.width, rhs.height)
        }
    }

    private struct Batch {
        let ids: [UUID]
        let fixed: [CGRect]
        var outlined = false
        var intact = false
    }

    private enum Arrangement {
        case grid(columns: Int)
        case packed(width: CGFloat)
    }

    /// Evaluate every candidate against the entire board, including fixed cards.
    /// Only the caller fits and publishes the winning layout.
    private func bestArrangement(
        _ batches: [Batch], groups: [WorkspaceCanvasGroup], grid: Bool, in size: CGSize
    ) -> Self? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              let batch = batches.first, let first = batch.ids.first, let frame = frames[first] else { return nil }
        let origins = Self.startingPoints(for: frame, avoiding: batch.fixed)
        let options = grid
            ? (1...batch.ids.count).map(Arrangement.grid)
            : packingWidths(in: size).map(Arrangement.packed)

        var best: Self?
        var bestScale: CGFloat = 0
        var bestArea: CGFloat = .infinity
        for option in options {
            for origin in origins {
                var candidate = self
                switch option {
                case .grid(let columns):
                    candidate.placeRows([batch.ids], limit: .columns(columns), at: origin, avoiding: batch.fixed)
                case .packed(let width):
                    candidate.place(batches, at: origin, width: width)
                }
                let bounds = candidate.frames.values.reduce(CGRect.null) { $0.union($1) }
                let scale = candidate.fitScale(for: bounds, in: size, groups: groups)
                // Card area is constant. Smaller bounds mean higher utilization.
                // Ascending columns or widths keep the narrower choice on ties.
                let area = bounds.width * bounds.height
                if scale > bestScale || (scale == bestScale && area < bestArea) {
                    best = candidate
                    bestScale = scale
                    bestArea = area
                }
            }
        }
        return best
    }

    private static func startingPoints(for frame: CGRect, avoiding fixed: [CGRect]) -> [CGPoint] {
        guard !fixed.isEmpty else { return [.zero] }
        let right = clearedRight(frame, avoiding: fixed)
        // An already clear start stays anchored, including on a repeated action.
        guard right != frame.minX else { return [frame.origin] }
        var below = frame.occupied
        for obstacle in fixed.sorted(by: { $0.minY < $1.minY }) where below.intersects(obstacle) {
            below.origin.y = obstacle.maxY
        }
        return [CGPoint(x: right, y: frame.minY), below.origin]
    }

    /// Fixed rectangles include the gap and are ordered by their leading edge.
    static func clearedRight(_ frame: CGRect, avoiding fixed: [CGRect]) -> CGFloat {
        var slot = frame.occupied
        for obstacle in fixed where slot.intersects(obstacle) { slot.origin.x = obstacle.maxX }
        return slot.minX
    }

    private func packingWidths(in size: CGSize) -> [CGFloat] {
        let available = Self.fitSize(in: size)
        var area: CGFloat = 0
        var minimum: CGFloat = 0
        for frame in frames.values {
            let occupied = frame.occupied
            area += occupied.width * occupied.height
            minimum = max(minimum, occupied.width)
        }
        let reference = sqrt(area * available.width / available.height)
        let preview = floor(Self.previewWrap(width: size.width)) + Self.gap
        var widths: Set<CGFloat> = [minimum, max(minimum, preview)]
        for step in 5...18 {
            widths.insert(max(minimum, (reference * CGFloat(step) / 10).rounded()))
        }
        return widths.sorted()
    }

    private mutating func place(_ groups: [Batch], at origin: CGPoint, width: CGFloat) {
        var top = origin.y
        for group in groups {
            if group.outlined && top > origin.y { top += WorkspaceCanvasRegion.headingSpace }
            var block = place(group, at: CGPoint(x: origin.x, y: top), width: width)
            guard !block.isNull else { continue }
            // The heading spans the full width. A card above a later column must
            // clear the entire selected task, not just the card underneath it.
            if group.intact {
                for obstacle in group.fixed.sorted(by: { $0.minY < $1.minY }) where block.intersects(obstacle) {
                    block.origin.y = obstacle.maxY
                }
                // Use the exact obstacle edge; applying a delta can round back into it.
                if block.minY > top { block = place(group, at: block.origin, width: width) }
            }
            top = block.maxY
        }
    }

    private mutating func place(_ group: Batch, at origin: CGPoint, width: CGFloat) -> CGRect {
        var spaces = MaxRects(x: origin.x, y: origin.y, width: width)
        if !group.intact {
            for obstacle in group.fixed { spaces.reserve(obstacle) }
        }
        var bounds = CGRect.null
        for id in group.ids {
            guard var frame = frames[id] else { continue }
            frame.origin = spaces.place(frame.occupied.size)
            frames[id] = frame
            bounds = bounds.union(frame.occupied)
        }
        return bounds
    }
}

private extension CGRect {
    // Padding only the trailing edges charges the gap once, including
    // when the moving item is above or to the left of a fixed obstacle.
    var occupied: CGRect {
        let gap = WorkspaceCanvasLayout.gap
        return CGRect(x: minX, y: minY, width: width + gap, height: height + gap)
    }
}

/// Maximal free rectangles overlap. A spanning card may cut several of
/// them while leaving a smaller, usable opening above it.
private struct MaxRects {
    private var spaces: [CGRect]

    init(x: CGFloat, y: CGFloat, width: CGFloat) {
        spaces = [CGRect(x: x, y: y, width: width, height: .greatestFiniteMagnitude)]
    }

    mutating func place(_ size: CGSize) -> CGPoint {
        let fitting = spaces.lazy.filter { $0.width >= size.width && $0.height >= size.height }
        guard let slot = fitting.min(by: { ($0.minY, $0.minX) < ($1.minY, $1.minX) }) else {
            preconditionFailure("A full-width strip must remain below all cards")
        }
        reserve(CGRect(origin: slot.origin, size: size))
        return slot.origin
    }

    mutating func reserve(_ used: CGRect) {
        guard spaces.contains(where: used.intersects) else { return }
        var split = [CGRect]()
        for space in spaces {
            guard used.intersects(space) else {
                split.append(space)
                continue
            }
            if space.minX < used.minX {
                split.append(CGRect(x: space.minX, y: space.minY, width: used.minX - space.minX, height: space.height))
            }
            if space.maxX > used.maxX {
                split.append(CGRect(x: used.maxX, y: space.minY, width: space.maxX - used.maxX, height: space.height))
            }
            if space.minY < used.minY {
                split.append(CGRect(x: space.minX, y: space.minY, width: space.width, height: used.minY - space.minY))
            }
            if space.maxY > used.maxY {
                split.append(CGRect(x: space.minX, y: used.maxY, width: space.width, height: space.maxY - used.maxY))
            }
        }
        spaces = split.enumerated().compactMap { index, rect in
            for (otherIndex, other) in split.enumerated() where otherIndex != index {
                if other.contains(rect) && (rect != other || otherIndex < index) { return nil }
            }
            return rect
        }
    }
}
