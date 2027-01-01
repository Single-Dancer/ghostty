import CoreGraphics
import Foundation
import Testing
@testable import Ghostty

struct WorkspaceCanvasArrangementTests {
    private func arranged(
        _ layout: WorkspaceCanvasLayout, ids: [UUID], in size: CGSize, grid: Bool
    ) throws -> WorkspaceCanvasLayout {
        var result = layout
        if grid {
            result = try #require(layout.arrangedInGrid(ids, in: size))
        } else {
            result = try #require(layout.packed(Set(ids), groups: [.init(members: ids)], in: size))
        }
        result.fit(in: size)
        return result
    }

    @Test func gridAdaptsToPortraitAndLandscapeWithoutChangingReadingOrder() throws {
        let ids = (0..<9).map { _ in UUID() }
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(ids)
        let portrait = CGSize(width: 768, height: 1024)
        let landscape = CGSize(width: 1440, height: 900)
        let narrow = try arranged(initial, ids: ids, in: portrait, grid: true)
        #expect(abs(narrow.scale - 976.0 / 1482) < 0.000001)
        let wide = try arranged(narrow, ids: ids, in: landscape, grid: true)
        for (index, id) in ids.enumerated() {
            #expect(narrow.frames[id]?.origin == CGPoint(x: index % 2 * 488, y: index / 2 * 302))
            #expect(wide.frames[id]?.origin == CGPoint(x: index % 3 * 488, y: index / 3 * 302))
        }
        #expect(try arranged(narrow, ids: ids, in: portrait, grid: true) == narrow)
    }

    @Test(arguments: [false, true])
    func blockedStartUsesTheBetterSideOfTheObstacle(grid: Bool) throws {
        let first = UUID(), second = UUID(), fixed = UUID()
        let ids = [first, second]
        let size = CGSize(width: 960, height: 900)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(ids + [fixed])
        initial.frames[fixed] = CGRect(x: 0, y: 0, width: 1800, height: 274)
        initial.resized.insert(fixed)
        let below = try arranged(initial, ids: ids, in: size, grid: grid)
        #expect(below.frames[first]?.origin == CGPoint(x: 0, y: 302))
        #expect(below.frames[second]?.origin == CGPoint(x: 488, y: 302))
        #expect(below.frames[fixed] == initial.frames[fixed])
        #expect(below.resized == initial.resized)
        #expect(abs(below.scale - 912.0 / 1800) < 0.000001)
        #expect(try arranged(below, ids: ids, in: size, grid: grid) == below)

        initial.frames[fixed]?.size = CGSize(width: 340, height: 1024)
        let beside = try arranged(initial, ids: ids, in: size, grid: grid)
        #expect(beside.frames[first]?.origin == CGPoint(x: 368, y: 0))
        #expect(beside.frames[fixed] == initial.frames[fixed])
        #expect(try arranged(beside, ids: ids, in: size, grid: grid) == beside)
    }

    @Test func gridLeavesFullGapEvenWhenOnlyTheSecondCardIsNearAFixedNote() throws {
        let first = UUID(), second = UUID(), note = UUID()
        let size = CGSize(width: 1600, height: 420)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile([first, second, note])
        initial.frames[note] = CGRect(x: 968, y: 0, width: 340, height: 232)
        let result = try arranged(initial, ids: [first, second], in: size, grid: true)
        #expect(result.frames[note] == initial.frames[note])
        let frame = try #require(result.frames[second])
        let obstacle = try #require(result.frames[note])
        #expect(!frame.insetBy(dx: -28, dy: -28).intersects(obstacle))
    }
}
