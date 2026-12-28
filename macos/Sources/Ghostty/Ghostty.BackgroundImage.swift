import AppKit
import AVFoundation
import GhosttyKit
import ImageIO
import UniformTypeIdentifiers

extension Ghostty {
    /// A window uses the same placement rules as the Metal background shader.
    struct BackgroundImage {
        enum Fit: String {
            case contain, cover, stretch, none
        }

        let image: CGImage
        let movie: AVURLAsset?
        let hasMoonlitWind: Bool
        let opacity: Double
        let fit: Fit
        private let anchor: CGPoint
        let repeats: Bool

        private static func file(in config: Config) -> (url: URL, optional: Bool)? {
            guard let handle = config.config else { return nil }
            var path = ghostty_config_path_s()
            let key = "background-image"
            guard ghostty_config_get(handle, &path, key, UInt(key.utf8.count)), let filename = path.path else { return nil }
            return (URL(fileURLWithPath: String(cString: filename)), path.optional)
        }

        /// Get the first frame without blocking window creation. This is also
        /// the poster to display while preparing playback or reducing motion.
        @MainActor
        static func loadMovie(config: Config) async -> Self? {
            guard let file = file(in: config), file.url.pathExtension.lowercased() == "mp4" else { return nil }
            let asset = AVURLAsset(url: file.url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            do {
                let duration = try await asset.load(.duration)
                guard duration.isNumeric, duration.seconds > 0 else { throw CocoaError(.fileReadCorruptFile) }
                let frame = try await generator.image(at: .zero)
                try Task.checkCancellation()
                return Self(config: config, image: frame.image, movie: asset)
            } catch {
                if !Task.isCancelled && !file.optional {
                    Ghostty.logger.warning("Cannot load background movie: \(error.localizedDescription, privacy: .private)")
                }
                return nil
            }
        }

        init?(config: Config) {
            guard let file = Self.file(in: config), file.url.pathExtension.lowercased() != "mp4" else { return nil }
            guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil),
                  let type = CGImageSourceGetType(source) as String?,
                  type == UTType.png.identifier || type == UTType.jpeg.identifier,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                if !file.optional {
                    Ghostty.logger.warning("Could not load the shared terminal background at \(file.url.path, privacy: .private)")
                }
                return nil
            }
            self.init(config: config, image: image, movie: nil)
        }

        private init?(config: Config, image: CGImage, movie: AVURLAsset?) {
            guard let handle = config.config else { return nil }
            var alpha: Float = 0
            var tile = false
            var fitName: UnsafePointer<CChar>?
            var positionName: UnsafePointer<CChar>?
            var animation: UnsafePointer<CChar>?
            func read(_ key: String, _ value: UnsafeMutableRawPointer) -> Bool {
                ghostty_config_get(handle, value, key, UInt(key.utf8.count))
            }
            guard read("background-image-opacity", &alpha), alpha.isFinite, alpha > 0,
                  read("background-image-fit", &fitName), let fitName, let fit = Fit(rawValue: String(cString: fitName)),
                  read("background-image-position", &positionName), let positionName,
                  read("background-image-animation", &animation), let animation,
                  read("background-image-repeat", &tile) else { return nil }

            self.image = image
            self.movie = movie
            self.hasMoonlitWind = movie == nil && String(cString: animation) == "moonlit-pipa"
            self.opacity = Double(alpha)
            self.fit = fit
            let position = String(cString: positionName)
            self.anchor = CGPoint(
                x: position.hasSuffix("-left") ? 0 : (position.hasSuffix("-right") ? 1 : 0.5),
                y: position.hasPrefix("top-") ? 0 : (position.hasPrefix("bottom-") ? 1 : 0.5)
            )
            self.repeats = tile && movie == nil && !hasMoonlitWind
        }

        /// Compare against the placed image, so changing the height or the
        /// artwork can change the cutoff without a fixed window breakpoint.
        func shouldHide(in size: CGSize, displayScale: CGFloat) -> Bool {
            guard !repeats, size.width > 0, size.height > 0 else { return false }
            let placed = frame(in: size, displayScale: displayScale)
            return size.width < placed.width * 0.6
        }

        func frame(in size: CGSize, displayScale: CGFloat) -> CGRect {
            let pixels = CGSize(width: image.width, height: image.height)
            let ratio: CGFloat
            switch fit {
            case .contain: ratio = min(size.width / pixels.width, size.height / pixels.height)
            case .cover: ratio = max(size.width / pixels.width, size.height / pixels.height)
            case .stretch: return CGRect(origin: .zero, size: size)
            case .none: ratio = 1 / displayScale
            }
            let width = pixels.width * ratio
            let height = pixels.height * ratio
            let x = (size.width - width) * anchor.x
            let y = (size.height - height) * anchor.y
            return CGRect(x: x, y: y, width: width, height: height)
        }
    }
}
