import AppKit
import AVFoundation
import GhosttyKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct TerminalWindowBackgroundTests {
    /// Load through the real config parser, including relative image paths.
    private func background(_ settings: String, path: String? = "wall.png") throws -> Ghostty.BackgroundImage? {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: directory.appendingPathComponent("wall.png"))
        let file = directory.appendingPathComponent("config.ghostty")
        let text = (path.map { "background-image = \($0)\n" } ?? "") + settings + "\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let config = Ghostty.Config(at: file.path)
        try #require(config.errors.isEmpty)
        return config.backgroundImage
    }

    @Test func coverHidesBelowSixtyPercentAndReturnsWhenWidened() throws {
        let image = try #require(try background("""
        background-image-fit = cover
        background-image-position = center-right
        background-image-opacity = 0.3
        """))
        #expect(abs(image.opacity - 0.3) < 0.0001)
        let size = CGSize(width: 300, height: 300)
        #expect(image.frame(in: size, displayScale: 2) == CGRect(x: -300, y: 0, width: 600, height: 300))
        for width in [600, 360, 359, 240, 360, 800] {
            #expect(image.shouldHide(in: CGSize(width: width, height: 300), displayScale: 2) == (width < 360))
        }
        // A shorter window of the same width can still show the full composition.
        #expect(!image.shouldHide(in: CGSize(width: 240, height: 120), displayScale: 1))
    }

    @Test func completeAndTiledImagesStayVisible() throws {
        let size = CGSize(width: 120, height: 300)
        let contained = try #require(try background("background-image-position = bottom-left"))
        #expect(contained.frame(in: size, displayScale: 2) == CGRect(x: 0, y: 240, width: 120, height: 60))
        #expect(!contained.shouldHide(in: size, displayScale: 2))
        let stretched = try #require(try background("background-image-fit = stretch"))
        #expect(stretched.frame(in: size, displayScale: 2) == CGRect(origin: .zero, size: size))
        #expect(!stretched.shouldHide(in: size, displayScale: 2))
        let tiled = try #require(try background("background-image-fit = cover\nbackground-image-repeat = true"))
        #expect(!tiled.shouldHide(in: size, displayScale: 2))
    }

    @Test func unscaledImageUsesPhysicalPixels() throws {
        let image = try #require(try background("background-image-fit = none"))
        let size = CGSize(width: 4, height: 8)
        #expect(image.frame(in: size, displayScale: 2) == CGRect(x: 0, y: 3, width: 4, height: 2))
        #expect(!image.shouldHide(in: size, displayScale: 2))
        #expect(image.shouldHide(in: size, displayScale: 1))
    }

    @Test func unavailableImageDoesNotTakeOverTheSurface() throws {
        #expect(Ghostty.Config(config: nil).backgroundImage == nil)
        #expect(try background("", path: "") == nil)
        #expect(try background("", path: "?missing.png") == nil)
        #expect(try background("background-image-opacity = 0") == nil)
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func standaloneSurfaceDefaultsToItsOwnImageWhenTheViewAttaches() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null" // Keep the test surface detached from a PTY.
        let view = Ghostty.SurfaceView(try #require(app.app), baseConfig: config)
        #expect(!ghostty_surface_config_new().defer_background_image)
        #expect(config.withCValue(view: view) { $0.defer_background_image })
        #expect(view.backgroundImageMode == GHOSTTY_BACKGROUND_IMAGE_HIDDEN)
        // A standalone surface has no window wallpaper to replace its own image.
        let size = CGSize(width: 800, height: 400)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Ghostty.SurfaceRepresentable(view: view, size: size))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(view.backgroundImageMode == GHOSTTY_BACKGROUND_IMAGE_SURFACE)
    }

    // The native app must outlive any surfaces retained by AppKit after the windows close.
    private static let moonlitApp = Result {
        let config = try TemporaryConfig("""
        background-image-animation = moonlit-pipa
        background-image-fit = cover
        background-opacity = 1
        background-blur = false
        """)
        return Ghostty.App(configPath: config.temporaryFile.path)
    }

    private func waitFor(_ step: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(condition(), "Timed out waiting for \(step)")
    }

    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func littleTerminalUsesTheSameWallpaperAsAnOrdinaryWindow() async throws {
        let app = try Self.moonlitApp.get()
        try #require(app.app != nil && app.config.errors.isEmpty)
        try #require(app.config.backgroundImage?.hasMoonlitWind == true)
        var config = Ghostty.SurfaceConfiguration()
        config.command = "/bin/sleep 60"
        config.workingDirectory = "/private/tmp"
        let ordinary = TerminalController(app, withBaseConfig: config)
        config.command = "/bin/sh"
        let little = LittleTerminalController(app, baseConfig: config, sizes: .init())
        defer {
            little.window?.close()
            ordinary.window?.close()
        }
        let reference = try #require(ordinary.window)
        ordinary.sidebar.applyLayout(mode: .light, visible: false, lightTabPosition: nil)
        reference.orderBack(nil)
        little.animateIn()
        let panel = try #require(little.window)
        let ordinaryView = try #require(ordinary.surfaceTree.first)
        let littleView = try #require(little.surfaceTree.first)
        for width in [800, 320, 800] {
            let size = NSSize(width: width, height: 500)
            for window in [reference, panel] {
                window.setContentSize(size)
                window.contentView?.layoutSubtreeIfNeeded()
            }
            let mode = width == 320 ? GHOSTTY_BACKGROUND_IMAGE_HIDDEN : GHOSTTY_BACKGROUND_IMAGE_WINDOW
            try await waitFor("wallpaper mode \(mode) at width \(width)") {
                ordinaryView.backgroundImageMode == mode && littleView.backgroundImageMode == mode
            }
            #expect(ordinary.surfaceTree.first === ordinaryView)
            #expect(little.surfaceTree.first === littleView)
        }
        try await checkBackgroundColorChanges(in: panel, view: littleView)
    }

    private func checkBackgroundColorChanges(in panel: NSWindow, view: Ghostty.SurfaceView) async throws {
        let surface = try #require(view.surfaceModel)
        func applyBackground(_ hex: String) async throws {
            let config = try TemporaryConfig("background = \(hex)\nbackground-opacity = 1\nbackground-blur = false")
            try #require(config.errors.isEmpty)
            ghostty_surface_update_config(surface.unsafeCValue, try #require(config.config))
            try await waitFor("configured background \(hex)") {
                view.backgroundColor == nil && view.derivedConfig.backgroundColor == config.backgroundColor &&
                    panel.isOpaque && panel.backgroundColor == NSColor(config.backgroundColor).withAlphaComponent(1)
            }
        }

        try await applyBackground("132435")
        surface.sendText(#"printf '\033]11;#195AC8\007'"#)
        surface.sendKeyEvent(.init(key: .enter))
        let override = Color(red: 0x19 / 255.0, green: 0x5A / 255.0, blue: 0xC8 / 255.0)
        try await waitFor("OSC 11 background") {
            view.backgroundColor == override && panel.backgroundColor == NSColor(override).withAlphaComponent(1)
        }
        try await applyBackground("364758")
    }

    @Test func emptyConfigUsesBundledMoonlitScene() throws {
        let scene = try #require(try background("", path: nil))
        #expect(scene.hasMoonlitWind)
        #expect(scene.image.width == 1586 && scene.image.height == 992)
        #expect(abs(scene.opacity - 0.3) < 0.0001)
        #expect(scene.fit == .cover)
        let size = CGSize(width: 1200, height: 992)
        #expect(scene.frame(in: size, displayScale: 2).maxX == size.width)
        #expect(scene.shouldHide(in: CGSize(width: 390, height: 844), displayScale: 2))
        #expect(!scene.shouldHide(in: size, displayScale: 2))
    }

    @Test func bundledSceneRespectsExplicitOverrides() throws {
        let still = try #require(try background("""
        background-image-animation = none
        background-image-opacity = 1
        background-image-fit = contain
        background-image-position = center
        """, path: nil))
        #expect(!still.hasMoonlitWind)
        #expect(still.opacity == 1)
        #expect(still.fit == .contain)
        #expect(still.frame(in: CGSize(width: 2000, height: 992), displayScale: 1).midX == 1000)
        #expect(try background("background-image-opacity = 0", path: nil) == nil)
    }

    @Test func customArtworkOnlyAnimatesWhenRequested() throws {
        let still = try #require(try background(""))
        #expect(!still.hasMoonlitWind)
        #expect(still.image.width == 8 && still.image.height == 4)
        #expect(still.opacity == 1)
        #expect(still.fit == .contain)
        let scene = try #require(try background("""
        background-image-animation = moonlit-pipa
        background-image-repeat = true
        background-image-fit = cover
        """))
        #expect(scene.hasMoonlitWind)
        #expect(scene.movie == nil)
        #expect(!scene.repeats)
        #expect(scene.shouldHide(in: CGSize(width: 300, height: 300), displayScale: 2))
        #expect(!scene.shouldHide(in: CGSize(width: 600, height: 300), displayScale: 2))
    }

    @Test func themeReplayPreservesBackgroundSettingsBeforeThePath() throws {
        let image = try #require(try background("""
        theme = Catppuccin Mocha
        background-image-fit = stretch
        background-image-opacity = 0.6
        background-image = wall.png
        """, path: nil))
        #expect(!image.hasMoonlitWind)
        #expect(image.fit == .stretch)
        #expect(abs(image.opacity - 0.6) < 0.0001)
    }

    @Test func windRespondsToVisibilityPowerAndAccessibility() {
        func rate(
            visible: Bool = true, key: Bool = true, reduced: Bool = false,
            lowPower: Bool = false, thermal: ProcessInfo.ThermalState = .nominal
        ) -> Int {
            MoonlitWindView.frameRate(
                visible: visible, key: key, reduceMotion: reduced, lowPower: lowPower, thermal: thermal
            )
        }
        #expect(rate() == 20)
        #expect(rate(key: false) == 10)
        #expect(rate(thermal: .fair) == 10)
        #expect(rate(lowPower: true) == 6)
        #expect(rate(visible: false) == 0)
        #expect(rate(reduced: true, lowPower: true) == 0)
        #expect(rate(thermal: .serious) == 0)
        #expect(rate(thermal: .critical) == 0)
        for size in [CGSize(width: 7000, height: 4100), CGSize(width: 800, height: 1400)] {
            let pixels = MoonlitWindView.drawableSize(for: size)
            #expect(pixels.width <= 1200 && pixels.height <= 564)
        }
    }

    @Test func cloudDriftContinuesPastTheMoviePeriodAndKnotsStayFixed() {
        var wind = MoonlitWind()
        let start = wind.motion
        var points = [SIMD4<Float>](repeating: .zero, count: 162)
        for _ in 0..<240 { wind.advance(by: 0.05) }
        #expect(abs(wind.motion.z - start.z) > 1)
        wind.writeRibbon(&points, lower: false)
        wind.writeRibbon(&points, lower: true)
        #expect(points[0].x == 1335 && points[0].y == 490)
        #expect(points[81].x == 1333 && points[81].y == 495)
        for index in 1..<points.count where index != 81 {
            let delta = points[index] - points[index - 1]
            let projected = hypot(delta.x, delta.y)
            let length: Float = index < 81 ? 242 : 262
            #expect(abs(projected / cos(points[index].w) - length / 80) < 0.001)
        }
        let beforeSleep = wind.motion
        wind.advance(by: 3600)
        #expect(abs(wind.motion.z - beforeSleep.z) < 0.14 || beforeSleep.z > 255)
    }

    @Test func movieUsesOnePosterAndTheSameCropRules() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config.ghostty")
        try """
        background-image = wind.MP4
        background-image-fit = cover
        background-image-position = center-right
        background-image-repeat = true
        background-image-opacity = 0.3
        """.write(to: file, atomically: true, encoding: .utf8)
        try await writeMovie(to: directory.appendingPathComponent("wind.MP4"))
        let config = Ghostty.Config(at: file.path)
        #expect(config.backgroundImage == nil)
        let loaded = await Ghostty.BackgroundImage.loadMovie(config: config)
        let movie = try #require(loaded)
        let asset = try #require(movie.movie)
        #expect(!movie.repeats)
        #expect(!movie.hasMoonlitWind)
        #expect(abs(movie.opacity - 0.3) < 0.0001)
        #expect(movie.image.width == 128 && movie.image.height == 64)
        #expect(movie.shouldHide(in: CGSize(width: 300, height: 300), displayScale: 1))
        #expect(!movie.shouldHide(in: CGSize(width: 600, height: 300), displayScale: 1))
        let view = TerminalBackgroundMovie.PlaybackView(asset: asset)
        let layer = try #require(view.layer as? AVPlayerLayer)
        #expect(layer.player?.isMuted == true)
        #expect(layer.player?.rate == 0)
        #expect(view.hitTest(.zero) == nil)
    }

    @Test func unavailableMovieLeavesTheTerminalBackgroundAlone() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).ghostty")
        defer { try? FileManager.default.removeItem(at: file) }
        try "background-image = ?\(UUID()).mp4\n".write(to: file, atomically: true, encoding: .utf8)
        let config = Ghostty.Config(at: file.path)
        #expect(config.backgroundImage == nil)
        let movie = await Ghostty.BackgroundImage.loadMovie(config: config)
        #expect(movie == nil)
    }

    /// A small local clip avoids bundling an external movie in the test target.
    private func writeMovie(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 64,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixels: CVPixelBuffer?
        let result = CVPixelBufferCreate(nil, 128, 64, kCVPixelFormatType_32BGRA, nil, &pixels)
        try #require(result == kCVReturnSuccess)
        let buffer = try #require(pixels)
        try #require(adaptor.append(buffer, withPresentationTime: .zero))
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }
}
