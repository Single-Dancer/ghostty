import AppKit
import SwiftUI
import Testing
@testable import Ghostty

struct WorkspaceSessionMotionTests {
    @Test func onlyASingleAdjacentSwapWithinOneActiveListMovesRows() {
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let fourth = UUID()
        let previous = WorkspaceSessionOrder(ids: [first, second], reactivation: 2)
        #expect(WorkspaceSessionOrder(ids: [second, first], reactivation: 2).swappedRows(from: previous) == 0...1)
        #expect(previous.swappedRows(from: previous) == nil)
        #expect(WorkspaceSessionOrder(ids: [second, third], reactivation: 2).swappedRows(from: previous) == nil)
        #expect(WorkspaceSessionOrder(ids: [first, third], reactivation: 2).swappedRows(from: previous) == nil)
        #expect(WorkspaceSessionOrder(ids: [second], reactivation: 2).swappedRows(from: previous) == nil)
        #expect(WorkspaceSessionOrder(ids: [second, first], reactivation: 3).swappedRows(from: previous) == nil)
        let inactive = WorkspaceSessionOrder(ids: [second, first], reactivation: nil)
        #expect(inactive.swappedRows(from: previous) == nil)
        #expect(WorkspaceSessionOrder(ids: [first, second], reactivation: nil).swappedRows(from: inactive) == nil)

        let split = WorkspaceSessionOrder(ids: [first, second, third], reactivation: 2)
        #expect(WorkspaceSessionOrder(ids: [third, first, second], reactivation: 2).swappedRows(from: split) == nil)
        #expect(WorkspaceSessionOrder(ids: [second, third, first], reactivation: 2).swappedRows(from: split) == nil)
        #expect(WorkspaceSessionOrder(ids: [third, second, first], reactivation: 2).swappedRows(from: split) == nil)

        let pairs = WorkspaceSessionOrder(ids: [first, second, third, fourth], reactivation: 2)
        #expect(WorkspaceSessionOrder(ids: [second, first, fourth, third], reactivation: 2).swappedRows(from: pairs) == nil)

        let list = WorkspaceSessionOrder(ids: (0..<64).map { _ in UUID() }, reactivation: 2)
        for index in list.ids.indices.dropLast() {
            var swapped = list.ids
            swapped.swapAt(index, index + 1)
            #expect(WorkspaceSessionOrder(ids: swapped, reactivation: 2).swappedRows(from: list) == index...(index + 1))
        }
    }

    @Test(arguments: [CGFloat(0), 1, 2])
    func crossingRowsPreserveTheSelectionAndNeverShowBothLabels(selectedIndex: CGFloat) {
        var up = WorkspaceSessionPosition(index: 0, stride: 43, selectedIndex: selectedIndex, swappedRows: 0...1)
        var down = WorkspaceSessionPosition(index: 1, stride: 43, selectedIndex: selectedIndex, swappedRows: 0...1)
        #expect(up.rowOpacity == 1 && down.rowOpacity == 1)
        up.animatableData = 0.5
        down.animatableData = 0.5
        #expect(up.rowOpacity == (selectedIndex == 0 ? 1 : 0))
        #expect(down.rowOpacity == (selectedIndex == 0 ? 0 : 1))
        up.animatableData = 1
        down.animatableData = 0
        #expect(up.rowOpacity == 1 && down.rowOpacity == 1)
    }

    @Test func interruptedSwapOnlyMovesRowsWithinTheNewPair() {
        // A B C -> A C B -> C A B before the first spring settles.
        var trailing = WorkspaceSessionPosition(index: 2, stride: 43, selectedIndex: 0, swappedRows: 0...1)
        trailing.animatableData = 1.4
        #expect(trailing.displayedIndex == 2)
        #expect(trailing.rowOpacity == 1)

        var moving = WorkspaceSessionPosition(index: 0, stride: 43, selectedIndex: 0, swappedRows: 0...1)
        moving.animatableData = 1.6
        #expect(moving.displayedIndex == 1)
        moving.animatableData = 0.4
        #expect(moving.displayedIndex == 0.4)

        var restored = WorkspaceSessionPosition(index: 0, stride: 43, selectedIndex: 0, swappedRows: nil)
        restored.animatableData = 0.4
        #expect(restored.displayedIndex == 0)
    }

    private struct Session: Identifiable {
        let id = UUID()
    }

    @MainActor
    @Test func inactiveListSwapsHitTargetsImmediatelyAndHighlightNeverIntercepts() throws {
        let model = TerminalSidebarModel()
        let first = Session()
        let second = Session()
        let height = WorkspaceMetrics(size: .medium).sessionHeight
        var hits = [UUID]()
        func list(_ entries: [Session]) -> some View {
            WorkspaceSessionList(entries, model: model, selection: second.id) { entry, selected in
                Button { hits.append(entry.id) } label: {
                    Color.clear.frame(width: 160, height: height)
                        .contentShape(Rectangle())
                        .anchorPreference(key: WorkspaceSessionSelection.self, value: .bounds) { selected ? $0 : nil }
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        let host = NSHostingView(rootView: list([first, second]).environment(\.sidebarRowSize, .medium))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.intrinsicContentSize),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        for entries in [[first, second], [second, first], [first, second]] {
            host.rootView = list(entries).environment(\.sidebarRowSize, .medium)
            host.layoutSubtreeIfNeeded()
            let point = host.convert(CGPoint(x: 50, y: height / 2), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                window.sendEvent(event)
            }
        }
        #expect(hits == [first.id, second.id, first.id])
    }
}
