import CoreText
import Foundation
import Metal
import QuartzCore
import Testing
@testable import Ghostty

private extension MoonlitPerformance {
    var moonIllumination: Float { (1 + moonLight.y) / 2 }
}

struct MoonlitPerformanceTests {
    @Test @MainActor func handoffReplacesTransparentContentsWithoutStackingOrAnimating() throws {
        let renderer = try #require(MoonlitRenderer.shared)
        let device = try #require(MTLCreateSystemDefaultDevice())
        let old = try #require(MoonlitFrame(device: device, width: 4, height: 4))
        let shared = try #require(MoonlitFrame(device: device, width: 8, height: 4))
        let layer = renderer.makeLayer()
        layer.contents = old.surface
        let output = MoonlitRenderer.Output(layer: layer, frame: shared)
        #expect(!(layer is CAMetalLayer))
        #expect(layer.contents as AnyObject? === shared.surface)
        #expect(layer.sublayers?.isEmpty != false)
        layer.bounds.size = CGSize(width: 1200, height: 564)
        layer.layoutIfNeeded()
        #expect(output.layer.contentsGravity == .resize)
        #expect(layer.contents as AnyObject? === shared.surface)
        #expect(layer.animationKeys()?.isEmpty != false)
    }

    @Test @MainActor func aSkippedStaticFrameRetriesOnceAfterBusyRendersFinish() async throws {
        let output = MoonlitRenderer.Output(layer: CALayer(), frame: nil)
        let renders = DispatchGroup()
        renders.enter()
        var attempts = 0
        output.retryIfNeeded(for: 1, after: nil) { attempts += 1 }
        output.staticFrameVisible = true
        output.retryIfNeeded(for: 2, after: renders) { attempts += 1 }
        output.retryIfNeeded(for: 3, after: nil) { attempts += 1 }
        // Simulate a resize that keeps all GPU slots busy past the retry delay.
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(attempts == 0)
        renders.leave()
        for _ in 0..<100 where attempts == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(attempts == 1)
    }

    @Test @MainActor func commandEndOverridesStaleProgressOnlyInItsOwnPane() {
        let shell = UUID()
        let other = UUID()
        let stale = Ghostty.Action.ProgressReport(state: .set, progress: 65)
        let busy = Ghostty.Action.ProgressReport(state: .indeterminate, progress: nil)
        let paused = Ghostty.Action.ProgressReport(state: .pause, progress: 65)
        let commands: [UUID: Bool?] = [shell: false, other: nil]
        #expect(!MoonlitWindView.hasTask(commands: commands, progress: [shell: stale]))
        #expect(!MoonlitWindView.hasTask(commands: commands, progress: [other: paused]))
        #expect(MoonlitWindView.hasTask(commands: commands, progress: [shell: stale, other: busy]))
        #expect(MoonlitWindView.hasTask(commands: [shell: true], progress: [:]))
        #expect(!MoonlitWindView.hasTask(commands: [:], progress: [other: busy]))
    }

    @Test func moonWaitsAtCrescentAndAdvancesOncePerPluck() {
        var scene = MoonlitPerformance()
        let crescent = scene.moonIllumination
        #expect(crescent == 0.125)
        for _ in 0..<400 { scene.advance(by: 0.25) }
        #expect(scene.moonIllumination == crescent)

        // Many shell state changes between frames produce just one pluck.
        for _ in 0..<10 {
            scene.setPlaying(true, animated: true)
            scene.setPlaying(false, animated: true)
        }
        #expect(scene.moonIllumination == crescent)
        scene.advance(by: 0.2)
        let partial = scene.moonIllumination
        #expect(partial > crescent)
        for _ in 0..<3 { scene.advance(by: 0.2) }
        let settled = scene.moonIllumination
        #expect(partial < settled)
        #expect(settled > 0.17 && settled < 0.19)
        for _ in 0..<400 { scene.advance(by: 0.25) }
        #expect(scene.moonIllumination == settled)
    }

