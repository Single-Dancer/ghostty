import IOSurface
import Metal

/// Keep the texture and its backing surface together while rendering a
/// frame or displaying it on any of the group's layers.
final class MoonlitFrame: @unchecked Sendable {
    let surface: IOSurfaceRef
    let texture: MTLTexture

    init?(device: MTLDevice, width: Int, height: Int) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        descriptor.usage = .renderTarget
        guard let surface = IOSurfaceCreate([
            kIOSurfaceWidth: width, kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4, kIOSurfacePixelFormat: 0x42475241 // BGRA
        ] as CFDictionary),
              let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else { return nil }
        self.surface = surface
        self.texture = texture
    }
}

/// One pool per tab group, accessed only on the renderer's serial queue.
/// Allow two in-flight renders and one displayed frame. If all slots are
/// pinned, keep displaying the last frame and let the animation run.
struct MoonlitFramePool {
    private var frames: [MoonlitFrame] = []
    var isFull: Bool { frames.count == 3 }

    mutating func relinquish(_ frame: MoonlitFrame) {
        frames.removeAll { $0 === frame }
    }

    mutating func acquire(device: MTLDevice, size: CGSize) -> MoonlitFrame? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        let width = Int(size.width)
        let height = Int(size.height)
        for index in frames.indices {
            // Core Animation can still be reading an old surface after
            // the main thread has already replaced its layer's contents.
            guard isKnownUniquelyReferenced(&frames[index]), !IOSurfaceIsInUse(frames[index].surface) else { continue }
            let texture = frames[index].texture
            if texture.width == width, texture.height == height { return frames[index] }
            frames.remove(at: index)
            break
        }
        guard !isFull else { return nil }
        guard let frame = MoonlitFrame(device: device, width: width, height: height) else {
            Ghostty.logger.warning("Could not allocate a Moonlit frame")
            return nil
        }
        frames.append(frame)
        return frame
    }
}
