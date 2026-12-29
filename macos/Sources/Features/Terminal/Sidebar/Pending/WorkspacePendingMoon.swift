import AppKit

/// A single sweep on arrival. Clearing during the sweep fades the actual
/// visible frame, so the moon never flashes to full brightness on the way out.
enum WorkspacePendingMoon {
    case illuminate, fade

    var duration: TimeInterval { self == .illuminate ? 1.4 : 0.44 }

    static func transition(from previous: Int, to next: Int, reduceMotion: Bool) -> Self? {
        guard !reduceMotion, (previous == 0) != (next == 0) else { return nil }
        return next == 0 ? .fade : .illuminate
    }

    func frame(from source: NSImage, scale: CGFloat, elapsed: TimeInterval) -> NSImage? {
        let size = NSSize(width: 22, height: 22)
        let side = Int((size.width * scale).rounded())
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bitmapFormat: [], bytesPerRow: 0, bitsPerPixel: 32
        ), let pixels = bitmap.bitmapData else { return nil }
        bitmap.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        source.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        context.cgContext.flush()
        NSGraphicsContext.restoreGraphicsState()

        let position = smooth((elapsed + 0.04) / 1.28) * 1.32 - 0.16
        let brightness = self == .fade ? 0 : smooth(elapsed / 0.15) * (1 - smooth((elapsed - 0.94) / 0.46))
        let remaining = 1 - smooth(elapsed / duration)
        let unit = 1 / Double(side)
        for row in 0..<side {
            let scanline = pixels.advanced(by: row * bitmap.bytesPerRow)
            let vertical = (Double(row) + 0.5) * unit
            for column in 0..<side {
                let pixel = scanline.advanced(by: column * 4)
                let alpha = Double(pixel[3])
                guard alpha > 0 else { continue }
                let luma = (Double(pixel[0]) * 54 + Double(pixel[1]) * 183 + Double(pixel[2]) * 19) / 256
                let diagonal = 0.58 * vertical + 0.42 * (1 - (Double(column) + 0.5) * unit)
                let saturation = self == .fade ? remaining : smooth((elapsed - 0.53 * diagonal) / 0.46)
                // Limit the glint to the bright paper. Dark ink and the
                // premultiplied alpha of the outer silhouette stay intact.
                let glow = brightness * smooth(1 - abs(diagonal - position) / 0.19)
                let glint = glow * 0.64 * smooth((luma / alpha - 0.09) * 3.7)
                for channel in 0..<3 {
                    let tone = luma * (1 - saturation) + Double(pixel[channel]) * saturation
                    pixel[channel] = UInt8(clamping: Int((tone * (1 - glint) + alpha * glint).rounded()))
                }
            }
        }
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    private func smooth(_ value: Double) -> Double {
        let amount = max(0, min(1, value))
        return amount * amount * (3 - 2 * amount)
    }
}
