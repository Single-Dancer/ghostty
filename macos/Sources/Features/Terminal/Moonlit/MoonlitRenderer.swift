import IOSurface
import Metal
import QuartzCore

/// All windows share the compiled pipelines and noise volume. Only moving
/// regions are drawn here, never the full-resolution artwork itself.
final class MoonlitRenderer {
    static let shared: MoonlitRenderer? = {
        do {
            return try MoonlitRenderer()
        } catch {
            Ghostty.logger.warning("Using still background. Metal wind unavailable: \(error.localizedDescription)")
            return nil
        }
    }()

    private let device: MTLDevice
    private let worker = DispatchQueue(
        label: "com.mitchellh.ghostty.moonlit-wind", qos: .utility, autoreleaseFrequency: .workItem
    )
    private let queue: MTLCommandQueue
    private let mist: MTLRenderPipelineState
    private let pipaMist: MTLRenderPipelineState
    private let silk: MTLRenderPipelineState
    private let performance: MTLRenderPipelineState
    private let pitchAtlas: MTLTexture
    private let noise: MTLTexture
    private let initialWind = MoonlitWind()
    @MainActor private var initialFrame: IOSurfaceRef?
    private static let segments = 80
    private var points = [SIMD4<Float>](repeating: .zero, count: 2 * (segments + 1))

