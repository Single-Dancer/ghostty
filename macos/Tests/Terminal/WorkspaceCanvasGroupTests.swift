import AppKit
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceCanvasGroupTests {
    @Test func groupedPackingPreservesFixedPanesAndManualSizes() throws {
        let first = UUID(), second = UUID(), another = UUID(), note = UUID(), fixed = UUID()
        let batches = [WorkspaceCanvasGroup(members: [first, second], note: note), .init(members: [another]), .init(members: [fixed])]
        let ids = batches.flatMap(\.ids)
        var layout = WorkspaceCanvasLayout()
        layout.reconcile([], groups: [], width: 960)
        #expect(layout.frames.isEmpty)
        layout.reconcile(ids, groups: batches, width: 960)
        #expect(layout.frames[second]?.minY == layout.frames[first]?.minY)
        #expect(layout.frames[note]?.minY == layout.frames[first]?.minY)
        #expect(layout.frames[another]?.minY != layout.frames[first]?.minY)
        #expect(layout.frames[another]?.minY != layout.frames[fixed]?.minY)
        let custom = CGSize(width: 499, height: 337)
        layout.frames[first]?.size = custom
        layout.resized.insert(first)
        layout.frames[fixed]?.origin = .init(x: 512, y: 10)
        let before = layout
        let targets = [first, second, another]
        for grid in [false, true] {
            layout = before
            let groups = grid ? [] : batches
            layout.arrange(targets, groups: groups, width: 960)
            let once = layout
            layout.arrange(targets, groups: groups, width: 960)
            #expect(layout == once)
            #expect(layout.frames[first]?.size == custom)
            #expect(layout.resized == [first])
            #expect(layout.frames[note] == before.frames[note])
            #expect(layout.frames[fixed] == before.frames[fixed])
            for id in targets {
                let rect = try #require(layout.frames[id])
                #expect(!layout.frames.contains(where: { $0.key != id && $0.value.intersects(rect) }))
            }
        }
    }

    @Test func gridSnapshotAndCameraStayPutWhenMembershipChanges() throws {
        let existing = (0..<5).map { _ in UUID() }
        var grid = WorkspaceCanvasLayout()
        grid.reconcile(existing)
        grid.center = .init(x: -17, y: 34)
        grid.scale = 0.73
        let encoded = try PropertyListEncoder().encode(grid)
        var restored = try PropertyListDecoder().decode(WorkspaceCanvasLayout.self, from: encoded)
        var groups = [WorkspaceCanvasGroup(members: Array(existing.prefix(2))), .init(members: Array(existing.dropFirst(2)))]
        restored.reconcile(existing, groups: groups, width: 390)
        #expect(restored == grid)
        let extra = UUID()
        groups[0] = .init(members: Array(existing.prefix(2)) + [extra])
        restored.reconcile(existing + [extra], groups: groups, width: 390)
        let rect = try #require(restored.frames[extra])
        #expect(!grid.frames.values.contains(where: rect.intersects))
        #expect(restored.frames.filter { $0.key != extra } == grid.frames)
        restored.reconcile(existing, width: 390)
        #expect(restored == grid)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func collapsedSameNameGroupsDoNotMerge() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        let location = WorkspaceLocation(tab: 1, split: nil)
        func entry(_ project: UUID?, _ group: UUID?) -> WorkspaceSection.Entry {
            var config = Ghostty.SurfaceConfiguration()
            config.workspaceSession = .init(projectID: project, groupID: group)
            config.workingDirectory = "/dev/null"
            config.initialInput = ""
            return .init(surface: Ghostty.SurfaceView(handle, baseConfig: config), location: location)
        }
        let sections = ["A", "B"].map { name in
            let group = WorkspaceTaskGroup(id: UUID(), name: "QA", isCollapsed: true, note: name)
            let project = WorkspaceProject(id: UUID(), directory: URL(fileURLWithPath: "/dev/null"),
                                           name: name, isCollapsed: true, groups: [group])
            return WorkspaceSection(project: project, entries: [entry(project.id, nil), entry(project.id, group.id)])
        }
        let groups = sections.flatMap(\.canvasGroups)
        #expect(groups.count == 4)
        #expect(groups[0].note != groups[2].note)
        for (index, section) in sections.enumerated() {
            #expect(groups[index * 2].members == [section.entries[1].id])
            #expect(groups[index * 2 + 1].members == [section.entries[0].id])
            #expect(groups[index * 2 + 1].note == nil)
        }
        let orphan = sections[0].entries[0]
        let ungrouped = WorkspaceSection(project: nil, entries: [orphan])
        #expect(ungrouped.canvasGroups.first?.members == [orphan.id])
    }
}

extension WorkspaceCanvasGroupTests {
    @Test func groupNotesMoveOnceAndPartialActionsLeaveThemFixed() throws {
        let first = UUID(), second = UUID(), note = UUID(), solo = UUID(), soloNote = UUID()
        let groups = [WorkspaceCanvasGroup(members: [first, second], note: note), .init(members: [solo], note: soloNote)]
        var layout = WorkspaceCanvasLayout()
        layout.reconcile(groups.flatMap(\.ids), groups: groups, width: 960)
        layout.frames[note]?.origin = .init(x: 1220, y: -94)
        let initial = try #require(layout.frames[note])
        for selection: Set<UUID> in [[first, second], [first, second, note]] {
            let moving = WorkspaceCanvasGroup.movingIDs(selection, in: groups)
            #expect(moving == [first, second, note])
            let moved = layout.move(moving, anchor: first, delta: .init(width: 80, height: -34), snap: false)
            #expect(moved.layout.frames[note] == initial.offsetBy(dx: 80, dy: -34))
            #expect(moved.layout.frames[soloNote] == layout.frames[soloNote])
        }
        #expect(WorkspaceCanvasGroup.movingIDs([first, solo], in: groups) == [first, solo])
        #expect(WorkspaceCanvasGroup.movingIDs([solo, soloNote], in: groups) == [solo, soloNote])
        layout.arrange([first, second], groups: groups, width: 960)
        #expect(layout.frames[note] == initial)
        let extra = UUID()
        let expanded = [WorkspaceCanvasGroup(members: [first, second, extra], note: note), groups[1]]
        layout.reconcile(expanded.flatMap(\.ids), groups: expanded, width: 960)
        let incoming = try #require(layout.frames[extra])
        #expect(layout.frames[note] == initial)
        #expect(!incoming.intersects(initial))
        layout.reconcile(groups[1].ids, groups: [groups[1]], width: 960)
        #expect(layout.frames[note] == nil)
    }
}
