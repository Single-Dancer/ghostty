import AppKit

extension WorkspaceCanvasLayout {
    enum Direction: UInt16 {
        case left = 123, right, down, up

        func contains(_ target: CGRect, from current: CGRect) -> Bool {
            switch self {
            case .left: return target.midX < current.midX
            case .right: return target.midX > current.midX
            case .down: return target.midY > current.midY
            case .up: return target.midY < current.midY
            }
        }

        func aligned(_ target: CGRect, with current: CGRect) -> Bool {
            switch self {
            case .left, .right: return target.minY < current.maxY && target.maxY > current.minY
            case .down, .up: return target.minX < current.maxX && target.maxX > current.minX
            }
        }
    }

    /// Compare in world coordinates. A strict comparison preserves sidebar order on ties.
    func neighbor(of id: UUID, toward direction: Direction, in order: [UUID]) -> UUID? {
        guard let frame = frames[id] else { return nil }
        var best: UUID?
        var score = (2, CGFloat.infinity)
        for candidate in order {
            guard let target = frames[candidate], direction.contains(target, from: frame) else { continue }
            let distance = hypot(target.midX - frame.midX, target.midY - frame.midY)
            let rank = (direction.aligned(target, with: frame) ? 0 : 1, distance)
            if rank < score {
                score = rank
                best = candidate
            }
        }
        return best
    }

    /// Pan just enough to expose the target. Center only axes too large to fit.
    mutating func reveal(_ id: UUID, in size: CGSize) {
        guard let frame = frames[id], size.width > 0, size.height > 0 else { return }
        let rect = screen(frame, in: size)
        func offset(_ start: CGFloat, _ end: CGFloat, _ length: CGFloat) -> CGFloat {
            if end - start > length { return (start + end - length) / 2 }
            return min(start, 0) + max(end - length, 0)
        }
        center.x += offset(rect.minX, rect.maxX, size.width) / scale
        center.y += offset(rect.minY, rect.maxY, size.height) / scale
    }
}

extension WorkspaceCanvas {
    func navigate(keyCode: UInt16, extending: Bool) {
        guard model?.canvas === self, editing == nil, inline == nil else { return }
        let order = ids.filter { layout.frames[$0] != nil }
        guard !order.isEmpty else { return }
        let current = endpoint.flatMap { order.contains($0) ? $0 : nil } ?? order.first(where: selection.contains)
        let next: UUID?
        if keyCode == 48 {
            let index = current.flatMap { order.firstIndex(of: $0) } ?? (extending ? 0 : -1)
            next = order[(index + (extending ? -1 : 1) + order.count) % order.count]
        } else if let current, let direction = WorkspaceCanvasLayout.Direction(rawValue: keyCode) {
            next = layout.neighbor(of: current, toward: direction, in: order)
        } else {
            let viewport = CGRect(origin: .zero, size: size)
            next = (model?.focusedSession?.id).flatMap { order.contains($0) ? $0 : nil } ?? order.first {
                guard let frame = layout.frames[$0] else { return false }
                return viewport.intersects(layout.screen(frame, in: size))
            }
        }
        guard let next else { return }
        if keyCode != 48 && extending {
            selection.insert(next)
        } else {
            selection = [next]
        }
        endpoint = next
        let previous = layout.center
        layout.reveal(next, in: size)
        model?.objectWillChange.send()
        if previous != layout.center { save() }
        if NSWorkspace.shared.isVoiceOverEnabled { announce(next) }
    }

    private func announce(_ id: UUID) {
        let label: String
        if let entry = sections.lazy.flatMap(\.entries).first(where: { $0.id == id }) {
            let surface = entry.surface
            let locked = WorkspaceServices.shared.hidden || WorkspacePendingCenter.protectsOutput(surface)
            let title = locked ? localized("Terminal") : surface.title
            label = title + ", " + entry.location.detail(directory: nil, project: nil, title: title)
        } else {
            label = localized("Task Group Note") + ", " + (groups.first { $0.id == id }?.name ?? "")
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: label, .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }
}
