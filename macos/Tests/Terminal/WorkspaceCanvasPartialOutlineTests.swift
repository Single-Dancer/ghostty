import CoreGraphics
import Foundation
import Testing
@testable import Ghostty

struct WorkspaceCanvasPartialOutlineTests {
    private let fixed = UUID(), left = UUID(), right = UUID()
    private let upper = WorkspaceTaskGroup(id: UUID(), name: "Build")
    private let lower = WorkspaceTaskGroup(id: UUID(), name: "Release")

    private func arrange(
        _ layout: WorkspaceCanvasLayout, groups: [WorkspaceCanvasGroup], in size: CGSize, grid: Bool = false
    ) throws -> WorkspaceCanvasLayout {
        func apply(_ source: WorkspaceCanvasLayout) throws -> WorkspaceCanvasLayout {
            let candidate = grid
                ? source.arrangedInGrid([left, right], groups: groups, in: size)
                : source.packed([left, right], groups: groups, in: size)
            var fitted = try #require(candidate)
            fitted.fit(in: size, groups: groups)
            return fitted
        }
        let result = try apply(layout)
        #expect(result.frames[fixed] == layout.frames[fixed])
        #expect(result.frames.mapValues(\.size) == layout.frames.mapValues(\.size))
        #expect(result.resized == layout.resized)
        #expect(try apply(result) == result)
        return result
    }

    @Test(arguments: [1204, 532, 390], [0, 488])
    func selectingOnlyTheLowerTaskLeavesRoomForItsHeading(width: Int, fixedX: Int) throws {
        let groups = [
            WorkspaceCanvasGroup(members: [fixed], task: upper),
            .init(members: [left, right], task: lower)
        ]
        let size = CGSize(width: width, height: 725)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(groups.flatMap(\.ids), groups: groups, width: size.width)
        initial.frames[fixed]?.origin.x = CGFloat(fixedX)
        let result = try arrange(initial, groups: groups, in: size)
        let outline = try #require(result.regions(for: groups, in: size).first)
        #expect(outline.id == lower.id)
        let obstacle = try #require(result.frames[fixed])
        #expect(!outline.bounds.intersects(result.screen(obstacle, in: size)))
    }

    @Test(arguments: [false, true])
    func selectionAboveAnExistingOutlineCannotCoverItsHeading(grid: Bool) throws {
        let groups = [
            WorkspaceCanvasGroup(members: [left, right], task: upper),
            .init(members: [fixed], task: lower)
        ]
        let size = CGSize(width: 1204, height: 900)
        let initial = WorkspaceCanvasLayout(frames: [
            left: CGRect(x: 0, y: 0, width: 460, height: 274),
            right: CGRect(x: 0, y: 302, width: 460, height: 314),
            fixed: CGRect(x: 490, y: 342, width: 460, height: 190)
        ], resized: [right], outlinedGroups: [lower.id])
        let result = try arrange(initial, groups: groups, in: size, grid: grid)
        let outlines = result.regions(for: groups, in: size)
        let expected = grid ? [lower.id] : [upper.id, lower.id]
        try #require(outlines.map(\.id) == expected)
        if !grid { #expect(!outlines[0].bounds.intersects(outlines[1].bounds)) }
    }

    @Test func fixedSiblingDoesNotIntroduceAnExtraHeading() throws {
        let groups = [WorkspaceCanvasGroup(members: [fixed, left, right], task: upper)]
        let size = CGSize(width: 1204, height: 725)
        let initial = WorkspaceCanvasLayout(frames: [
            fixed: CGRect(x: 0, y: 0, width: 948, height: 274),
            left: CGRect(x: 0, y: 302, width: 460, height: 274),
            right: CGRect(x: 488, y: 302, width: 460, height: 274)
        ], resized: [fixed])
        let result = try arrange(initial, groups: groups, in: size)
        #expect(result.frames == initial.frames)
        #expect(result.regions(for: groups, in: size).first?.count == 3)
    }

    @Test func clearingAFractionalObstacleDoesNotDriftOnRepeat() throws {
        let groups = [
            WorkspaceCanvasGroup(members: [fixed], task: upper),
            .init(members: [left, right], task: lower)
        ]
        let initial = WorkspaceCanvasLayout(frames: [
            fixed: CGRect(x: 488, y: 0.3, width: 1000, height: 274),
            left: CGRect(x: 0, y: -150, width: 460, height: 274),
            right: CGRect(x: 488, y: 302, width: 460, height: 274)
        ], resized: [fixed])
        let size = CGSize(width: 1204, height: 725)
        let result = try arrange(initial, groups: groups, in: size)
        #expect(result.regions(for: groups, in: size).first?.id == lower.id)
    }
}
