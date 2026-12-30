import AppKit
import Combine
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceDisclosureMotionTests {
    enum Header {
        case project, group

        var bottom: CGFloat { self == .project ? 28 : 56 }
    }

    @Test(.serialized, arguments: [(Header.project, Header.project), (.group, .group), (.project, .group)])
    func interruptWhileOpening(_ first: Header, _ second: Header) throws {
        let trace = Trace(collapsed: first)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 560),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        let host = NSHostingView(rootView: Sidebar(trace: trace))
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            trace.actions.removeAll()
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        let click = try #require(trace.actions[first])
        #expect(trace.edges.last == first.bottom)
        click()

        // A hidden window has no reliable display link. Pump SwiftUI's
        // run-loop observers between layouts without yielding the whole
        // braking phase to another test on the main actor.
        var interruption: Int?
        for _ in 0..<240 {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            if interruption == nil, let edge = trace.edges.last, edge > second.bottom + 4 {
                let reverse = try #require(trace.actions[second])
                interruption = trace.edges.count - 1
                reverse()
            }
            if interruption != nil && trace.edges.last == second.bottom { break }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
        }

        let turn = try #require(interruption)
        let edges = trace.edges
        #expect(trace.collapsed == second)
        #expect(edges.last == second.bottom)
        #expect(trace.projectTops == [0])
        #expect(trace.groupTops == [Header.project.bottom])
        #expect(trace.sessionTops == [Header.group.bottom])

        let expanded = Header.group.bottom + 11 * 40
        if trace.reduceMotion {
            #expect(Set(edges) == [first.bottom, expanded, second.bottom])
            return
        }

        // Keep moving briefly, then return through intermediate positions.
        // Restarting from rest or snapping to either endpoint fails this.
        let peak = try #require(edges[turn...].max())
        #expect(peak < expanded)
        #expect(peak > edges[turn] + 1)
        #expect(hasReturnFrame(edges, after: turn, peak: peak, target: second.bottom))

        // One initial build and at most one refresh per click, regardless
        // of the number of intermediate heights presented by the spring.
        if Set(edges.dropFirst().dropLast()).count > 6 {
            #expect(trace.builds[.project, default: 0] <= 3)
            #expect(trace.builds[.group, default: 0] <= 3)
        }
    }

    @Test func returnFrameMustFollowTheLastPeak() {
        func returnsGradually(_ edges: [CGFloat]) -> Bool {
            hasReturnFrame(edges, after: 1, peak: 80, target: 28)
        }

        #expect(!returnsGradually([28, 40, 60, 80, 28]))
        #expect(returnsGradually([28, 40, 60, 80, 50, 28]))
        #expect(!returnsGradually([28, 40, 80, 60, 80, 28]))
        #expect(returnsGradually([28, 40, 80, 80, 35, 28]))
        #expect(!returnsGradually([28, 40, 80, 28, 60, 28]))
    }

    private func hasReturnFrame(_ edges: [CGFloat], after turn: Int, peak: CGFloat, target: CGFloat) -> Bool {
        guard let lastPeak = edges[turn...].lastIndex(of: peak) else { return false }
        let descent = edges[(lastPeak + 1)...].prefix { $0 > target }
        return descent.contains { $0 < peak && abs($0 - edges[turn]) > 0.5 }
    }

    private final class Trace: ObservableObject {
        @Published var collapsed: Header?
        var reduceMotion = false
        var actions: [Header: () -> Void] = [:]
        var edges: [CGFloat] = []
        var builds: [Header: Int] = [:]
        var projectTops: Set<CGFloat> = []
        var groupTops: Set<CGFloat> = []
        var sessionTops: Set<CGFloat> = []

        init(collapsed: Header) {
            self.collapsed = collapsed
        }
    }

    private struct Sidebar: View {
        @ObservedObject var trace: Trace
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            VStack(spacing: 0) {
                disclosure(.project) {
                    disclosure(.group) {
                        Text("First session").frame(height: 40)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("sidebar")).minY } action: {
                                trace.sessionTops.insert($0)
                            }
                        ForEach(0..<10) { _ in Text("Session").frame(height: 40) }
                    }
                }
                Text("Next project").frame(height: 28)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("sidebar")).minY } action: {
                        trace.edges.append($0)
                    }
            }
            .frame(width: 240, height: 560, alignment: .top)
            .coordinateSpace(name: "sidebar")
        }

        private func disclosure(_ header: Header, @ViewBuilder rows: @escaping () -> some View) -> some View {
            WorkspaceDisclosure(target: nil, collapsed: trace.collapsed == header, spacing: 0, hasRows: true) {
                header == .project ? 12 : 11
            } toggle: {
                trace.collapsed = trace.collapsed == header ? nil : header
            } header: { click in
                Text(header == .project ? "Project" : "Group").frame(height: 28)
                    .onAppear {
                        // Two queued clicks may reach the same rendered header.
                        trace.reduceMotion = reduceMotion
                        trace.actions[header] = click
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("sidebar")).minY } action: { top in
                        if header == .project {
                            trace.projectTops.insert(top)
                        } else {
                            trace.groupTops.insert(top)
                        }
                    }
            } rows: {
                trace.builds[header, default: 0] += 1
                return rows()
            }
        }
    }
}
