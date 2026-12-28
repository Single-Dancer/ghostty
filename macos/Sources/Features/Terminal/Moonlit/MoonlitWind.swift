import Foundation
import simd

/// A single wind drives the whole scene. Integrate velocity instead of
/// multiplying a changing speed by wall time, which would jump on each gust.
struct MoonlitWind {
    private var velocity = SIMD3<Float>(1, 0, 1)
    private var from = SIMD3<Float>(1, 0, 1)
    private var target = SIMD3<Float>(1, 0, 1)
    private var elapsed: Float = 0
    private var duration: Float = 0

    // Two independent wave phases, horizontal cloud drift and depth drift.
    private(set) var motion = SIMD4<Float>(
        .random(in: 0..<2 * .pi), .random(in: 0..<2 * .pi),
        .random(in: 0..<256), .random(in: 0..<64)
    )

    mutating func advance(by seconds: TimeInterval) {
        guard seconds > 0 else { return }
        if elapsed >= duration {
            elapsed = 0
            duration = .random(in: 2.5...6)
            from = velocity
            target = SIMD3(.random(in: 0.56...1.45), .random(in: -0.18...0.20), .random(in: 0.72...1.32))
        }
        let step = min(Float(seconds), 0.25)
        elapsed += step
        let progress = min(elapsed / duration, 1)
        velocity = from + (target - from) * (progress * progress * (3 - 2 * progress))
        let speed = velocity.x
        motion += SIMD4(0.52 * speed, 0.91 * velocity.z, 0.36 * speed, 0.053 * velocity.z) * step

        // Bound the phases for long sessions. All four noise layers use
        // quarter multiples of the 64-texel field's horizontal period.
        if motion.x > 2 * .pi { motion.x -= 2 * .pi }
        if motion.y > 2 * .pi { motion.y -= 2 * .pi }
        if motion.z > 256 { motion.z -= 256 }
        if motion.w > 64 { motion.w -= 64 }
    }

    /// Integrate unit tangents at equal arc-length intervals. The ends
    /// flutter freely while the two knots stay fixed on the instrument.
    func writeRibbon(_ points: inout [SIMD4<Float>], lower: Bool) {
        let segments = points.count / 2 - 1
        let start = lower ? segments + 1 : 0
        let length: Float = lower ? 262 : 242
        var center = lower ? SIMD2<Float>(1333, 495) : SIMD2<Float>(1335, 490)
        let delay: Float = lower ? 1.06 : 0
        let swell = motion.x - delay * 0.65
        let ripple = motion.y - delay
        let lift = velocity.y + (1 - velocity.x) * 0.23
        for index in 0...segments {
            let distance = Float(index) / Float(segments)
            let freedom = sqrt(distance)
            let wave = 8.4 * distance - ripple
            var bend: Float = lower
                ? 0.386 + 0.61 * exp(-5.8 * distance) + 0.415 * cos(6.98 * distance + 0.11)
                : 0.067 + 0.18 * exp(-6 * distance) + 0.49 * sin(6.83 * distance + 1.08)
            bend += (0.11 + 0.37 * freedom) * sin(wave + 0.18 * sin(swell))
            bend += freedom * (lift + 0.245 * sin(4.69 * distance - swell - 0.18))
            bend += 0.172 * distance * distance * sin(15.2 * distance - swell - ripple)
            let tilt = 0.186 * sin(10 * distance - ripple + 0.8) + 0.11 * sin(5.4 * distance - swell)
            if index > 0 {
                let projected = length / Float(segments) * cos(tilt)
                center += SIMD2(cos(bend), sin(bend)) * projected
            }
            points[start + index] = SIMD4(center.x, center.y, bend, tilt)
        }
    }
}
