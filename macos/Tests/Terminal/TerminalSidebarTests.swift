import AppKit
import SwiftUI
import Testing
@testable import Ghostty

struct TerminalSidebarTests {
    @Test func directoryShowsOnlyTheLastComponent() {
        #expect(TerminalSidebarTab.directoryName(nil) == nil)
        #expect(TerminalSidebarTab.directoryName("") == nil)
        #expect(TerminalSidebarTab.directoryName("/") == "/")
        #expect(TerminalSidebarTab.directoryName("/Users/test/目录 有空格/") == "目录 有空格")
    }

    @Test func cpuUsesBusyTimeBetweenSamples() {
        typealias Ticks = TerminalResources.Ticks
        let start = Ticks(user: 100, system: 20, idle: 1000, nice: 2)
        let end = Ticks(user: 110, system: 27, idle: 1080, nice: 5)
        #expect(end.usage(since: start) == 20)
        #expect(start.usage(since: start) == nil)
    }

    @Test func cpuHandlesCounterWrap() {
        let start = TerminalResources.Ticks(user: .max - 1, system: 5, idle: 8, nice: 0)
        let end = TerminalResources.Ticks(user: 1, system: 5, idle: 9, nice: 0)
        #expect(end.usage(since: start) == 75)
    }

    @Test func compactReadingsDistinguishZeroFromMissingData() {
        #expect(TerminalResources.capacity(nil) == "—")
        #expect(TerminalResources.capacity(0) == "0G")
        #expect(TerminalResources.capacity(13 << 30) == "13G")
        #expect(TerminalResources.capacity(2 << 40) == "2.0T")
    }

    @MainActor
    @Test(arguments: [(14, 36), (128, 615)])
    func fullCPUReadingFitsInSidebar(memoryGiB: UInt64, diskGiB: UInt64) {
        let readings = SidebarResourceBar.readings(cpu: 100, memory: memoryGiB << 30, disk: diskGiB << 30)
        let host = NSHostingView(rootView: readings)
        #expect(host.intrinsicContentSize.width <= TerminalSidebarModel.width)
    }

    @MainActor
    @Test func visibilityBeforeAttachingToWindow() {
        let first = TerminalSidebarModel()
        let second = TerminalSidebarModel()
        #expect(first.layoutWidth == 172)
        first.setVisible(false)
        #expect(first.layoutWidth == 0)
        #expect(second.isVisible)
    }

    @MainActor
    @Test func defaultSizeTracksSidebarVisibilityWithoutChangingTerminalColumns() {
        let sidebar = TerminalSidebarModel()
        let container = TerminalViewContainer { Color.clear.frame(width: 1, height: 1) }
        let terminal = NSSize(width: 800, height: 480)
        container.initialContentSize = terminal
        #expect(container.intrinsicContentSize == terminal)
        container.sidebar = sidebar
        #expect(container.intrinsicContentSize == NSSize(width: 972, height: 480))
        sidebar.setVisible(false)
        #expect(container.intrinsicContentSize == terminal)
        sidebar.setVisible(true)
        #expect(container.intrinsicContentSize == NSSize(width: 972, height: 480))
    }

    @MainActor
    @Test func hiddenSidebarSurvivesWindowRestorationWithSplits() throws {
        typealias State = TerminalRestorableState.InternalState<MockView>
        let (tree, left, right) = try SplitTreeTests.makeHorizontalSplit()
        let original = State(
            focusedSurface: right.id.uuidString,
            surfaceTree: tree,
            effectiveFullscreenMode: nil,
            tabColor: nil,
            titleOverride: "代码审查",
            sidebarVisible: false
        )
        let data = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(State.self, from: data)
        #expect(restored.sidebarVisible == false)
        #expect(restored.titleOverride == "代码审查")
        #expect(restored.focusedSurface == right.id.uuidString)
        #expect(restored.surfaceTree.map(\.id) == [left.id, right.id])
    }
}
