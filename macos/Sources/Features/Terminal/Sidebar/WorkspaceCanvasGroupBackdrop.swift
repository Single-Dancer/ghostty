import SwiftUI

struct WorkspaceCanvasGroupBackdrop: View {
    let region: WorkspaceCanvasRegion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let fill = dark
            ? Color(red: 0.185, green: 0.208, blue: 0.249)
            : Color(red: 0.895, green: 0.914, blue: 0.944)
        let border = Color(red: 0.54, green: 0.64, blue: 0.79).opacity(dark ? 0.38 : 0.57)
        let shape = RoundedRectangle(cornerRadius: 19 * region.factor, style: .continuous)
        let bounds = region.bounds
        let header = region.content.minY - bounds.minY
        shape.fill(fill.opacity(0.36))
            .overlay(shape.strokeBorder(border, lineWidth: 1))
            .frame(width: bounds.width, height: bounds.height)
            .overlay(alignment: .top) {
                if header >= 13 && region.content.width >= 60 {
                    heading
                        .frame(width: region.content.width, height: header, alignment: .leading)
                        .offset(x: 2)
                }
            }
            .position(x: bounds.midX, y: bounds.midY)
    }

    private var heading: some View {
        let factor = max(0.65, region.factor)
        return HStack(spacing: 9 * factor) {
            Text(verbatim: region.name)
                .font(.system(size: 17 * factor, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.92))
                .lineLimit(1)
            Text(verbatim: String(region.count))
                .font(.system(size: 12 * factor, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.primary.opacity(0.68))
                .padding(.horizontal, 5 * factor)
                .frame(minWidth: 23 * factor, minHeight: 19 * factor)
                .background(Color.primary.opacity(0.085), in: Capsule())
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
