import CoreGraphics
import Foundation
import Testing
@testable import Ghostty

struct WorkspaceCanvasFitRegionTests {
    @Test func lowerOutlinesKeepAllThreePreviewsWhenTheTopCardIsUngrouped() throws {
        let ids = [UUID(), UUID(), UUID()]
        let groups = [
            WorkspaceCanvasGroup(members: [ids[0]]),
            .init(members: [ids[1]], task: .init(id: UUID(), name: "Build")),
            .init(members: [ids[2]], task: .init(id: UUID(), name: "Release"))
        ]
        let size = CGSize(width: 1204, height: 600)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(ids, groups: groups, width: size.width)
        var packed = try #require(initial.packed(Set(ids), groups: groups, in: size))
        packed.fit(in: size, groups: groups)

        let bounds = packed.frames.values.reduce(CGRect.null) { $0.union($1) }
        #expect(packed.center.y == bounds.midY)
        #expect(packed.scale == (size.height - 48) / bounds.height)
        for frame in packed.frames.values {
            let card = packed.screen(frame, in: size)
            #expect(card.width >= 232 && card.height >= 132)
        }
        let regions = packed.regions(for: groups, in: size)
        #expect(regions.count == 2)
        #expect(regions.allSatisfy { CGRect(origin: .zero, size: size).contains($0.bounds) })
    }

    @Test(arguments: [480, 300])
    func fitSubtractsExistingSpaceAboveTheFirstVisibleHeading(height: Int) throws {
        let fixed = UUID(), pane = UUID()
        let task = WorkspaceTaskGroup(id: UUID(), name: "Build")
        let groups = [WorkspaceCanvasGroup(members: [pane], task: task)]
        let size = CGSize(width: 1204, height: height)
        let first = CGRect(x: 0, y: -30, width: 460, height: 576)
        let second = CGRect(x: 488, y: -20, width: 460, height: 274)
        var layout = WorkspaceCanvasLayout(frames: [fixed: first, pane: second], outlinedGroups: [task.id])
        let score = layout.fitScale(for: first.union(second), in: size, groups: groups)
        layout.fit(in: size, groups: groups)
        #expect(layout.scale == score)
        let outline = try #require(layout.regions(for: groups, in: size).first)
        let padding = outline.content.minX - outline.bounds.minX
        #expect(abs(outline.bounds.minY + padding - 24) < 0.000001)
        #expect(abs(layout.screen(first, in: size).maxY - (size.height - 24)) < 0.000001)
        let fitted = layout
        layout.fit(in: size, groups: groups)
        #expect(layout == fitted)
    }

    @Test func hiddenOutlineDoesNotReduceTheFitScale() {
        let fixed = UUID(), pane = UUID()
        let task = WorkspaceTaskGroup(id: UUID(), name: "Build")
        let groups = [WorkspaceCanvasGroup(members: [pane], task: task)]
        let size = CGSize(width: 1204, height: 480)
        let left = CGRect(x: 0, y: 0, width: 460, height: 576)
        let right = CGRect(x: 455, y: 0, width: 460, height: 274)
        var layout = WorkspaceCanvasLayout(frames: [fixed: left, pane: right], outlinedGroups: [task.id])
        layout.fit(in: size, groups: groups)
        #expect(layout.regions(for: groups, in: size).isEmpty)
        #expect(layout.scale == 0.75)
        #expect(layout.center.y == left.midY)
    }
}
