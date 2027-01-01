import CoreGraphics
import Foundation
import Testing
@testable import Ghostty

struct WorkspaceCanvasRegionTests {
    private let development = WorkspaceTaskGroup(id: UUID(), name: "Development")
    private let release = WorkspaceTaskGroup(id: UUID(), name: "Release", note: "QA")
    private let panes = (0..<5).map { _ in UUID() }
    private let size = CGSize(width: 1204, height: 725)

    private var groups: [WorkspaceCanvasGroup] {
        [.init(members: Array(panes.prefix(4)), task: development),
         .init(members: [panes[4]], note: release.id, task: release)]
    }

    private func board(in size: CGSize) throws -> WorkspaceCanvasLayout {
        let ids = groups.flatMap(\.ids)
        var layout = WorkspaceCanvasLayout()
        layout.reconcile(ids, groups: groups, width: size.width)
        layout.frames[panes[2]]?.size.width = 1800
        var packed = try #require(layout.packed(Set(ids), groups: groups, in: size))
        packed.fit(in: size, groups: groups)
        return packed
    }

    @Test(arguments: [1204, 532, 390, 320])
    func outlinesFitAndNotesDoNotInflateCounts(width: Int) throws {
        let viewport = CGSize(width: width, height: 725)
        let layout = try board(in: viewport)
        let regions = layout.regions(for: groups, in: viewport)
        try #require(regions.count == 2)
        #expect(regions.map(\.count) == [4, 1])
        #expect(!regions[0].bounds.intersects(regions[1].bounds))
        for (group, region) in zip(groups, regions) {
            #expect(CGRect(origin: .zero, size: viewport).contains(region.bounds))
            for id in group.ids {
                let frame = try #require(layout.frames[id])
                #expect(region.bounds.contains(layout.screen(frame, in: viewport)))
            }
        }
        if width == 1204 {
            #expect(abs(layout.scale - 1156.0 / 1800) < 0.000001)
            #expect(regions[0].content.minY - regions[0].bounds.minY == 48)
            #expect(regions[1].bounds.width < regions[0].bounds.width)
        }
    }

    @Test func snapshotUsesLiveNamesAndGridClearsOnlyAffectedTasks() throws {
        let original = try board(in: size)
        let encoded = try PropertyListEncoder().encode(original)
        let decoded = try PropertyListDecoder().decode(WorkspaceCanvasLayout.self, from: encoded)
        let replacement = UUID()
        let layout = decoded.restored(panes: [panes[4]: replacement], groups: [release.id])
        var renamed = release
        renamed.name = "Launch"
        let live = WorkspaceCanvasGroup(members: [replacement], note: release.id, task: renamed)
        #expect(layout.regions(for: [live], in: size).map(\.name) == ["Launch"])
        #expect(layout.outlinedGroups == [release.id])

        let partial = try #require(original.arrangedInGrid(groups[1].ids, groups: groups, in: size))
        #expect(partial.regions(for: groups, in: size).map(\.id) == [development.id])
        let grid = try #require(partial.arrangedInGrid(panes + [release.id], groups: groups, in: size))
        #expect(grid.regions(for: groups, in: size).isEmpty)
        let legacy = try PropertyListDecoder().decode(WorkspaceCanvasLayout.self, from: PropertyListEncoder().encode(grid))
        #expect(legacy.outlinedGroups == nil)
    }

    @Test func outlineFollowsManualEditsWithoutEnclosingOtherTasks() throws {
        var layout = try board(in: size)
        let before = try #require(layout.regions(for: groups, in: size).first)
        layout.frames[panes[2]]?.size.width += 30
        let wider = try #require(layout.regions(for: groups, in: size).first)
        #expect(wider.bounds.width > before.bounds.width)
        layout.frames[panes[4]]?.origin = .zero
        #expect(layout.regions(for: groups, in: size).isEmpty)
    }
}
