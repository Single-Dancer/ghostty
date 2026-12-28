import CoreText
import Foundation
import Metal

/// Rasterize each vertical inscription once for all windows. One slice per
/// pitch keeps the texture filter from sampling characters in adjacent names.
enum MoonlitPitchAtlas {
    static func make(device: MTLDevice) throws -> MTLTexture {
        let names = MoonlitPerformance.pitchNames
        let width = 48
        let height = 3 * width
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.textureType = .type2DArray
        descriptor.arrayLength = names.count
        descriptor.usage = .shaderRead
        guard let atlas = device.makeTexture(descriptor: descriptor),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
              ), let pixels = context.data else { throw CocoaError(.featureUnsupported) }

        let font = try sealFont()
        for (index, name) in names.enumerated() {
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            try draw(name, font: font, context: context)
            atlas.replace(
                region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, slice: index,
                withBytes: pixels, bytesPerRow: width, bytesPerImage: width * height
            )
        }
        return atlas
    }

    // Keep the subset private to the Metal atlas. Registering it with the
    // system could affect font fallback in the terminal itself.
    static func sealFont() throws -> CTFont {
        guard let url = Bundle.main.url(forResource: "MoonlitSeal", withExtension: "otf") else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        guard let provider = CGDataProvider(url: url as CFURL), let face = CGFont(provider) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return CTFontCreateWithGraphicsFont(face, 42, nil, nil)
    }

    private static func draw(_ name: String, font: CTFont, context: CGContext) throws {
        let center = CGPoint(x: CGFloat(context.width) / 2, y: CGFloat(context.height) / 2)
        context.setFillColor(gray: 1, alpha: 1)
        context.setShadow(offset: .zero, blur: 4, color: CGColor(gray: 1, alpha: 0.28))
        for (row, character) in name.utf16.enumerated() {
            // The subset maps the modern pitch names directly to seal forms.
            var code = character
            var glyph = CGGlyph()
            guard CTFontGetGlyphsForCharacters(font, &code, &glyph, 1) else {
                throw CocoaError(.formatting)
            }
            let bounds = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, nil, 1)
            let offset = (CGFloat(name.utf16.count - 1) / 2 - CGFloat(row)) * 44
            var origin = CGPoint(x: center.x - bounds.midX, y: center.y + offset - bounds.midY)
            CTFontDrawGlyphs(font, &glyph, &origin, 1, context)
        }
    }
}