    @Test func moonWaxesAndWanesAtTheSamePaceAcrossPitchCycles() {
        var scene = MoonlitPerformance()
        let count = MoonlitPerformance.pitchNames.count
        var waxing = [scene.moonIllumination]
        for step in 1...(2 * count) {
            let previous = scene.moonIllumination
            scene.setPlaying(true, animated: true)
            scene.setPlaying(false, animated: true)
            #expect(scene.notes.first?.pitch == UInt16((step - 1) % count))
            #expect(scene.moonIllumination == previous)
            for _ in 0..<4 {
                let before = scene.moonIllumination
                scene.advance(by: 1.0 / 6)
                let after = scene.moonIllumination
                #expect(step <= count ? after > before : after < before)
            }
            if step <= count {
                waxing.append(scene.moonIllumination)
                #expect(scene.moonLight.x >= 0)
            } else {
                #expect(scene.moonLight.x < 0)
                #expect(abs(scene.moonIllumination - waxing[2 * count - step]) < 0.00001)
            }
            if step == count {
                for _ in 0..<40 { scene.advance(by: 0.25) }
                #expect(scene.moonIllumination == 1)
            }
            if step == count + 1 { #expect(scene.moonIllumination > 0.99) }
        }
        #expect(abs(scene.moonIllumination - 0.125) < 0.00001)
    }

    @Test func moonCrossesNewMoonWithoutFlippingTheCrescentOrResettingTheScore() {
        var scene = MoonlitPerformance()
        let initial = scene.moonLight
        let pitches = MoonlitPerformance.pitchNames.count
        let orbit = 42
        for step in 1...(2 * orbit) {
            let before = scene.moonLight
            scene.setPlaying(true, animated: true)
            scene.setPlaying(false, animated: true)
            #expect(scene.notes.first?.pitch == UInt16((step - 1) % pitches))
            #expect(abs(scene.moonLight.x - before.x) < 0.00001)
            #expect(scene.moonLight.y == before.y)
            for _ in 0..<4 { scene.advance(by: 0.2) }
            let light = scene.moonLight
            // Each pluck rotates the light forward by about 8.5 degrees.
            let turn = before.x * light.y - before.y * light.x
            #expect(turn > 0.14 && turn < 0.16)
            if step % orbit == pitches + orbit / 2 { #expect(scene.moonIllumination == 0) }
            if step % orbit == 0 { #expect(light == initial) }
        }
    }

    @Test func interruptedWaningContinuesFromTheVisiblePhase() {
        var scene = MoonlitPerformance()
        for _ in 0..<16 {
            scene.setPlaying(true, animated: true)
            scene.setPlaying(false, animated: true)
            for _ in 0..<4 { scene.advance(by: 0.2) }
        }
        scene.setPlaying(true, animated: true)
        scene.advance(by: 0.2)
        let partial = scene.moonLight
        #expect(partial.x < 0 && partial.y > 0.99)
        scene.pause()
        var restored = MoonlitPerformance(progress: scene.progress)
        #expect(restored.moonLight == partial)
        for _ in 0..<5 { restored.advance(by: 0.2) }
        #expect(restored.moonLight.x < partial.x)
        #expect(restored.moonIllumination > 0.99 && restored.moonIllumination < 1)
    }

    @Test(arguments: [6, 10, 20], [false, true])
    func sustainedCommandResumesThroughFullMoon(frameRate: Int, rebuild: Bool) throws {
        var scene = MoonlitPerformance()
        let frame = 1.0 / Double(frameRate)
        scene.setPlaying(true, animated: true)
        for pitch: UInt16 in [15, 0] {
            for _ in 0..<(32 * frameRate) {
                if scene.notes.first?.pitch == pitch { break }
                scene.advance(by: frame)
            }
            try #require(scene.notes.first?.pitch == pitch)
            scene.advance(by: 0.2)
            let partial = scene.moonLight
            scene.pause()
            if rebuild {
                scene = MoonlitPerformance(progress: scene.progress)
                scene.setPlaying(true, animated: true)
            }
            #expect(scene.moonLight == partial)
            #expect(scene.notes.isEmpty)

            // At 0.4 visible seconds even a quick phrase is still on the same note.
            scene.advance(by: 0.2)
            #expect(scene.moonLight.x < partial.x)
            #expect(scene.notes.isEmpty)
            for _ in 0..<Int(ceil(1.4 / frame)) {
                scene.advance(by: frame)
                if !scene.notes.isEmpty { break }
            }
            #expect(scene.notes.first?.pitch == (pitch == 15 ? 0 : 1))
            if pitch == 15 {
                #expect(scene.moonIllumination == 1)
            } else {
                #expect(scene.moonLight.x < 0 && scene.moonIllumination > 0.99)
            }
        }
    }

    @Test func rebuildingTheBackgroundPreservesMoonAndPitchWithinOneWindow() {
        var scene = MoonlitPerformance()
        scene.setPlaying(true, animated: true)
        scene.advance(by: 0.2)
        let partial = scene.moonIllumination
        scene.pause()
        var restored = MoonlitPerformance(progress: scene.progress)
        #expect(restored.moonIllumination == partial)
        #expect(restored.notes.isEmpty)
        #expect(MoonlitPerformance().moonIllumination < partial)
        for _ in 0..<2 { restored.advance(by: 0.2) }
        #expect(restored.moonIllumination > partial)
        let beforeNextPluck = restored.moonLight
        restored.setPlaying(true, animated: true)
        #expect(restored.notes.first?.pitch == 1)
        #expect(restored.moonLight == beforeNextPluck)
    }

    @Test func commandsBetweenFramesStillPluckOnceThenFade() {
        var scene = MoonlitPerformance()
        for _ in 0..<20 {
            scene.setPlaying(true, animated: true)
            scene.setPlaying(false, animated: true)
        }
        #expect(scene.notes.count == 1)
        scene.advance(by: 0.05)
        #expect(scene.notes.count == 1)
        for _ in 0..<30 { scene.advance(by: 0.1) }
        #expect(scene.notes.isEmpty)
    }

    @Test func shortCommandsLetAnInterruptedQuickPhraseFade() throws {
        var scene = MoonlitPerformance()
        scene.setPlaying(true, animated: true)
        // Even after four slow gaps the first pair of quick gaps fits in ten seconds.
        for _ in 0..<(10 * 20) {
            scene.advance(by: 0.05)
            if scene.notes.count >= 3, scene.notes[2].age < 1.4 { break }
        }
        try #require(scene.notes.count >= 3)
        let first = scene.notes[2]
        try #require(first.age < 1.4)
        scene.setPlaying(false, animated: true)
        for _ in 0..<2 {
            for _ in 0..<3 { scene.advance(by: 0.2) }
            scene.setPlaying(true, animated: true)
            scene.setPlaying(false, animated: true)
        }

        // The first seal is 2.2–2.5 seconds old when the fifth appears.
        #expect(scene.notes.count == 5)
        scene.advance(by: 0.2)
        #expect(scene.notes.last?.pitch == first.pitch)
        for _ in 0..<2 { scene.advance(by: 0.25) }
        #expect(scene.notes.count == 4)
        #expect(scene.notes.last?.pitch != first.pitch)
    }

    @Test func bundledSealFontCoversEveryPitchWithoutFallback() throws {
        let font = try MoonlitPitchAtlas.sealFont()
        #expect(CTFontCopyPostScriptName(font) as String == "MoonlitSeal-Regular")
        let characters = Array(Set(MoonlitPerformance.pitchNames.joined().utf16))
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        let covered = CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count)
        #expect(covered)
        #expect(!glyphs.contains(0))
        #expect(Set(glyphs).count == characters.count)
    }

    @Test func plucksCycleThroughTwelvePitchesAndFourHighPitchesAcrossCommands() throws {
        var scene = MoonlitPerformance()
        let expected = [
            "黄钟", "大吕", "太簇", "夹钟", "姑洗", "仲吕", "蕤宾", "林钟",
            "夷则", "南吕", "无射", "应钟", "清黄钟", "清大吕", "清太簇", "清夹钟",
        ]
        #expect(MoonlitPerformance.pitchNames == expected)
        for index in 0...expected.count {
            scene.setPlaying(true, animated: true)
            let note = try #require(scene.notes.first)
            #expect(Int(note.pitch) == index % expected.count)
            #expect(note.age == 0)
            scene.setPlaying(false, animated: true)
            for _ in 0..<4 { scene.advance(by: 0.2) }
        }
    }

    @Test func fingeringMatchesThePipaPitchChart() {
        // String IV to I, with zero denoting an open string and 7 the first pin.
        let strings = [4, 4, 3, 3, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1]
        let frets = [3, 4, 0, 1, 0, 1, 2, 3, 4, 5, 6, 7, 3, 4, 5, 6]
        let openPitches = [57, 52, 50, 45]
        for index in MoonlitPerformance.pitchNames.indices {
            let note = MoonlitPerformance.Pluck(pitch: index)
            #expect(Int(note.string) == strings[index])
            #expect(Int(note.fret) == frets[index])
            #expect(openPitches[Int(note.string) - 1] + Int(note.fret) == 48 + index)
            let expected = 130.81278 * exp2(Float(index) / 12)
            #expect(abs(note.frequency - expected) < 0.001)
        }
    }

    @Test func pluckLayoutMatchesMetal() {
        typealias Pluck = MoonlitPerformance.Pluck
        #expect(MemoryLayout<Pluck>.stride == 16)
        #expect(MemoryLayout<Pluck>.offset(of: \.age) == 0)
        #expect(MemoryLayout<Pluck>.offset(of: \.drift) == 4)
        #expect(MemoryLayout<Pluck>.offset(of: \.pitch) == 8)
        #expect(MemoryLayout<Pluck>.offset(of: \.string) == 10)
        #expect(MemoryLayout<Pluck>.offset(of: \.fret) == 11)
        #expect(MemoryLayout<Pluck>.offset(of: \.frequency) == 12)
    }

    @Test func fastPhrasesLeaveExtraTimeToReturnToStringIV() {
        typealias Progress = MoonlitPerformance.Progress
        let lastPitch = MoonlitPerformance.pitchNames.count - 1
        #expect(Progress.intervalRange(after: lastPitch - 1, quickPhrase: true) == 0.48...0.65)
        #expect(Progress.intervalRange(after: lastPitch, quickPhrase: true) == 0.85...1.05)
        #expect(Progress.intervalRange(after: lastPitch - 1, quickPhrase: false) == 1.36...1.80)
        #expect(Progress.intervalRange(after: lastPitch, quickPhrase: false) == 1.36...1.80)
    }

    @Test(arguments: [6, 10, 20])
    func sustainedCommandGroupsFastAndSlowPlucks(frameRate: Int) throws {
        var scene = MoonlitPerformance()
        scene.setPlaying(true, animated: true)
        let frame = 1.0 / Double(frameRate)
        var intervals: [TimeInterval] = []
        var frames = 0
        for _ in 0..<(32 * frameRate) {
            frames += 1
            let oldest = scene.notes.count == 4 ? scene.notes.last?.age : nil
            scene.advance(by: frame)
            guard scene.notes.first?.age == 0 else { continue }
            if let oldest { #expect(oldest + Float(frame) >= 2.799) }
            intervals.append(Double(frames) * frame)
            frames = 0
            if intervals.count == 16 { break }
        }
        try #require(intervals.count == 16)
        let pairs = zip(intervals, intervals.dropFirst())
        #expect(pairs.contains { $0 < 0.75 && $1 < 0.75 })
        #expect(pairs.contains { $0 > 1.2 && $1 > 1.2 })
        // Crossing from string I to IV shifts the next seal toward the previous one.
        #expect(intervals[15] >= 0.8)
    }

    @Test(arguments: [6, 10, 20])
    func sustainedCommandUsesAllStringsAndBoundsParticles(frameRate: Int) {
        var scene = MoonlitPerformance()
        scene.setPlaying(true, animated: true)
        let lastPitch = MoonlitPerformance.pitchNames.count - 1
        let frame = 1.0 / Double(frameRate)
        let maxFramesPerPitch = Int(ceil(1.8 / frame))
        var strings = Set<UInt8>()
        for _ in 0..<(lastPitch * maxFramesPerPitch) {
            scene.advance(by: frame)
            #expect((1...4).contains(scene.notes.count))
            strings.formUnion(scene.notes.map(\.string))
            if scene.notes.first?.pitch == UInt16(lastPitch) { break }
        }
        #expect(scene.notes.first?.pitch == UInt16(lastPitch))
        #expect(strings == [1, 2, 3, 4])
        scene.setPlaying(false, animated: true)
        for _ in 0..<(3 * frameRate) { scene.advance(by: frame) }
        #expect(scene.notes.isEmpty)
    }

    @Test func pauseDropsOldNotesAndResumesOnlyLiveCommands() {
        var scene = MoonlitPerformance()
        scene.setPlaying(true, animated: true)
        scene.pause()
        #expect(scene.notes.isEmpty)
        scene.setPlaying(false, animated: false)
        scene.setPlaying(true, animated: false)
        #expect(scene.notes.isEmpty)
        let illumination = scene.moonIllumination
        scene.advance(by: 3600)
        #expect(scene.moonIllumination < illumination + 1.0 / 16)
        #expect(scene.notes.isEmpty)
        for _ in 0..<16 {
            scene.advance(by: 0.1)
            if !scene.notes.isEmpty { break }
        }
        #expect(scene.notes.count == 1)
        #expect(scene.notes.first?.pitch == 1)
        scene.pause()
        scene.setPlaying(false, animated: false)
        for _ in 0..<12 { scene.advance(by: 0.1) }
        #expect(scene.notes.isEmpty)
    }
}
