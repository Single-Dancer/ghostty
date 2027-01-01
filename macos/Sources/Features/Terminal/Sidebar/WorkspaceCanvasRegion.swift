import CoreGraphics
import Foundation

/// A noninteractive outline around the entire task, including its optional note.
struct WorkspaceCanvasRegion: Identifiable {
    static let header: CGFloat = 48
    static let padding: CGFloat = 14
    static let fullScale: CGFloat = 0.55
    // Extra canvas points between bands. Keep the heading clear at overview scales.
    static let headingSpace: CGFloat = 100

    let id: UUID
    let name: String
    let count: Int
    let content: CGRect
    let factor: CGFloat

    static func factor(for scale: CGFloat) -> CGFloat {
        min(1, scale / fullScale)
    }

    var bounds: CGRect {
        Self.bounds(around: content, factor: factor)
    }

    static func bounds(around content: CGRect, factor: CGFloat) -> CGRect {
        let inset = padding * factor
        let top = header * factor
        return CGRect(x: content.minX - inset, y: content.minY - top,
                      width: content.width + 2 * inset, height: content.height + top + inset)
    }
}

extension WorkspaceCanvasLayout {
    func regions(for groups: [WorkspaceCanvasGroup], in size: CGSize) -> [WorkspaceCanvasRegion] {
        guard outlinedGroups != nil, scale > 0, scale.isFinite else { return [] }
        let viewport = CGRect(x: center.x - size.width / (2 * scale), y: center.y - size.height / (2 * scale),
                              width: size.width / scale, height: size.height / scale)
        let factor = WorkspaceCanvasRegion.factor(for: scale)
        var result = [WorkspaceCanvasRegion]()
        forEachVisibleGroup(in: groups, at: scale, viewport: viewport) { group, content in
            guard let task = group.task else { return }
            result.append(.init(id: task.id, name: task.name, count: group.members.count,
                                content: screen(content, in: size), factor: factor))
        }
        return result
    }

    func visibleGroupTop(for groups: [WorkspaceCanvasGroup], at scale: CGFloat, before limit: CGFloat = .infinity) -> CGFloat? {
        var top = limit
        forEachVisibleGroup(in: groups, at: scale, before: limit) { _, content in
            top = min(top, content.minY)
        }
        return top < limit ? top : nil
    }

    // Resolve collisions in canvas coordinates so that panning cannot change edge contact.
    func forEachVisibleGroup(
        in groups: [WorkspaceCanvasGroup], at scale: CGFloat,
        viewport: CGRect = .infinite, before limit: CGFloat = .infinity,
        _ visit: (WorkspaceCanvasGroup, CGRect) -> Void
    ) {
        guard let outlinedGroups, scale > 0, scale.isFinite else { return }
        let factor = WorkspaceCanvasRegion.factor(for: scale) / scale
        lazy var index = CardIndex(frames)
        for group in groups {
            guard let task = group.task, outlinedGroups.contains(task.id) else { continue }
            let ids = group.ids
            let content = ids.reduce(CGRect.null) { $0.union(frames[$1] ?? .null) }
            guard !content.isNull, content.minY < limit else { continue }
            let bounds = WorkspaceCanvasRegion.bounds(around: content, factor: factor)
            guard bounds.intersects(viewport) else { continue }
            guard !index.overlaps(bounds, excluding: Set(ids)) else { continue }
            visit(group, content)
        }
    }
}

/// Task groups are packed vertically. Search only rows within reach of the tallest card.
private struct CardIndex {
    private let cards: [(key: UUID, value: CGRect)]
    private let maxHeight: CGFloat

    init(_ frames: [UUID: CGRect]) {
        cards = frames.sorted { $0.value.minY < $1.value.minY }
        maxHeight = frames.values.reduce(0) { max($0, $1.height) }
    }

    func overlaps(_ bounds: CGRect, excluding ids: Set<UUID>) -> Bool {
        let start = bounds.minY - maxHeight
        var low = 0, high = cards.count
        while low < high {
            let mid = (low + high) / 2
            if cards[mid].value.minY < start {
                low = mid + 1
            } else {
                high = mid
            }
        }
        for (id, frame) in cards[low...] {
            if frame.minY >= bounds.maxY { break }
            if frame.intersects(bounds) && !ids.contains(id) { return true }
        }
        return false
    }
}
