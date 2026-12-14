@preconcurrency import AVFoundation
import AutoColorCore
import CoreVideo
import Foundation
import Metal

/// Renders host-selected looks inside `MetalVideoCompositor`. Owns the Metal queue and texture cache for the
/// composition it belongs to (composition-scoped, never global).
struct LookFrameRenderer: FrameLookRenderer, @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let cache: CVMetalTextureCache // lint:allow — CoreVideo texture cache owned by this composition instance, required by the API
    let lookForTime: @Sendable (CMTime) -> CompiledLook?

    init(device: MTLDevice, lookForTime: @escaping @Sendable (CMTime) -> CompiledLook?) throws {
        guard let q = device.makeCommandQueue() else { throw AutoColorError.invalidConfiguration("cannot create command queue") }
        var c: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &c) == kCVReturnSuccess, let c else {
            throw AutoColorError.invalidConfiguration("cannot create CVMetalTextureCache")
        }
        self.device = device
        queue = q
        cache = c
        self.lookForTime = lookForTime
    }

    func render(source: CVPixelBuffer, destination: CVPixelBuffer, time: CMTime) throws -> Bool {
        guard let compiled = lookForTime(time) else { return false }
        guard compiled.device === device else {
            throw AutoColorError.invalidConfiguration("compiled look belongs to a different MTLDevice")
        }
        guard let cb = queue.makeCommandBuffer() else { throw AutoColorError.invalidConfiguration("cannot create command buffer") }
        try LookRenderer.encode(compiled, source: source, destination: destination, textureCache: cache, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        if let e = cb.error { throw AutoColorError.validationFailed("GPU error: \(e.localizedDescription)") }
        return true
    }
}

extension AVVideoComposition {
    /// A video composition that applies host-selected looks per frame through `MetalVideoCompositor` and
    /// `LookRenderer`. Frames pass through unchanged when `lookForTime` returns `nil`. Looks rendered from biplanar
    /// sources must be compiled with `LookCompileOptions(videoSurfaces: true)`.
    public static func grading(asset: AVAsset, device: MTLDevice,
                               lookForTime: @escaping @Sendable (CMTime) -> CompiledLook?) async throws -> AVVideoComposition {
        let provider = try LookFrameRenderer(device: device, lookForTime: lookForTime)
        return try await MetalVideoCompositor.makeComposition(asset: asset, kind: .look(provider), colorSpace: nil)
    }
}
