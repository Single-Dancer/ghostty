import CoreGraphics
import Foundation
import Testing
@testable import Ghostty

struct WorkspaceCanvasCompactTests {
    private let build = WorkspaceTaskGroup(id: UUID(), name: "Build")
    private let review = WorkspaceTaskGroup(id: UUID(), name: "Review")

    @Test func compactFillsHolesAcrossTasksAndClearsTheirOutlines() throws {
        let tall = UUID(), upper = UUID(), wide = UUID(), last = UUID()
        let groups = [
            WorkspaceCanvasGroup(members: [tall, upper, wide], task: build),
            .init(members: [last], task: review)
        ]
        let ids = groups.flatMap(\.ids)
        let size = CGSize(width: 960, height: 900)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(ids, groups: groups)
        initial.frames[tall]?.size.height = 576
        initial.frames[wide]?.size.width = 948
        initial.resized = [tall, wide]
        let grouped = try #require(initial.packed(Set(ids), groups: groups, in: size))
        #expect(grouped.outlinedGroups == [build.id, review.id])
        let compact = try #require(grouped.compacted(ids, groups: groups, in: size))
        #expect(compact.outlinedGroups == nil)
        #expect(compact.frames[wide]?.origin == CGPoint(x: 0, y: 604))
        #expect(compact.frames[last]?.origin == CGPoint(x: 488, y: 302))
        #expect(compact.frames.mapValues(\.size) == initial.frames.mapValues(\.size))
        #expect(compact.resized == initial.resized)
        #expect(compact.compacted(ids, groups: groups, in: size) == compact)
        #expect(compact.packed(Set(ids), groups: groups, in: size) == grouped)
    }

    @Test func compactSelectionPreservesUntouchedTaskAndNote() throws {
        let left = UUID(), right = UUID(), fixed = UUID()
        let groups = [
            WorkspaceCanvasGroup(members: [fixed], note: review.id, task: review),
            .init(members: [left, right], task: build)
        ]
        let ids = groups.flatMap(\.ids)
        let size = CGSize(width: 960, height: 600)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(ids, groups: groups)
        let grouped = try #require(initial.packed(Set(ids), groups: groups, in: size))
        let compact = try #require(grouped.compacted([left, right], groups: groups, in: size))
        #expect(compact.outlinedGroups == [review.id])
        #expect(compact.frames[fixed] == grouped.frames[fixed])
        #expect(compact.frames[review.id] == grouped.frames[review.id])
        #expect(compact.regions(for: groups, in: size).map(\.id) == [review.id])
    }
}
