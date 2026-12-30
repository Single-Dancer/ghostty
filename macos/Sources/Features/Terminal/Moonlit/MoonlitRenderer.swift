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
    @MainActor private var initialFrame: MoonlitFrame?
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
        guard let frame = MoonlitFrame(device: device, width: 800, height: 407),
              let command = encode(initialWind, performance: MoonlitPerformance(), into: frame.texture) else {
            Ghostty.logger.warning("Could not prepare the shared Moonlit frame")
            return
        }
        command.addCompletedHandler { [weak self] buffer in
            guard buffer.status == .completed else { return }
            DispatchQueue.main.async { self?.initialFrame = frame }
        }
        command.commit()
    }

    @MainActor func makeLayer() -> CALayer {
        let layer = CALayer()
        layer.isOpaque = false
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
        return layer
    }

    /// A fresh output identifies each selection, even when reusing the same
    /// layer. Only the serial renderer queue accesses renderSize.
    final class Output: @unchecked Sendable {
        @MainActor let layer: CALayer
        fileprivate var renderSize = CGSize.zero
        @MainActor fileprivate var requestedSize = CGSize.zero {
            didSet { retrySequence = nil }
        }
        @MainActor var staticFrameVisible = false {
            didSet { if !staticFrameVisible { retrySequence = nil } }
        }
        @MainActor fileprivate var retrySequence: UInt64?
        @MainActor private var displayedFrame: MoonlitFrame?

        @MainActor init(layer: CALayer, frame: MoonlitFrame?) {
            self.layer = layer
            display(frame)
        }

        @MainActor func retryIfNeeded(
            for sequence: UInt64, after renders: DispatchGroup?, _ redraw: @escaping @MainActor @Sendable () -> Void
        ) {
            guard staticFrameVisible, retrySequence == nil else { return }
            retrySequence = sequence
            // A static view has no timer. On a full pool, wait for older
            // renders and give Core Animation time to release their slots.
            let retry: @Sendable () -> Void = { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                    guard self?.retrySequence == sequence else { return }
                    redraw()
                }
            }
            if let renders { renders.notify(queue: .main, execute: retry) } else { retry() }
        }

        @MainActor fileprivate func display(_ frame: MoonlitFrame?) {
            // The wind and notes are translucent. Blending the handoff
            // frame over a tab's previous contents would draw both at once.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = frame?.surface
            CATransaction.commit()
            displayedFrame = frame
            retrySequence = nil
        }

        @MainActor fileprivate func hide(unlessReusedBy current: Output?) {
            if current?.layer === layer {
                displayedFrame = nil
            } else {
                display(nil)
            }
        }
    }

    /// One clock per tab group. All mutations of the simulation, timer and
    /// active output are ordered on the renderer's serial queue.
    final class Scene: @unchecked Sendable {
        private let renderer: MoonlitRenderer
        private var playback: MoonlitPlayback
        private var timer: DispatchSourceTimer?
        private var frames = MoonlitFramePool()
        private let inFlight = DispatchGroup()
        private var sequence: UInt64 = 0
        @MainActor private weak var latestOutput: Output?
        @MainActor private var lastFrame: MoonlitFrame?
        @MainActor private var lastCompleted: UInt64 = 0

        @MainActor init(renderer: MoonlitRenderer, copying source: Scene? = nil) {
            self.renderer = renderer
            playback = MoonlitPlayback(wind: renderer.initialWind)
            guard let source else { return }
            let inherited = source.lastFrame
            lastFrame = inherited
            renderer.worker.async { [weak self] in
                // A detached, hidden window may retain its snapshot indefinitely.
                if let inherited { source.frames.relinquish(inherited) }
                self?.playback = MoonlitPlayback(wind: source.playback.wind, performance: source.playback.performance)
            }
        }

        deinit {
            timer?.cancel()
        }

        @MainActor func makeOutput(for layer: CALayer, size: CGSize) -> Output {
            let output = Output(layer: layer, frame: lastFrame ?? renderer.initialFrame)
            latestOutput = output
            resize(output, to: size)
            return output
        }

        @MainActor func resize(_ output: Output, to size: CGSize) {
            guard output.requestedSize != size else { return }
            output.requestedSize = size
            renderer.worker.async { [weak output] in output?.renderSize = size }
        }

        /// Drawing an incoming tab before AppKit selects it must neither
        /// advance time nor take the clock away from the current tab.
        func prepareFrame(on output: Output) {
            renderer.worker.async { [weak self, weak output] in
                guard let self, let output else { return }
                render(on: output)
            }
        }

        @MainActor func show(_ output: Output, rate: Int, playing: Bool, redraw: Bool) {
            latestOutput = output
            renderer.worker.async { [weak self, weak output] in
                guard let self, let output else { return }
                let previousRate = playback.frameRate
                playback.show(output, rate: rate, playing: playing)
                if previousRate != rate { updateTimer() }
                // A new timer fires immediately, including after a pause.
                if redraw && (rate == 0 || previousRate == rate) { render(on: output) }
            }
        }

        @MainActor func hide(_ output: Output, pause: Bool) {
            if latestOutput === output { latestOutput = nil }
            output.hide(unlessReusedBy: latestOutput)
            renderer.worker.async { [weak self] in
                guard let self else { return }
                playback.hide(output, pause: pause)
                if playback.frameRate == 0 { stopTimer() }
                if pause && playback.output == nil { frames = MoonlitFramePool() }
            }
        }

        func setPlaying(_ playing: Bool, on output: Output) {
            renderer.worker.async { [weak self, weak output] in
                guard let output else { return }
                self?.playback.setPlaying(playing, on: output)
            }
        }

        private func stopTimer() {
            timer?.cancel()
            timer = nil
        }

        private func updateTimer() {
            stopTimer()
            let rate = playback.frameRate
            guard rate > 0 else { return }
            let timer = DispatchSource.makeTimerSource(queue: renderer.worker)
            timer.schedule(deadline: .now(), repeating: 1 / Double(rate), leeway: .milliseconds(4))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }

        private func tick() {
            guard playback.frameRate > 0, let output = playback.output else {
                stopTimer()
                return
            }
            playback.advance(to: CACurrentMediaTime())
            render(on: output)
        }

        private func render(on output: Output) {
            let size = output.renderSize
            guard size.width > 0, size.height > 0 else { return }
            sequence += 1
            let submitted = sequence
            let complete: @Sendable (MoonlitFrame?, Bool) -> Void = { [weak self, weak output] frame, busy in
                DispatchQueue.main.async { [weak self, weak output] in
                    guard let output, output.requestedSize == size else { return }
                    self?.didComplete(on: output, sequence: submitted, frame: frame, poolBusy: busy)
                }
            }
            guard let frame = frames.acquire(device: renderer.device, size: size) else {
                complete(nil, frames.isFull)
                return
            }
            guard let command = renderer.encode(playback.wind, performance: playback.performance, into: frame.texture) else {
                complete(nil, false)
                return
            }
            inFlight.enter()
            command.addCompletedHandler { [inFlight] buffer in
                complete(buffer.status == .completed ? frame : nil, false)
                inFlight.leave()
            }
            command.commit()
        }

        @MainActor func didComplete(on output: Output, sequence: UInt64, frame: MoonlitFrame?, poolBusy: Bool = false) {
            // Earlier animated frames can finish after the first static
            // request. They must not replace it or cancel its pending retry.
            guard latestOutput === output, sequence > lastCompleted, sequence > (output.retrySequence ?? 0) else { return }
            if let frame {
                guard output.requestedSize == CGSize(width: frame.texture.width, height: frame.texture.height) else { return }
                lastCompleted = sequence
                lastFrame = frame
                output.display(frame)
            } else {
                output.retryIfNeeded(for: sequence, after: poolBusy ? inFlight : nil) { [weak self, weak output] in
                    guard let self, let output, latestOutput === output, sequence > lastCompleted else { return }
                    prepareFrame(on: output)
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
