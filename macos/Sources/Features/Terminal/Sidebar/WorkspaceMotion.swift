import SwiftUI

enum WorkspaceMotion {
    private static let rowLimit = 20
    private static let rowHeight: CGFloat = 42
    private static let maximumExtent = CGFloat(rowLimit) * rowHeight

    static func spring(extent: CGFloat) -> Animation {
        // At fixed stiffness, response is proportional to sqrt(mass).
        // Bound the mass so even a full sidebar stays responsive. A persistent
        // spring carries velocity through reversals without adding bounce.
        let relativeMass = 0.5 + min(1, max(0, extent) / maximumExtent)
        return .spring(response: 0.17 * sqrt(relativeMass), dampingFraction: 1)
    }

    static func disclosureSpring(rowCount: Int) -> Animation? {
        // Collapsed rows aren't mounted yet. Estimate their height once at
        // click time, avoiding a second layout just to choose a spring.
        guard rowCount <= rowLimit else { return nil }
        return spring(extent: CGFloat(rowCount) * rowHeight)
    }

    static func disclosureProgress(_ value: CGFloat, target: CGFloat) -> CGFloat {
        // Retire the spring's subpixel tail so a closed stack can unmount
        // once even the longest animated list has under half a point left.
        if abs(value - target) * maximumExtent < 0.5 { return target }
        return min(1, max(0, value))
    }
}
