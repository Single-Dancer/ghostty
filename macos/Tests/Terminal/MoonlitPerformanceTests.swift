import CoreText
import Foundation
import Testing
@testable import Ghostty

struct MoonlitPerformanceTests {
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

    @Test func moonWaitsAtCrescentAndEasesOncePerPluck() {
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
        #expect(settled == crescent + (1 - crescent) / 16)
        for _ in 0..<400 { scene.advance(by: 0.25) }
        #expect(scene.moonIllumination == settled)
    }

    @Test func moonHoldsAtFullUntilTheNextHuangzhongAndRepeats() {
        var scene = MoonlitPerformance()
        let crescent = scene.moonIllumination
        for cycle in 0..<3 {
            for pitch in MoonlitPerformance.pitchNames.indices {
                let previous = scene.moonIllumination
                scene.setPlaying(true, animated: true)
                scene.setPlaying(false, animated: true)
                #expect(scene.notes.first?.pitch == UInt16(pitch))
                #expect(scene.moonIllumination == previous)
                let returning = cycle > 0 && pitch == 0
                for _ in 0..<4 {
                    let before = scene.moonIllumination
                    scene.advance(by: 1.0 / 6)
                    let after = scene.moonIllumination
                    #expect(returning ? after < before : after > before)
                }
                if returning { #expect(scene.moonIllumination == crescent) }
                if pitch < 15 { #expect(scene.moonIllumination < 1) }
            }
            #expect(scene.moonIllumination == 1)
            for _ in 0..<40 { scene.advance(by: 0.25) }
            #expect(scene.moonIllumination == 1)
        }
    }

    @Test func interruptedMoonReturnContinuesFromTheVisiblePhase() {
        let progress = MoonlitPerformance.Progress()
        var scene = MoonlitPerformance(progress: progress)
        for _ in 0..<16 {
            scene.setPlaying(true, animated: true)
            scene.setPlaying(false, animated: true)
            for _ in 0..<4 { scene.advance(by: 0.2) }
        }
        scene.setPlaying(true, animated: true)
        scene.advance(by: 0.2)
        let partial = scene.moonIllumination
        #expect(partial > 0.5 && partial < 1)
        scene.pause()
        var restored = MoonlitPerformance(progress: progress)
        #expect(restored.moonIllumination == partial)
        for _ in 0..<3 { restored.advance(by: 0.2) }
        #expect(restored.moonIllumination == 0.125)
    }

    @Test(arguments: [6, 10, 20], [false, true])
    func sustainedCommandResumesThroughBothMoonEndpoints(frameRate: Int, rebuild: Bool) throws {
        let progress = MoonlitPerformance.Progress()
        var scene = MoonlitPerformance(progress: progress)
        let frame = 1.0 / Double(frameRate)
        scene.setPlaying(true, animated: true)
        for pitch: UInt16 in [15, 0] {
            for _ in 0..<(20 * frameRate) {
                if scene.notes.first?.pitch == pitch { break }
                scene.advance(by: frame)
            }
            try #require(scene.notes.first?.pitch == pitch)
            scene.advance(by: 0.2)
            let partial = scene.moonIllumination
            scene.pause()
            if rebuild {
                scene = MoonlitPerformance(progress: progress)
                scene.setPlaying(true, animated: true)
            }
            #expect(scene.moonIllumination == partial)
            #expect(scene.notes.isEmpty)

            // At 0.7 visible seconds the moon has settled, before even the fastest next pluck.
            for _ in 0..<(frameRate / 2) { scene.advance(by: frame) }
            #expect(scene.moonIllumination == (pitch == 15 ? 1 : 0.125))
            #expect(scene.notes.isEmpty)
            for _ in 0..<Int(ceil(0.36 / frame)) {
                scene.advance(by: frame)
                if !scene.notes.isEmpty { break }
            }
            #expect(scene.notes.first?.pitch == (pitch == 15 ? 0 : 1))
        }
    }

    @Test func rebuildingTheBackgroundPreservesMoonAndPitchWithinOneWindow() {
        let progress = MoonlitPerformance.Progress()
        var scene = MoonlitPerformance(progress: progress)
        scene.setPlaying(true, animated: true)
        scene.advance(by: 0.2)
        let partial = scene.moonIllumination
        scene.pause()
        var restored = MoonlitPerformance(progress: progress)
        #expect(restored.moonIllumination == partial)
        #expect(restored.notes.isEmpty)
        #expect(MoonlitPerformance().moonIllumination < partial)
        for _ in 0..<2 { restored.advance(by: 0.2) }
        #expect(restored.moonIllumination > partial)
        restored.setPlaying(true, animated: true)
        #expect(restored.notes.first?.pitch == 1)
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

    @Test(arguments: [6, 10, 20])
    func sustainedCommandUsesAllStringsAndBoundsParticles(frameRate: Int) {
        var scene = MoonlitPerformance()
        scene.setPlaying(true, animated: true)
        let lastPitch = MoonlitPerformance.pitchNames.count - 1
        let frame = 1.0 / Double(frameRate)
        let maxFramesPerPitch = Int(ceil(1.06 / frame))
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
        for _ in 0..<9 { scene.advance(by: 0.1) }
        #expect(scene.notes.count == 1)
        #expect(scene.notes.first?.pitch == 1)
        scene.pause()
        scene.setPlaying(false, animated: false)
        for _ in 0..<12 { scene.advance(by: 0.1) }
        #expect(scene.notes.isEmpty)
    }
}
