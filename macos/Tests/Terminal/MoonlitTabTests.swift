import AppKit
import IOSurface
import Metal
import Testing
@testable import Ghostty

@MainActor
struct MoonlitTabTests {
    private func makeWindow(identifier: String) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.tabbingIdentifier = identifier
        return window
    }

    private func settleTabs() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func tabGroupOwnsOneScene() async throws {
        let renderer = try #require(MoonlitRenderer.shared)
        let identifier = UUID().uuidString
        let first = makeWindow(identifier: identifier)
        let second = makeWindow(identifier: identifier)
        defer { second.close() }
        defer { first.close() }
        let session = MoonlitWindowSession()
        let windA = MoonlitWindView.WindView(renderer: renderer, reduceMotion: true, session: session)
        let windB = MoonlitWindView.WindView(renderer: renderer, reduceMotion: true, session: .init())
        first.contentView = windA
        second.contentView = windB
        let original = try #require(windA.scene)
        #expect(windB.scene !== original)

        try #require(first.addTabbedWindowSafely(second, ordered: .above))
        let group = try #require(first.tabGroup)
        group.selectedWindow = second
        await settleTabs()
        #expect(windA.scene === original)
        #expect(windB.scene === original)
        group.selectedWindow = first
        await settleTabs()
        #expect(windB.scene === original)

        // The SwiftUI modifier outlives its Metal view below the image cutoff.
        first.contentView = nil
        let rebuilt = MoonlitWindView.WindView(renderer: renderer, reduceMotion: true, session: session)
        first.contentView = rebuilt
        #expect(rebuilt.scene === original)
        group.removeWindow(second)
        await settleTabs()
        #expect(rebuilt.scene === original)
        #expect(windB.scene != nil)
        #expect(windB.scene !== original)

        try #require(first.addTabbedWindowSafely(second, ordered: .above))
        await settleTabs()
        #expect(windB.scene === original)
        first.tabGroup?.selectedWindow = first
        first.close()
        await settleTabs()
        #expect(windB.scene === original)
    }

    @Test func detachingWhileNarrowSeparatesTheSceneBeforeEitherViewReturns() async throws {
        let renderer = try #require(MoonlitRenderer.shared)
        let identifier = UUID().uuidString
        let first = makeWindow(identifier: identifier)
        let second = makeWindow(identifier: identifier)
        defer { second.close() }
        defer { first.close() }
        try #require(first.addTabbedWindowSafely(second, ordered: .above))
        let group = try #require(first.tabGroup)
        let firstSession = MoonlitWindowSession()
        let secondSession = MoonlitWindowSession()
        first.contentView = MoonlitWindView.WindView(renderer: renderer, reduceMotion: true, session: firstSession)
        second.contentView = MoonlitWindView.WindView(renderer: renderer, reduceMotion: true, session: secondSession)
        let original = try #require(firstSession.currentScene)
        #expect(secondSession.currentScene === original)
        first.contentView = nil
        second.contentView = nil

        group.removeWindow(second)
        await settleTabs()
        // Restoring the original window can advance its animation before
        // the detached tab is wide enough to recreate its Metal view.
        let detached = try #require(secondSession.currentScene)
        #expect(firstSession.currentScene === original)
        #expect(detached !== original)
        let rebuilt = MoonlitWindView.WindView(renderer: renderer, reduceMotion: true, session: secondSession)
        second.contentView = rebuilt
        #expect(rebuilt.scene === detached)
    }

    @Test func incomingTabKeepsLastCompletedFrameAcrossFailuresAndLateCallbacks() throws {
        let renderer = try #require(MoonlitRenderer.shared)
        let scene = MoonlitRenderer.Scene(renderer: renderer)
        let size = CGSize(width: 4, height: 4)
        let layer = renderer.makeLayer()
        let previous = scene.makeOutput(for: layer, size: size)
        let device = try #require(MTLCreateSystemDefaultDevice())
        let frame = try #require(MoonlitFrame(device: device, width: 4, height: 4))
        let stale = try #require(MoonlitFrame(device: device, width: 4, height: 4))
        scene.didComplete(on: previous, sequence: 2, frame: frame)
        scene.didComplete(on: previous, sequence: 1, frame: stale)
        let incoming = scene.makeOutput(for: layer, size: size)
        scene.hide(previous, pause: false)
        #expect(layer.contents as AnyObject? === frame.surface)
        incoming.staticFrameVisible = true
        scene.didComplete(on: incoming, sequence: 4, frame: nil, poolBusy: true)
        scene.didComplete(on: incoming, sequence: 3, frame: stale)
        scene.didComplete(on: previous, sequence: 5, frame: stale)
        #expect(layer.contents as AnyObject? === frame.surface)

        scene.resize(incoming, to: CGSize(width: 8, height: 4))
        scene.didComplete(on: incoming, sequence: 6, frame: stale)
        #expect(layer.contents as AnyObject? === frame.surface)
        let resized = try #require(MoonlitFrame(device: device, width: 8, height: 4))
        scene.didComplete(on: incoming, sequence: 7, frame: resized)
        #expect(layer.contents as AnyObject? === resized.surface)
        #expect(layer.animationKeys()?.isEmpty != false)
        let next = scene.makeOutput(for: renderer.makeLayer(), size: size)
        scene.hide(incoming, pause: false)
        #expect(layer.contents == nil)
        #expect(next.layer.contents as AnyObject? === resized.surface)
    }

    @Test func renderingIntoReusedPoolSlotsPreservesTheDisplayedFrame() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let size = CGSize(width: 4, height: 4)
        var pool = MoonlitFramePool()
        func draw(red: Double) throws -> MoonlitFrame {
            let target = pool.acquire(device: device, size: size)
            let frame = try #require(target)
            let command = try #require(queue.makeCommandBuffer())
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = frame.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColorMake(red, 0, 0, 1)
            let encoder = try #require(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            return frame
        }
        let held = try draw(red: 1)
        for _ in 0..<6 {
            let next = try draw(red: 0)
            #expect(next !== held)
        }
        var pending = try [draw(red: 0), draw(red: 0)]
        #expect(pool.acquire(device: device, size: size) == nil)
        pending.removeAll()
        #expect(pool.acquire(device: device, size: CGSize(width: 8, height: 4))?.texture.width == 8)
        if device.hasUnifiedMemory {
            var pixel: UInt32 = 0
            held.texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            #expect(pixel == 0xffff0000)
        }
    }

    @Test(arguments: [false, true])
    func hiddenTabSurfacesCannotStallTheSelectedTab(releasedBeforeRetry: Bool) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let size = CGSize(width: 4, height: 4)
        var pool = MoonlitFramePool()
        func acquire() throws -> MoonlitFrame {
            let frame = pool.acquire(device: device, size: size)
            return try #require(frame)
        }
        let displayed = try acquire()
        // Hidden windows can retain their IOSurfaces in the compositor
        // after the corresponding outputs have released their frames.
        var hidden: [IOSurfaceRef] = []
        defer { for surface in hidden { IOSurfaceDecrementUseCount(surface) } }
        for _ in 0..<2 {
            let frame = try acquire()
            IOSurfaceIncrementUseCount(frame.surface)
            hidden.append(frame.surface)
        }

        #expect(pool.acquire(device: device, size: size) == nil)
        let released = releasedBeforeRetry ? hidden.removeLast() : nil
        if let released { IOSurfaceDecrementUseCount(released) }
        let next = try acquire()
        #expect(next !== displayed)
        if let released { #expect(next.surface === released) }
        #expect(!hidden.contains { $0 === next.surface })
        #expect(pool.isFull)
    }

    @Test func staticRetryReplacesTheBlockedFrameWhenAnEarlierOutputReleasesItsFrame() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let size = CGSize(width: 4, height: 4)
        var pool = MoonlitFramePool()
        func acquire() throws -> MoonlitFrame {
            let frame = pool.acquire(device: device, size: size)
            return try #require(frame)
        }
        var hidden: [IOSurfaceRef] = []
        defer { for surface in hidden { IOSurfaceDecrementUseCount(surface) } }
        func pinSurface() throws -> MoonlitFrame {
            let frame = try acquire()
            IOSurfaceIncrementUseCount(frame.surface)
            hidden.append(frame.surface)
            return frame
        }

        // Only the second slot is pool-owned until the previous output
        // releases the first. Both surfaces stay in use across the retry.
        var previous: MoonlitRenderer.Output? = MoonlitRenderer.Output(layer: CALayer(), frame: try pinSurface())
        weak var blocked: MoonlitFrame?
        blocked = try pinSurface()
        var displayed = try acquire()
        withExtendedLifetime(previous) {
            #expect(pool.acquire(device: device, size: size) == nil)
        }
        previous = nil

        for _ in 0..<6 {
            let next = try acquire()
            #expect(next !== displayed)
            #expect(!hidden.contains { $0 === next.surface })
            #expect(pool.isFull)
            displayed = next
        }
        #expect(blocked == nil)
    }

    @Test(arguments: [false, true])
    func handoffPreservesMotionAndIgnoresLateCallbacks(hideFirst: Bool) throws {
        let first = MoonlitRenderer.Output(layer: CALayer(), frame: nil)
        let second = MoonlitRenderer.Output(layer: CALayer(), frame: nil)
        var playback = MoonlitPlayback(wind: .init())
        playback.show(first, rate: 20, playing: true)
        playback.advance(to: 0)
        playback.advance(to: 0.2)
        let motion = playback.wind.motion
        let light = playback.performance.moonLight
        let note = try #require(playback.performance.notes.first)

        if hideFirst { playback.hide(first, pause: false) }
        playback.show(second, rate: 20, playing: false)
        playback.hide(first, pause: true)
        playback.setPlaying(true, on: first)
        #expect(playback.output === second)
        #expect(playback.frameRate == 20)
        #expect(!playback.performance.active)
        #expect(playback.wind.motion == motion)
        #expect(playback.performance.moonLight == light)
        #expect(playback.performance.notes.first?.age == note.age)
        for tick in 1...65 { playback.advance(to: 0.2 + Double(tick) / 20) }
        #expect(playback.performance.notes.isEmpty)
        #expect(playback.wind.motion != motion)
        playback.setPlaying(true, on: second)
        #expect(playback.performance.notes.first?.pitch == 1)
    }

    @Test(arguments: [false, true])
    func switchingEveryFramePreservesTimeAcrossFrameRates(hideFirst: Bool) throws {
        let tabs = (0..<2).map { _ in MoonlitRenderer.Output(layer: CALayer(), frame: nil) }
        var playback = MoonlitPlayback(wind: .init())
        playback.show(tabs[0], rate: 20, playing: true)
        playback.advance(to: 0)
        let motion = playback.wind.motion
        let light = playback.performance.moonLight
        var elapsed = 0.0
        for (index, rate) in [20, 10, 6, 20].enumerated() {
            let previous = tabs[index % 2]
            let next = tabs[(index + 1) % 2]
            if hideFirst { playback.hide(previous, pause: false) }
            playback.show(next, rate: rate, playing: true)
            if !hideFirst { playback.hide(previous, pause: false) }
            elapsed += 1 / Double(rate)
            playback.advance(to: elapsed)
            let note = try #require(playback.performance.notes.first)
            #expect(abs(note.age - Float(elapsed)) < 0.0001)
        }
        #expect(playback.wind.motion != motion)
        #expect(playback.performance.moonLight != light)
    }

    @Test(arguments: [false, true])
    func hiddenOrStaticGroupDoesNotAdvanceOrReplayMissedTime(pause: Bool) {
        let tab = MoonlitRenderer.Output(layer: CALayer(), frame: nil)
        var playback = MoonlitPlayback(wind: .init())
        playback.show(tab, rate: 10, playing: true)
        playback.advance(to: 0)
        playback.advance(to: 0.1)
        let light = playback.performance.moonLight
        let motion = playback.wind.motion
        playback.hide(tab, pause: pause)
        playback.advance(to: 5)
        #expect(playback.output == nil)
        #expect(playback.frameRate == 0)
        #expect(playback.performance.notes.isEmpty == pause)
        playback.show(tab, rate: 10, playing: true)
        playback.advance(to: 6)
        #expect(playback.wind.motion == motion)
        #expect(playback.performance.moonLight == light)
        playback.hide(tab, pause: false)
        playback.show(tab, rate: 0, playing: true)
        playback.advance(to: 10)
        #expect(playback.performance.notes.isEmpty)
        playback.show(tab, rate: 6, playing: true)
        playback.advance(to: 30)
        #expect(playback.wind.motion == motion)
        #expect(playback.performance.moonLight == light)
        playback.advance(to: 30.15)
        #expect(playback.wind.motion != motion)
    }

    @Test func detachedWindowStartsAtTheSamePhaseThenAdvancesIndependently() {
        var original = MoonlitPerformance()
        original.setPlaying(true, animated: true)
        original.advance(by: 0.1)
        let light = original.moonLight
        var detached = original
        detached.setPlaying(false, animated: true)
        #expect(detached.moonLight == light)
        #expect(detached.notes.first?.age == original.notes.first?.age)
        for _ in 0..<30 { detached.advance(by: 0.1) }
        #expect(detached.moonLight != light)
        #expect(original.moonLight == light)
        #expect(detached.notes.isEmpty)
        #expect(original.notes.count == 1)
    }
}
