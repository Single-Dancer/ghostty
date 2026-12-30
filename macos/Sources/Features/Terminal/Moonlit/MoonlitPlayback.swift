import Foundation

/// The active tab drives future plucks. The wind and the notes already on
/// screen belong to the group, including during the gap between selections.
struct MoonlitPlayback {
    private(set) var wind: MoonlitWind
    private(set) var performance: MoonlitPerformance
    private(set) weak var output: MoonlitRenderer.Output?
    private var rate = 0
    private var previousTime: TimeInterval?
    private var resuming = false

    // A discarded Metal view can disappear before its last notification.
    var frameRate: Int { output == nil ? 0 : rate }

    init(wind: MoonlitWind, performance: MoonlitPerformance = .init()) {
        self.wind = wind
        self.performance = performance
    }

    mutating func show(_ output: MoonlitRenderer.Output, rate: Int, playing: Bool) {
        if rate == 0 { pauseClock() }
        if self.output == nil { resuming = true }
        self.output = output
        self.rate = rate
        performance.setPlaying(playing, animated: rate > 0)
    }

    mutating func setPlaying(_ playing: Bool, on output: MoonlitRenderer.Output) {
        guard self.output === output else { return }
        performance.setPlaying(playing, animated: frameRate > 0)
    }

    mutating func hide(_ output: MoonlitRenderer.Output, pause: Bool) {
        // AppKit may report occlusion after the new tab has become visible.
        guard self.output === output else { return }
        self.output = nil
        if pause { pauseClock() }
    }

    private mutating func pauseClock() {
        previousTime = nil
        performance.pause()
    }

    mutating func advance(to now: TimeInterval) {
        guard frameRate > 0 else { return }
        defer {
            previousTime = now
            resuming = false
        }
        guard let previousTime else { return }
        let step = now - previousTime
        // Keep the clock across quick handoffs, but don't replay time spent
        // without a view beyond the wind and performance's 0.25s step limit.
        guard !resuming || step <= 0.25 else { return }
        wind.advance(by: step)
        performance.advance(by: step)
    }
}
