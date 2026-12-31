import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceActiveSessionMotionTests {
    private struct Session: Identifiable {
        let id = UUID()
    }

    @Test func adjacentSwapKeepsClicksAndHighlightOnTheVisibleSelection() throws {
        let model = TerminalSidebarModel()
        model.showWindowTabs()
        try #require(!model.tabs.isEmpty)
        let first = Session()
        let second = Session()
        let height = WorkspaceMetrics(size: .medium).sessionHeight
        var hits = [UUID]()
        func list(_ entries: [Session]) -> some View {
            WorkspaceSessionList(entries, model: model, selection: first.id) { entry, selected in
                Button { hits.append(entry.id) } label: {
                    Color.clear.frame(width: 160, height: height)
                        .overlay { if selected { Color.black.frame(width: 20) } }
                        .contentShape(Rectangle())
                        .anchorPreference(key: WorkspaceSessionSelection.self, value: .bounds) { selected ? $0 : nil }
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
            .accentColor(.black)
            .background(Color.white)
        }

        let host = NSHostingView(rootView: list([first, second]).environment(\.sidebarRowSize, .medium))
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -3000, y: -3000), size: host.intrinsicContentSize),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        // AppKit ignores mouse events until the window is ordered in.
        window.orderBack(nil)

        func click(_ y: CGFloat) throws {
            let point = host.convert(CGPoint(x: host.bounds.width / 4, y: y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                window.sendEvent(event)
            }
        }

        let start = try selection(in: host)
        #expect(start == 0..<height)
        let destination = host.bounds.height - height
        host.rootView = list([second, first]).environment(\.sidebarRowSize, .medium)
        var row = try selection(in: host)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            var clickedDuringSwap = false
            for _ in 0..<240 {
                if row.lowerBound >= destination { break }
                // Hit both halves of the moving button. A target fixed at
                // either endpoint would miss one of these two clicks.
                if !clickedDuringSwap, row.lowerBound + 4 < height, row.upperBound - 4 > destination {
                    try click(row.lowerBound + 4)
                    try click(row.upperBound - 4)
                    #expect(hits == [first.id, first.id])
                    clickedDuringSwap = true
                }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
                row = try selection(in: host)
            }
            #expect(clickedDuringSwap)
            hits.removeAll()
        }
        #expect(row == destination..<host.bounds.height)
        try click(height / 2)
        try click(destination + height / 2)
        #expect(hits == [second.id, first.id])
    }

    private func selection(in host: NSView) throws -> Range<CGFloat> {
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsHigh) / host.bounds.height
        func span(x: Int, threshold: CGFloat) throws -> Range<CGFloat> {
            let pixels = (0..<bitmap.pixelsHigh).filter {
                (bitmap.colorAt(x: x, y: $0)?.redComponent ?? 1) < threshold
            }
            let top = try #require(pixels.first)
            let bottom = try #require(pixels.last)
            return CGFloat(top) / scale..<CGFloat(bottom + 1) / scale
        }

        // The opaque center marker follows the button independently of
        // the list's translucent highlight, sampled in a clear column.
        let marker = try span(x: bitmap.pixelsWide / 2, threshold: 0.5)
        let highlight = try span(x: bitmap.pixelsWide / 4, threshold: 0.95)
        #expect(abs(marker.lowerBound - highlight.lowerBound) <= 1)
        #expect(abs(marker.upperBound - highlight.upperBound) <= 1)
        return marker
    }
}
