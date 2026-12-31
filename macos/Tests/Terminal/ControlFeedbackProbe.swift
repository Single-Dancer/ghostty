import AppKit
import Testing

/// Exercise native controls without moving the user's pointer. Keep mouse sequences on
/// the main actor: yielding to a different test mid-press can cancel AppKit tracking.
@MainActor
struct ControlFeedbackProbe {
    let host: NSView

    func show() -> NSWindow {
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

    /// Pump AppKit at least once, including when layout already reports the new size.
    /// A window resize can leave its previous tracking areas active until the next pass.
    func wait(_ description: Comment, until ready: () throws -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        var completed = false
        repeat {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            completed = try ready()
        } while !completed && ProcessInfo.processInfo.systemUptime < deadline
        try #require(completed, description)
    }

    func resize(to width: CGFloat) throws {
        let window = try #require(host.window)
        window.setContentSize(CGSize(width: width, height: host.bounds.height))
        try wait("Expected width \(width) after resizing") {
            host.layoutSubtreeIfNeeded()
            return host.bounds.width == width && host.visibleRect.width == width
        }
    }

    func send(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat? = nil) throws {
        let window = try #require(host.window)
        let event = try mouseEvent(type, x: x, y: y)
        window.sendEvent(event)
    }

    func cancelPress(y: CGFloat? = nil) throws {
        let outside = host.bounds.maxX + 50
        try send(.leftMouseDragged, x: outside, y: y)
        try send(.leftMouseUp, x: outside, y: y)
    }

    func hover(_ inside: Bool, x: CGFloat, y: CGFloat? = nil) throws {
        let movement = try mouseEvent(.mouseMoved, x: x, y: y)
        // NSHostingView ignores synthetic enter/exit events without its own tracking
        // area. Drive its callbacks directly, never dispatch mouseEntered via NSWindow.
        if inside {
            host.mouseEntered(with: movement)
            host.mouseMoved(with: movement)
        } else {
            host.mouseExited(with: movement)
        }
    }

    /// Continue a single pointer visit across controls inside the same host.
    func move(x: CGFloat, y: CGFloat) throws {
        host.mouseMoved(with: try mouseEvent(.mouseMoved, x: x, y: y))
        host.layoutSubtreeIfNeeded()
    }

    private func mouseEvent(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat?) throws -> NSEvent {
        let window = try #require(host.window)
        let point = host.convert(CGPoint(x: x, y: y ?? host.bounds.midY), to: nil)
        return try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
    }

    func snapshot(in rect: CGRect) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: rect))
        host.cacheDisplay(in: rect, to: bitmap)
        return bitmap
    }

    func changedBounds(from idle: NSBitmapImageRep, to pressed: NSBitmapImageRep) throws -> CGRect {
        try #require(idle.pixelsWide == pressed.pixelsWide && idle.pixelsHigh == pressed.pixelsHigh)
        var bounds = CGRect.null
        for y in 0..<idle.pixelsHigh {
            for x in 0..<idle.pixelsWide {
                let before = try #require(idle.colorAt(x: x, y: y))
                let after = try #require(pressed.colorAt(x: x, y: y))
                guard abs(before.redComponent - after.redComponent) > 0.1 else { continue }
                bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return bounds
    }

    func expectSquare(from idle: NSBitmapImageRep, to pressed: NSBitmapImageRep) throws {
        let highlight = try changedBounds(from: idle, to: pressed)
        #expect(!highlight.isNull)
        #expect(highlight.width == highlight.height)
    }

    func sample(at columns: [CGFloat], y: CGFloat? = nil) throws -> [CGFloat] {
        try autoreleasepool {
            let bitmap = try snapshot(in: host.bounds)
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            return try columns.map { column in
                let color = try #require(bitmap.colorAt(x: Int(column * scale), y: Int((y ?? host.bounds.midY) * scale)))
                return color.redComponent
            }
        }
    }

    func waitForIdle(_ idle: [CGFloat], at columns: [CGFloat], y: CGFloat? = nil) throws {
        try wait("Feedback did not return to idle at columns \(columns)") {
            try sample(at: columns, y: y) == idle
        }
    }

    /// The first visible contrast can be an intermediate animation frame. Require
    /// unchanged pixels across several run-loop passes before comparing states.
    func waitForStablePixels(
        _ description: Comment,
        read: () throws -> [CGFloat],
        when ready: ([CGFloat]) -> Bool
    ) throws -> [CGFloat] {
        var previous: [CGFloat] = []
        var stableSamples = 0
        try wait(description) {
            let pixels = try read()
            stableSamples = pixels == previous ? stableSamples + 1 : 0
            previous = pixels
            return ready(pixels) && stableSamples >= 3
        }
        return previous
    }

    /// Probe both ends of each segment and the divider between them. Button actions
    /// append their zero-based index, so a neighboring or duplicate action also fails.
    func checkSegmentEdges(segmentWidth: CGFloat, hits: () -> [Int]) throws {
        let width = host.bounds.width
        try #require(width > 2 * segmentWidth, "Missing divider between segments")
        let targets = [1, segmentWidth - 1, width - segmentWidth + 1, width - 1]
        // Hit the outer margin but sample just inside the glass.
        let columns = [3, segmentWidth - 1, width - segmentWidth + 1, width - 3]
        let idle = try sample(at: columns)
        var expected: [Int] = []
        for column in targets + [width / 2] {
            let target: Int? = column == width / 2 ? nil : (column < width / 2 ? 0 : 1)
            try send(.leftMouseDown, x: column)
            #expect(hits() == expected)
            let pressed = try sample(at: columns)
            for index in columns.indices {
                if target == index / 2 {
                    #expect(idle[index] - pressed[index] > 0.1)
                } else {
                    #expect(pressed[index] == idle[index])
                }
            }
            try send(.leftMouseUp, x: column)
            if let target { expected.append(target) }
            #expect(hits() == expected, "Unexpected segment at x=\(column)")
            try waitForIdle(idle, at: columns)
        }
    }

    /// Sample immediately outside and inside the edges and beyond the one-point press inset.
    func checkRow(y: CGFloat, inset: CGFloat, hoverX: CGFloat, height: CGFloat? = nil) throws {
        let end = host.bounds.width - inset
        let columns = [inset - 0.5, inset + 0.5, inset + 3, end - 3, end - 0.5, end + 0.5]
        func verticalEdges() throws -> [CGFloat] {
            guard let height else { return [] }
            let top = y - height / 2
            let bottom = y + height / 2
            return try [top - 0.5, top + 0.5, bottom - 0.5, bottom + 0.5].map {
                try sample(at: [host.bounds.midX], y: $0)[0]
            }
        }
        let idleEdges = try verticalEdges()
        let idle = try sample(at: columns, y: y)
        try hover(true, x: hoverX, y: y)
        let highlighted = try waitForStablePixels(
            "Missing hover at y=\(y), width=\(host.bounds.width)",
            read: { try sample(at: columns, y: y) },
            when: { abs(idle[1] - $0[1]) > 0.04 }
        )
        let changed = columns.indices.map { abs(idle[$0] - highlighted[$0]) > 0.04 }
        #expect(changed == [false, true, true, true, true, false], "Hover at y=\(y), width=\(host.bounds.width)")
        if let height {
            let edges = try verticalEdges()
            let changes = edges.indices.map { abs(idleEdges[$0] - edges[$0]) > 0.04 }
            #expect(changes == [false, true, true, false], "Expected \(height) pt hover at y=\(y)")
        }
        try hover(false, x: hoverX, y: y)
        try waitForIdle(idle, at: columns, y: y)

        // Fail before mouse-up if a regression would open a picker or a panel.
        for column in [inset - 0.5, end + 0.5] {
            try send(.leftMouseDown, x: column, y: y)
            let pressed = try sample(at: columns, y: y)
            if pressed != idle { try cancelPress(y: y) }
            try #require(pressed == idle, "Unexpected press at (\(column), \(y))")
            try send(.leftMouseUp, x: column, y: y)
        }
    }
}