    private init() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw CocoaError(.featureUnsupported) }
        self.device = device
        self.queue = queue
        let library = try device.makeDefaultLibrary(bundle: .main)
        func pipeline(_ name: String) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = name
            descriptor.vertexFunction = library.makeFunction(name: name + "Vertex")
            descriptor.fragmentFunction = library.makeFunction(name: name + "Fragment")
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        mist = try pipeline("moonlitMist")
        pipaMist = try pipeline("moonlitPipaMist")
        silk = try pipeline("moonlitSilk")
        performance = try pipeline("moonlitPerformance")
        pitchAtlas = try MoonlitPitchAtlas.make(device: device)

        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .r8Unorm
        descriptor.width = 64
        descriptor.height = 64
        descriptor.depth = 64
        descriptor.usage = .shaderRead
        guard let noise = device.makeTexture(descriptor: descriptor) else { throw CocoaError(.featureUnsupported) }
        self.noise = noise
        var bytes = [UInt8](repeating: 0, count: 64 * 64 * 64)
        bytes.withUnsafeMutableBytes { buffer in
            arc4random_buf(buffer.baseAddress!, buffer.count)
            noise.replace(
                region: MTLRegionMake3D(0, 0, 0, 64, 64, 64), mipmapLevel: 0, slice: 0,
                withBytes: buffer.baseAddress!, bytesPerRow: 64, bytesPerImage: 64 * 64
            )
        }
        worker.async { [weak self] in self?.makeInitialFrame() }
    }

    // A single transparent overlay for tabs that have never drawn. It uses
    // the same artwork coordinates at every window size and no swap chain.
    private func makeInitialFrame() {
        let width = 800
        let height = 407
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        descriptor.usage = .renderTarget
        guard let surface = IOSurfaceCreate([
            kIOSurfaceWidth: width, kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4, kIOSurfacePixelFormat: 0x42475241 // BGRA
        ] as CFDictionary),
              let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0),
              let command = encode(initialWind, performance: MoonlitPerformance(), into: texture) else {
            Ghostty.logger.warning("Could not prepare the shared Moonlit frame")
            return
        }
        command.addCompletedHandler { [weak self] buffer in
            guard buffer.status == .completed else { return }
            DispatchQueue.main.async { self?.initialFrame = surface }
        }
        command.commit()
    }

    /// Keep the Metal layer visible so presentation callbacks still fire.
    /// A dropped drawable must not uncover the bare artwork underneath.
    @MainActor struct FirstFrame {
        private var placeholder: CALayer? = CALayer()
        private var retried = false

        mutating func takeRetryIfNeeded(staticFrameVisible: Bool) -> Bool {
            guard staticFrameVisible, placeholder != nil, !retried else { return false }
            retried = true
            return true
        }

        func show(_ frame: IOSurfaceRef?, on layer: CALayer) -> Bool {
            guard let placeholder, let frame, placeholder.superlayer == nil else { return false }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            // AppKit can resize the tab in a separate transaction. The
            // placeholder must track its bounds without a second animation.
            placeholder.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
            placeholder.contents = frame
            placeholder.frame = layer.bounds
            placeholder.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            layer.addSublayer(placeholder)
            return true
        }

        mutating func didPresent(at time: CFTimeInterval) -> Bool {
            guard time > 0 else { return false }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            placeholder?.removeFromSuperlayer()
            placeholder = nil
            return true
        }
    }

    /// The layer is hosted by AppKit. All animation state and Metal work
    /// run on the renderer's serial queue so nextDrawable never blocks input.
    final class Scene {
        let layer = CAMetalLayer()
        private let renderer: MoonlitRenderer
        private var wind = MoonlitWind()
        private var waitingForPresentation = true
        @MainActor private var firstFrame = FirstFrame()
        @MainActor var staticFrameVisible = false
        private var performance: MoonlitPerformance
        private var previousTime: CFTimeInterval?
        private var timer: DispatchSourceTimer?
        private var frameRate = 0

        @MainActor init(renderer: MoonlitRenderer, progress: MoonlitPerformance.Progress) {
            self.renderer = renderer
            self.performance = MoonlitPerformance(progress: progress)
            layer.device = renderer.device
            layer.pixelFormat = .bgra8Unorm
            layer.isOpaque = false
            layer.maximumDrawableCount = 2
        }

        deinit {
            timer?.cancel()
        }

        @MainActor func prepareFrame() {
            let showing = firstFrame.show(renderer.initialFrame, on: layer)
            schedule(rate: 0, redraw: true, matchInitialWind: showing)
        }

        func setPlaying(_ playing: Bool) {
            renderer.worker.async { [weak self] in
                guard let self else { return }
                performance.setPlaying(playing, animated: frameRate > 0)
            }
        }

        func schedule(rate: Int, redraw: Bool, matchInitialWind: Bool = false) {
            renderer.worker.async { [weak self] in
                guard let self else { return }
                if matchInitialWind && waitingForPresentation { wind = renderer.initialWind }
                if frameRate != rate { setFrameRate(rate) }
                if rate == 0 && redraw { render() }
            }
        }

        private func setFrameRate(_ rate: Int) {
            frameRate = rate
            timer?.cancel()
            timer = nil
            previousTime = nil
            guard rate > 0 else {
                performance.pause()
                return
            }
            let timer = DispatchSource.makeTimerSource(queue: renderer.worker)
            timer.schedule(deadline: .now(), repeating: 1 / Double(rate), leeway: .milliseconds(4))
            timer.setEventHandler { [weak self] in self?.render() }
            self.timer = timer
            timer.resume()
        }

        private func render() {
            guard layer.drawableSize.width > 0, layer.drawableSize.height > 0 else { return }
            if frameRate > 0 {
                let now = CACurrentMediaTime()
                if let previousTime {
                    let step = now - previousTime
                    wind.advance(by: step)
                    performance.advance(by: step)
                }
                previousTime = now
            }
            guard let drawable = layer.nextDrawable(),
                  let command = renderer.encode(wind, performance: performance, into: drawable.texture) else {
                if waitingForPresentation { checkPresentation(at: 0) }
                return
            }
            if waitingForPresentation {
                drawable.addPresentedHandler { [weak self] frame in
                    self?.checkPresentation(at: frame.presentedTime)
                }
            }
            command.present(drawable)
            command.commit()
        }

        private func checkPresentation(at time: CFTimeInterval) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if firstFrame.didPresent(at: time) {
                    renderer.worker.async { self.waitingForPresentation = false }
                } else if firstFrame.takeRetryIfNeeded(staticFrameVisible: staticFrameVisible) {
                    // Static scenes have no timer to recover a skipped drawable.
                    schedule(rate: 0, redraw: true)
                }
            }
        }
    }

    private func encode(
        _ wind: MoonlitWind, performance scene: MoonlitPerformance, into texture: MTLTexture
    ) -> MTLCommandBuffer? {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        guard let command = queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        command.label = "Moonlit Wind"
        var motion = wind.motion
        if scene.notes.isEmpty {
            // Metal requires the slot to be bound even when no notes are live.
            encoder.setVertexBytes(&motion, length: MemoryLayout.size(ofValue: motion), index: 1)
        } else {
            scene.notes.withUnsafeBytes { buffer in
                encoder.setVertexBytes(buffer.baseAddress!, length: buffer.count, index: 1)
            }
        }
        // A narrow strip behind the seals shares their pluck buffer and the
        // sky's noise volume. No offscreen pass or independent clock is needed.
        var counts = SIMD2<UInt32>(64, UInt32(scene.notes.count))
        encoder.setRenderPipelineState(pipaMist)
        encoder.setVertexBytes(&counts, length: MemoryLayout.size(ofValue: counts), index: 0)
        encoder.setVertexBytes(&motion, length: MemoryLayout.size(ofValue: motion), index: 2)
        encoder.setFragmentTexture(noise, index: 0)
        encoder.setFragmentBytes(&motion, length: MemoryLayout.size(ofValue: motion), index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 2 * (Int(counts.x) + 1))

        encoder.setRenderPipelineState(performance)
        encoder.setFragmentTexture(pitchAtlas, index: 0)
        var moonLight = scene.moonLight
        encoder.setVertexBytes(&moonLight, length: MemoryLayout.size(ofValue: moonLight), index: 0)
        // Skip expired string/stop pairs at the front. The moon stays at 4
        // and each drifting name retains its own quad starting at 5.
        let ringing = scene.notes.prefix(2).prefix { $0.age < 0.94 }.count
        encoder.drawPrimitives(
            type: .triangleStrip, vertexStart: 0, vertexCount: 4,
            instanceCount: 2 * ringing + 1 + scene.notes.count, baseInstance: 4 - 2 * ringing
        )

        encoder.setRenderPipelineState(mist)
        encoder.setFragmentTexture(noise, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 2)

        // Both spines fit in one inline Metal argument (< 4 KiB).
        wind.writeRibbon(&points, lower: false)
        wind.writeRibbon(&points, lower: true)
        var segments = UInt32(Self.segments)
        encoder.setRenderPipelineState(silk)
        points.withUnsafeBytes { buffer in
            encoder.setVertexBytes(buffer.baseAddress!, length: buffer.count, index: 0)
        }
        encoder.setVertexBytes(&motion, length: MemoryLayout.size(ofValue: motion), index: 1)
        encoder.setVertexBytes(&segments, length: MemoryLayout<UInt32>.size, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: points.count, instanceCount: 2)
        encoder.endEncoding()
        return command
    }
}
