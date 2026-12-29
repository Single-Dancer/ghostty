import AppKit
import Testing
@testable import Ghostty

struct WorkspacePendingPanelTests {
    @MainActor
    @Test func windowShadowFollowsTheRoundedPanelBackground() throws {
        let panel = WorkspacePendingPanel()
        let frame = NSRect(x: 0, y: 0, width: 374, height: panel.state.idealHeight)
        let window = WorkspacePendingWindow(frame: frame, controller: panel)
        defer { window.close() }

        let layer = try #require(window.contentView?.layer)
        #expect(window.hasShadow)
        #expect(layer.masksToBounds)
        #expect(layer.cornerRadius > 0)
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = try #require(window.contentView as? NSGlassEffectView)
            #expect(layer.cornerRadius == glass.cornerRadius)
        }
#endif
    }

    @Test func selectionSurvivesReorderingButNeverFollowsAReplacement() throws {
        let first = row()
        let original = row()
        var state = WorkspacePendingPanelState(snapshot: .init(pending: [first, original]))
        state.move(1)
        state.togglePreview()
        let preview = try #require(state.previewID)
        state.acceptPreview("Visible", for: preview)
        state.update(.init(pending: [original, first]))
        #expect(state.selected == original)
        #expect(state.output == "Visible")

        let replacement = row()
        state.update(.init(pending: [replacement, first]))
        state.acceptPreview("Late", for: preview)
        #expect(state.selected == nil)
        #expect(state.previewID == nil)
        #expect(state.output == nil)
        state.update(.init(pending: [first, replacement]))
        #expect(state.selected == nil)
        state.move(1)
        #expect(state.selected == first)
    }

    @Test func successiveRequestsInOneSplitCannotInheritTheSelection() {
        let original = row()
        let second = row(id: original.id)
        let both = row(id: original.id, requests: original.requestIDs.union(second.requestIDs))
        var state = WorkspacePendingPanelState(snapshot: .init(pending: [original]))
        state.update(.init(pending: [both]))
        #expect(state.selected?.requestIDs == original.requestIDs)
        #expect(state.rows == [both])
        state.update(.init(pending: [second]))
        #expect(state.selected == nil)
    }

    @Test func privacySelectionChangeAndReopeningDiscardLatePreviewResults() throws {
        let first = row()
        let other = row()
        let snapshot = WorkspacePendingSnapshot(pending: [first, other])
        var state = WorkspacePendingPanelState(snapshot: snapshot)
        state.togglePreview()
        let initial = try #require(state.previewID)
        state.acceptPreview("Visible", for: initial)
        state.togglePreview()
        state.togglePreview()
        state.acceptPreview("Delayed", for: initial)
        #expect(state.output == nil)
        let reopened = try #require(state.previewID)
        state.acceptPreview("Visible", for: reopened)
        let masked = row(id: first.id, requests: first.requestIDs, hidden: true)
        state.update(.init(pending: [masked, other]))
        state.acceptPreview("Delayed", for: reopened)
        #expect(state.selected == masked)
        #expect(state.previewID == nil)
        #expect(state.output == nil)
        state.togglePreview()
        #expect(state.previewID == nil)
        state.update(snapshot)
        #expect(state.previewID == nil)
        state.togglePreview()
        let latest = try #require(state.previewID)
        state.move(1)
        state.acceptPreview("Delayed", for: latest)
        #expect(state.selected == other)
        #expect(state.previewID == nil)
        #expect(state.output == nil)
    }

    @Test func switchingListsClosesPreviewEvenWhenBothRowsBelongToOneSplit() {
        let pending = row()
        let snoozed = row(id: pending.id, until: .distantFuture)
        var state = WorkspacePendingPanelState(snapshot: .init(pending: [pending], snoozed: [snoozed]))
        state.togglePreview()
        state.toggleSnoozed()
        #expect(state.selected == snoozed)
        #expect(state.previewID == nil)
        state.toggleSnoozed()
        #expect(state.selected == pending)
        state.update(.init())
        state.move(-1)
        state.togglePreview()
        #expect(state.selected == nil)
        #expect(state.previewID == nil)
    }

    @Test func accessibleNameUsesOnlyRedactedFieldsAndMinutePrecision() throws {
        let now = Date()
        let label = WorkspacePendingLabel(
            tool: "Claude Code", title: "Private task", project: "Private folder", anonymousNumber: 7
        )
        let item = try #require(WorkspacePendingRow.make(
            id: UUID(), requests: [.init(kind: .reply, date: now)], label: label
        ))
        let spoken = item.accessibilityLabel(at: now)
        #expect(spoken.contains("Claude Code 7"))
        #expect(!spoken.contains("Private"))
        #expect(spoken.contains(item.statusLabel))
        #expect(item.timeLabel(at: now.addingTimeInterval(59)) == item.timeLabel(at: now))
        #expect(item.timeLabel(at: now.addingTimeInterval(60)) != item.timeLabel(at: now))
    }

    @Test func menuOnlyAnimatesAtTheEmptyBoundary() {
        func transition(_ before: Int, _ after: Int, reduced: Bool = false) -> WorkspacePendingMoon? {
            .transition(from: before, to: after, reduceMotion: reduced)
        }
        #expect(transition(0, 0) == nil)
        #expect(transition(0, 1) == .illuminate)
        #expect(transition(0, 2)?.duration == 1.4)
        #expect(transition(1, 2) == nil)
        #expect(transition(2, 1) == nil)
        #expect(transition(2, 0) == .fade)
        #expect(transition(0, 1, reduced: true) == nil)
        #expect(transition(1, 0, reduced: true) == nil)
    }

    private func row(
        id: UUID = UUID(), requests: Set<UUID> = [UUID()], hidden: Bool = false, until: Date? = nil
    ) -> WorkspacePendingRow {
        .init(id: id, requestIDs: requests, kind: .approval, tool: "Codex", title: hidden ? "Codex 1" : "Task",
              project: nil, isPrivate: hidden, since: .now, requestCount: requests.count, until: until)
    }
}
