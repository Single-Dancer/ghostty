import Foundation

/// The moon and the plucks run on the wind's existing clock. Time is
/// measured in visible seconds, so waking a display never floods the scene.
struct MoonlitPerformance {
    // Twelve lü followed by the first four pitches an octave higher (四清声).
    static let pitchNames = [
        "黄钟", "大吕", "太簇", "夹钟", "姑洗", "仲吕", "蕤宾", "林钟",
        "夷则", "南吕", "无射", "应钟", "清黄钟", "清大吕", "清太簇", "清夹钟",
    ]

    // The score and any in-flight transition survive a narrow window's
    // Metal layer. All updates run on the renderer's serial queue.
    final class Progress {
        private static let crescent: Float = 0.125
        private static let returnDuration: Float = 0.6
        private var plucks = 0
        private var start = crescent
        private var target = crescent
        private var elapsed: Float = 1
        private var interval: Float = 0

        fileprivate var readyForPluck: Bool { elapsed >= interval }

        fileprivate var illumination: Float {
            let duration: Float = target < start ? Self.returnDuration : 0.56
            let fraction = min(1, elapsed / duration)
            let eased = fraction * fraction * (3 - 2 * fraction)
            return start + (target - start) * eased
        }

        fileprivate func nextPitch() -> Int {
            let count = MoonlitPerformance.pitchNames.count
            let pitch = plucks % count
            // The first pass starts at a crescent. On later passes 黄钟
            // returns to it, leaving the other fifteen notes to fill the disc.
            let fraction = plucks < count ? Float(pitch + 1) / Float(count) : Float(pitch) / Float(count - 1)
            start = illumination
            target = Self.crescent + (1 - Self.crescent) * fraction
            elapsed = 0
            interval = .random(in: 0.76...1.06)
            plucks += 1
            return pitch
        }

        fileprivate func finishCommand() {
            // A new command can pluck as soon as the moon settles and the name clears a column.
            if interval > Self.returnDuration { interval = Self.returnDuration }
        }

        fileprivate func advance(by seconds: Float) {
            if !readyForPluck { elapsed += seconds }
        }
    }

    private let progress: Progress
    private(set) var active = false

    init(progress: Progress = Progress()) {
        self.progress = progress
    }

    /// Matches moonlit::Pluck. The newest pluck owns the vibrating string,
    /// while up to three older names can still drift across the sky.
    private(set) var notes: [Pluck] = []

    struct Pluck {
        var age: Float = 0
        let drift: Float = .random(in: -1...1)
        let pitch: UInt16
        let string: UInt8
        let fret: UInt8
        let frequency: Float

        // MIDI pitches for strings I–IV (子、中、老、缠). This scene takes
        // 黄钟 as C3, a transposition chosen to span all four strings.
        private static let tuning = [57, 52, 50, 45]
        private static let huangzhong = 48

        init(pitch: Int) {
            self.pitch = UInt16(pitch)
            let target = Self.huangzhong + pitch
            // Use open D3 and E3, then stay on II through its first 品
            // before crossing to I for the four high pitches.
            switch target {
            case ..<50: string = 4
            case ..<52: string = 3
            case ..<60: string = 2
            default: string = 1
            }
            let open = Self.tuning[Int(string) - 1]
            fret = UInt8(target - open)
            // Six 相 precede the first 品. Each step shortens the sounding
            // length by the same ratio, regardless of the illustrated spacing.
            let lengthRatio = exp2(-Float(fret) / 12)
            frequency = 440 * exp2(Float(open - 69) / 12) / lengthRatio
        }
    }

    var moonIllumination: Float { progress.illumination }

    mutating func setPlaying(_ playing: Bool, animated: Bool) {
        guard active != playing else { return }
        active = playing
        if animated { pluckIfReady() }
    }

    mutating func pause() {
        notes.removeAll(keepingCapacity: true)
    }

    mutating func advance(by seconds: TimeInterval) {
        guard seconds > 0 else { return }
        let step = min(seconds, 0.25)
        // Finish even if the command ended between frames.
        progress.advance(by: Float(step))
        for index in notes.indices { notes[index].age += Float(step) }
        notes.removeAll { $0.age >= 2.8 }
        pluckIfReady()
    }

    private mutating func pluckIfReady() {
        guard active else {
            progress.finishCommand()
            return
        }
        guard progress.readyForPluck else { return }
        if notes.count == 4 { notes.removeLast() }
        notes.insert(Pluck(pitch: progress.nextPitch()), at: 0)
    }
}
