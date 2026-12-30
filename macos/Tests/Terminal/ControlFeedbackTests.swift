import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct ControlFeedbackTests {
    @Test func framedIconsRespondAcrossTheirLabelWithoutTakingAdjacentClicks() throws {
        var actions: [String] = []
        let host = NSHostingView(rootView: HStack(spacing: 4) {
            Button { actions.append("search") } label: {
                Image(systemName: "magnifyingglass").frame(width: 24, height: 24)
            }
            Capsule().fill(Color.gray).frame(width: 48, height: 24)
                .contentShape(Capsule())
                .feedbackButton(cornerRadius: 12) { actions.append("keys") }
        }.buttonStyle(.feedback))
        let window = show(host)
        defer { window.close() }
        let size = host.intrinsicContentSize

        func click(_ x: CGFloat, _ y: CGFloat, expecting expected: [String]) throws {
            actions.removeAll()
            try send(.leftMouseDown, in: host, x: x, y: y)
            #expect(actions.isEmpty)
            #expect(host.intrinsicContentSize == size)
            try send(.leftMouseUp, in: host, x: x, y: y)
            #expect(actions == expected, "Unexpected action at (\(x), \(y))")
        }

        try click(3, 12, expecting: ["search"])
        try click(12, 2, expecting: ["search"])
        try click(22, 12, expecting: ["search"])
        try click(26, 12, expecting: []) // Gap between controls.
        try click(30, 2, expecting: []) // Outside the capsule's rounded end.
        try click(30, 12, expecting: ["keys"])
    }

    @Test func resetZoomUsesTheAccessoryButtonWidthButNotItsTrailingInset() throws {
        let model = TerminalWindow.ViewModel()
        model.isSurfaceZoomed = true
        var resets = 0
        let host = NSHostingView(rootView: TerminalWindow.ResetZoomAccessoryView(viewModel: model) { resets += 1 })
        let window = show(host)
        defer { window.close() }
        for column in [CGFloat(1), 19, 24] {
            resets = 0
            try send(.leftMouseDown, in: host, x: column, y: 14)
            try send(.leftMouseUp, in: host, x: column, y: 14)
            #expect(resets == (column < 20 ? 1 : 0))
        }
    }

    @Test(arguments: [false, true])
    func titlebarButtonsHighlightOnlyThePressedControl(disabled: Bool) throws {
        let model = TerminalSidebarModel()
        let store = TerminalThemeStore(defaults: .standard, supportsLiquidGlass: false)
        let host = NSHostingView(rootView: TerminalDisplayOptions(model: model, store: store)
            .disabled(disabled)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let window = show(host)
        defer { window.close() }
        let size = host.intrinsicContentSize
        let stride = TerminalDisplayOptions.buttonSize.width + TerminalDisplayOptions.buttonSpacing
        // Sample inside each button but outside its glyph. Dimming only the
        // symbol leaves the rest of the hit area indistinguishable.
        let columns = [CGFloat(4), stride + 4]
        let idle = try sample(host, at: columns)
        for index in columns.indices {
            let column = CGFloat(index) * stride + 3
            let movement = try mouseEvent(.mouseMoved, in: host, x: column)
            // Drive the hosting view's tracking area without moving the user's pointer.
            host.mouseEntered(with: movement)
            host.mouseMoved(with: movement)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
            let hover = try sample(host, at: columns)
            #expect(host.intrinsicContentSize == size)
            try send(.leftMouseDown, in: host, x: column)
            let pressed = try sample(host, at: columns)
            #expect(host.intrinsicContentSize == size)
            if disabled {
                #expect(hover == idle)
                #expect(pressed == idle)
            } else {
                #expect(idle[index] > hover[index] && hover[index] > pressed[index])
                #expect(hover[1 - index] == idle[1 - index])
                #expect(idle[index] - pressed[index] > 0.1)
                #expect(pressed[1 - index] == idle[1 - index])
            }
            try send(.leftMouseDragged, in: host, x: size.width + 50)
            try send(.leftMouseUp, in: host, x: size.width + 50)
            host.mouseExited(with: movement)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            #expect(try sample(host, at: columns) == idle)
            #expect(!model.showsDisplayOptions)
        }
    }

    @Test func selectedTabStillRespondsWithoutMovingItsEdge() throws {
        let model = TerminalSidebarModel()
        model.current.title = "Build"
        model.showWindowTabs()
        let host = NSHostingView(rootView: TerminalSidebarView(model: model)
            .frame(width: model.layoutWidth, height: 200)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        let window = show(host)
        defer { window.close() }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.22))
        let centerY = TerminalSidebarModel.inset + 8 + 24
        let edge = TerminalSidebarModel.inset + 8
        let columns = [edge - 2, edge + 100]
        let idle = try sample(host, at: columns, y: centerY)
        try send(.leftMouseDown, in: host, x: edge + 1, y: centerY)
        let pressed = try sample(host, at: columns, y: centerY)
        #expect(pressed[0] == idle[0])
        #expect(abs(pressed[1] - idle[1]) > 0.08)
        try send(.leftMouseUp, in: host, x: edge + 1, y: centerY)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        #expect(try sample(host, at: columns, y: centerY) == idle)
    }

    @Test func switchingTitlesPreservesControlWidth() {
        func button(_ alternate: Bool) -> some View {
            Button {} label: {
                StableButtonTitle(title: "Preview", alternate: "Hide Preview", showAlternate: alternate)
            }
        }
        let host = NSHostingView(rootView: button(false))
        let original = host.intrinsicContentSize
        host.rootView = button(true)
        #expect(host.intrinsicContentSize == original)
        #expect(original.width >= NSHostingView(rootView: Button("Hide Preview") {}).intrinsicContentSize.width)
    }

    @Test(arguments: [CGFloat(300), 450, 768, 1440])
    func serviceLabelsAndGapsShareOneRowTarget(width: CGFloat) throws {
        let model = TerminalSidebarModel()
        let row = WorkspaceServiceRow(
            id: .instance(UUID()), project: nil, name: "Sample", state: .stopped, command: nil,
            run: nil, target: nil, source: nil, processes: [], started: nil, reason: nil
        )
        let host = NSHostingView(rootView: WorkspaceServiceTableRow(
            model: model, row: row, width: width, protected: false, selected: false
        ).frame(width: width))
        let window = show(host)
        defer { window.close() }

        for column in [2, 15, 60, width / 2, width - 135, width - 85, width - 45] {
            model.servicePage.selected = nil
            try send(.leftMouseDown, in: host, x: column)
            #expect(model.servicePage.selected == nil)
            try send(.leftMouseUp, in: host, x: column)
            #expect(model.servicePage.selected == row.id, "Missed column \(column)")
        }
    }

    private func show<Content>(_ host: NSHostingView<Content>) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -3000, y: -3000), size: host.intrinsicContentSize),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func send(_ type: NSEvent.EventType, in host: NSView, x: CGFloat, y: CGFloat? = nil) throws {
        let event = try mouseEvent(type, in: host, x: x, y: y)
        host.window?.sendEvent(event)
    }

    private func mouseEvent(_ type: NSEvent.EventType, in host: NSView, x: CGFloat, y: CGFloat? = nil) throws -> NSEvent {
        let window = try #require(host.window)
        let point = host.convert(CGPoint(x: x, y: y ?? host.bounds.midY), to: nil)
        return try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
    }

    private func sample(_ host: NSView, at columns: [CGFloat], y: CGFloat? = nil) throws -> [CGFloat] {
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        return try columns.map { column in
            let color = try #require(bitmap.colorAt(x: Int(column * scale), y: Int((y ?? host.bounds.midY) * scale)))
            return color.redComponent
        }
    }
}
