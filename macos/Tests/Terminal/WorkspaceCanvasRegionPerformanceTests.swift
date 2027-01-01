import CoreGraphics
import Foundation
import Testing
@testable import Ghostty

struct WorkspaceCanvasRegionPerformanceTests {
    @Test func panningDoesNotChangeContactAtTheEdgeOfAHeading() {
        let fixed = UUID(), member = UUID()
        let task = WorkspaceTaskGroup(id: UUID(), name: "QA")
        let group = WorkspaceCanvasGroup(members: [member], task: task)
        let size = CGSize(width: 1204, height: 725)
        // At 80%, the 48-point heading occupies exactly 60 canvas points.
        var layout = WorkspaceCanvasLayout(frames: [
            fixed: CGRect(x: 0, y: 0, width: 460, height: 274),
            member: CGRect(x: 0, y: 334, width: 460, height: 274)
        ], scale: 0.8, outlinedGroups: [task.id])
        for offset: CGFloat in [0, 3, 8, 13] {
            layout.center.y = offset
            #expect(layout.regions(for: [group], in: size).map(\.id) == [task.id])
        }
        layout.frames[fixed]?.size.height += 0.1
        #expect(layout.regions(for: [group], in: size).isEmpty)
    }

    @Test func tallOffscreenObstacleStillHidesTheIntersectingGroup() {
        let fixed = UUID(), member = UUID()
        let task = WorkspaceTaskGroup(id: UUID(), name: "QA")
        let group = WorkspaceCanvasGroup(members: [member], task: task)
        let size = CGSize(width: 600, height: 400)
        var layout = WorkspaceCanvasLayout(frames: [
            fixed: CGRect(x: 0, y: -2130, width: 460, height: 2160),
            member: CGRect(x: 0, y: 50, width: 460, height: 274)
        ], center: CGPoint(x: 230, y: 250), outlinedGroups: [task.id])
        for row in -6...6 {
            layout.frames[UUID()] = CGRect(x: 500, y: CGFloat(row * 300), width: 460, height: 274)
        }
        #expect(layout.regions(for: [group], in: size).isEmpty)
        layout.frames[fixed]?.origin.x = 500
        #expect(layout.regions(for: [group], in: size).count == 1)
        layout.center.y = 600
        #expect(layout.regions(for: [group], in: size).isEmpty)
    }
}
