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
            func arrange() throws {
                if grid {
                    layout = try #require(layout.arrangedInGrid(targets, in: .init(width: 960, height: 600)))
                } else {
                    layout = arranged(layout, groups: batches, in: .init(width: 960, height: 600), targets: targets)
                }
            }
            try arrange()
            let once = layout
            try arrange()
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

        let named = [groups[0], groups[2]]
        let size = CGSize(width: 1204, height: 725)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(named.flatMap(\.ids))
        let packed = arranged(initial, groups: named, in: size)
        let first = packed.screen(try #require(packed.frames[named[0].members[0]]), in: size)
        let second = packed.screen(try #require(packed.frames[named[1].members[0]]), in: size)
        // The first heading must fit and the second must clear the preceding outline.
        #expect(first.minY >= 48)
        #expect(second.minY - first.maxY > 48 + 14)
        #expect(second.maxY + 14 <= size.height)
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
        layout = arranged(layout, groups: groups, in: .init(width: 960, height: 600), targets: [first, second])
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

extension WorkspaceCanvasGroupTests {
    private func arranged(
        _ layout: WorkspaceCanvasLayout, groups: [WorkspaceCanvasGroup], in size: CGSize, targets: [UUID]? = nil
    ) -> WorkspaceCanvasLayout {
        let ids = targets ?? groups.flatMap(\.ids)
        guard var result = layout.packed(Set(ids), groups: groups, in: size) else { return layout }
        result.fit(in: size, groups: groups)
        return result
    }

    @Test func shortCardsStackBesideTallCardAtPreviewScale() throws {
        let tall = UUID(), upper = UUID(), lower = UUID()
        let groups = [WorkspaceCanvasGroup(members: [tall, upper, lower])]
        let size = CGSize(width: 760, height: 480)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(groups[0].ids)
        initial.frames[tall]?.size.height = 576
        initial.resized.insert(tall)
        let result = arranged(initial, groups: groups, in: size)
        #expect(result.frames[upper]?.origin == CGPoint(x: 488, y: 0))
        #expect(result.frames[lower]?.origin == CGPoint(x: 488, y: 302))
        #expect(result.center == CGPoint(x: 474, y: 288))
        #expect(abs(result.scale - 0.75) < 0.000001)
        let minimum = WorkspaceCanvasInline.minimumCardSize
        for id in groups[0].ids {
            let frame = try #require(result.frames[id])
            let screen = result.screen(frame, in: size)
            #expect(screen.width >= minimum.width && screen.height >= minimum.height)
        }
        #expect(result.resized == [tall])
        #expect(arranged(result, groups: groups, in: size) == result)
    }

    @Test func onlySameGroupCanBackfillAboveSpanningCard() throws {
        let tall = UUID(), upper = UUID(), wide = UUID(), last = UUID()
        let ids = [tall, upper, wide, last]
        let size = CGSize(width: 960, height: 900)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(ids)
        initial.frames[tall]?.size.height = 576
        initial.frames[wide]?.size.width = 948
        initial.resized = [tall, wide]
        let result = arranged(initial, groups: [.init(members: ids)], in: size)
        #expect(result.frames[last]?.origin == CGPoint(x: 488, y: 302))
        #expect(result.frames[wide] == CGRect(x: 0, y: 604, width: 948, height: 274))
        #expect(result.center == CGPoint(x: 474, y: 439))
        #expect(abs(result.scale - 912.0 / 948) < 0.000001)

        let separate = arranged(initial, groups: [.init(members: [tall, upper, wide]), .init(members: [last])], in: size)
        let edges = [tall, upper, wide].compactMap { separate.frames[$0]?.maxY }
        let bottom = try #require(edges.max())
        let next = try #require(separate.frames[last])
        #expect(next.minY == bottom + 28)
    }

    @Test func partialPackingUsesWorkspaceOrderAndFitsFixedNotes() throws {
        let first = UUID(), large = UUID(), fixed = UUID(), note = UUID(), next = UUID()
        let groups = [WorkspaceCanvasGroup(members: [first, fixed, large], note: note), .init(members: [next])]
        let targets = [next, large, first]
        let size = CGSize(width: 940, height: 640)
        let initial = WorkspaceCanvasLayout(frames: [
            first: CGRect(x: -700, y: -500, width: 240, height: 140),
            large: CGRect(x: 1000, y: 1000, width: 840, height: 420),
            fixed: CGRect(x: -450, y: -520, width: 350, height: 280),
            note: CGRect(x: -800, y: 1600, width: 340, height: 232),
            next: CGRect(x: 0, y: 0, width: 460, height: 274)
        ], resized: [first, large, fixed])
        let result = arranged(initial, groups: groups, in: size, targets: targets)
        // The distant note fixes the scale. Starting below leaves narrower bounds.
        #expect(result.frames[first]?.origin == CGPoint(x: -700, y: -212))
        #expect(result.center.x == -330)
        #expect(result.frames[fixed] == initial.frames[fixed])
        #expect(result.frames[note] == initial.frames[note])
        #expect(result.resized == initial.resized)
        #expect(abs(result.scale - 592.0 / 2352) < 0.000001)
        #expect(arranged(initial, groups: groups, in: size, targets: targets.reversed()) == result)
        #expect(arranged(result, groups: groups, in: size, targets: targets) == result)
        for id in targets {
            let frame = try #require(result.frames[id])
            #expect(frame.size == initial.frames[id]?.size)
            for (other, obstacle) in result.frames where other != id {
                #expect(!frame.insetBy(dx: -28, dy: -28).intersects(obstacle))
            }
        }
    }
}

extension WorkspaceCanvasGroupTests {
    @Test func fullScalePrefersSmallerBoundsThenNarrowerPacking() {
        let first = UUID(), second = UUID()
        let groups = [WorkspaceCanvasGroup(members: [first, second])]
        let size = CGSize(width: 1440, height: 900)
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(groups[0].ids)
        // For landscape cards, a vertical gutter wastes less area than a horizontal one.
        let landscape = arranged(initial, groups: groups, in: size)
        #expect(landscape.scale == 1)
        #expect(landscape.frames[second]?.origin == CGPoint(x: 488, y: 0))
        for id in groups[0].ids { initial.frames[id]?.size = CGSize(width: 300, height: 300) }
        let square = arranged(initial, groups: groups, in: size)
        #expect(square.scale == 1)
        #expect(square.frames[second]?.origin == CGPoint(x: 0, y: 328))
    }

    @Test func narrowViewportStillFitsAnOversizedCardAndIgnoresEmptyRequests() {
        let id = UUID()
        let group = WorkspaceCanvasGroup(members: [id])
        let frame = CGRect(x: -40, y: 280, width: 4096, height: 2160)
        let initial = WorkspaceCanvasLayout(frames: [id: frame], resized: [id], scale: 0.5)
        let narrow = CGSize(width: 32, height: 640)
        #expect(arranged(initial, groups: [group], in: .zero) == initial)
        #expect(arranged(initial, groups: [group], in: narrow, targets: []) == initial)
        let result = arranged(initial, groups: [group], in: narrow)
        #expect(result.frames[id] == CGRect(origin: .zero, size: frame.size))
        #expect(result.scale == 1.0 / 4096)
    }

    @Test func mixedCardsAndNotesKeepTheirDimensionsAndGroupBoundaries() throws {
        let ids = (0..<16).map { _ in UUID() }
        let groups = [
            WorkspaceCanvasGroup(members: Array(ids[0..<7]), note: ids[7]),
            .init(members: Array(ids[8..<15]), note: ids[15])
        ]
        var initial = WorkspaceCanvasLayout()
        initial.reconcile(ids, groups: groups, width: 1040)
        initial.frames[ids[0]]?.size = CGSize(width: 240.5, height: 2160)
        initial.frames[ids[3]]?.size = CGSize(width: 1300, height: 140.25)
        initial.frames[ids[7]]?.size = CGSize(width: 365.25, height: 318.5)
        initial.resized = [ids[0], ids[3], ids[7]]
        let size = CGSize(width: 1040, height: 680)
        let result = arranged(initial, groups: groups, in: size)
        #expect(result.frames.mapValues(\.size) == initial.frames.mapValues(\.size))
        #expect(result.resized == initial.resized)
        #expect(result.frames[ids[0]]?.origin == .zero)
        let firstBand = groups[0].ids.compactMap { result.frames[$0] }
        let bottom = firstBand.reduce(CGRect.null) { $0.union($1) }.maxY
        #expect(groups[1].ids.allSatisfy { (result.frames[$0]?.minY ?? 0) >= bottom + 28 })
        for (index, id) in ids.enumerated() {
            let frame = try #require(result.frames[id])
            for other in ids.dropFirst(index + 1) {
                let neighbor = try #require(result.frames[other])
                #expect(!frame.insetBy(dx: -28, dy: -28).intersects(neighbor))
            }
        }
        #expect(arranged(result, groups: groups, in: size) == result)
    }
}
