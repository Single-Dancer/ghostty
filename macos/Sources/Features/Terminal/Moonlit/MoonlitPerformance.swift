import Foundation

/// The moon and the plucks run on the wind's existing clock. Time is
/// measured in visible seconds, so waking a display never floods the scene.
struct MoonlitPerformance {
    // Twelve lü followed by the first four pitches an octave higher (四清声).
    static let pitchNames = [
        "黄钟", "大吕", "太簇", "夹钟", "姑洗", "仲吕", "蕤宾", "林钟",
        "夷则", "南吕", "无射", "应钟", "清黄钟", "清大吕", "清太簇", "清夹钟",
    ]

    // A detached tab copies the whole performance, including any unfinished
    // transition. Its next pluck must not move the original window's moon.
    struct Progress {
        // A 1/8-lit crescent is one score away from full. At the same angular
        // speed the remaining arc to new moon takes about five more plucks.
        private static let crescentAngle = acos(2.0 * 0.125 - 1)
        private static let crescentToNew = 5
        private var plucks = 0
        private var moonStep = -MoonlitPerformance.pitchNames.count
        private var remainingSteps = 0.0
        private var stepsPerSecond = 0.0
        private var elapsed: TimeInterval = 0
        private var interval: TimeInterval = 0
        private var quickPhrase = Bool.random()
        private var intervalsLeft = 0

        fileprivate var readyForPluck: Bool { elapsed >= interval }

        fileprivate var moonLight: SIMD2<Float> {
            // Zero is full moon. The horizontal component changes sign only
            // when the light points straight toward or away from the viewer.
            let step = Double(moonStep) - remainingSteps
            let distance = abs(step)
            let score = Double(MoonlitPerformance.pitchNames.count)
            let angle: Double
            if distance <= score {
                angle = Self.crescentAngle * (distance / score)
            } else {
                let remaining = (distance - score) / Double(Self.crescentToNew)
                angle = Self.crescentAngle + (.pi - Self.crescentAngle) * remaining
            }
            let horizontal = step < 0 ? sin(angle) : -sin(angle)
            return SIMD2(Float(horizontal), Float(cos(angle)))
        }

        fileprivate mutating func nextPitch() -> Int {
            let count = MoonlitPerformance.pitchNames.count
            let pitch = plucks % count
            plucks += 1
            let newMoon = count + Self.crescentToNew
            if moonStep == newMoon { moonStep = -newMoon }
            moonStep += 1
            // A short command can pluck again before the previous arc finishes.
            // Carry that distance forward so the visible phase never jumps.
            remainingSteps += 1
            elapsed = 0
            interval = nextInterval(after: pitch)
            stepsPerSecond = remainingSteps / interval
            return pitch
        }

        private mutating func nextInterval(after pitch: Int) -> TimeInterval {
            // Three fast gaps and one slow gap still give the oldest of four
            // drifting seals its full 2.8 seconds to fade.
            if intervalsLeft == 0 {
                quickPhrase.toggle()
                intervalsLeft = .random(in: quickPhrase ? 2...3 : 2...4)
            }
            intervalsLeft -= 1
            return .random(in: Self.intervalRange(after: pitch, quickPhrase: quickPhrase))
        }

        static func intervalRange(after pitch: Int, quickPhrase: Bool) -> ClosedRange<TimeInterval> {
            guard quickPhrase else { return 1.36...1.80 }
            // Returning from string I to IV needs extra room between columns.
            if pitch == MoonlitPerformance.pitchNames.count - 1 { return 0.85...1.05 }
            return 0.48...0.65
        }

        fileprivate mutating func finishCommand() {
            // Independent commands keep the same debounce regardless of the phrase.
            guard interval > 0, interval != 0.6 else { return }
            interval = 0.6
            stepsPerSecond = 1 / interval
        }

        fileprivate mutating func advance(by seconds: TimeInterval) {
            if !readyForPluck { elapsed += seconds }
            remainingSteps = max(0, remainingSteps - seconds * stepsPerSecond)
        }
    }

    private(set) var progress: Progress
    private(set) var active = false

    init(progress: Progress = Progress()) {
        self.progress = progress
    }

    /// Newest first, matching moonlit::Pluck. A sustained command needs at most
    /// four seals. Interruptions can shorten slow gaps, but at least 0.48 seconds
    /// between plucks still limits the 2.8-second fade to six live seals.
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

    /// Unit light direction in the plane of the screen's horizontal axis and the viewer.
    var moonLight: SIMD2<Float> { progress.moonLight }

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
        progress.advance(by: step)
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
        notes.insert(Pluck(pitch: progress.nextPitch()), at: 0)
    }
}
