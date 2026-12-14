import AutoColorCore
import CoreVideo
import Foundation
import Metal
import os

/// Loads the single bundled shader source and compiles it with safe math (B.1).
package enum MetalShaderLibrary {
    package static func load(device: MTLDevice) throws -> MTLLibrary {
        // B.1 path 1: precompiled metallib (Xcode builds). Require the newest kernel so a stale library is never used.
        if let lib = try? device.makeDefaultLibrary(bundle: Bundle.module), lib.functionNames.contains("look_apply_rgba") {
            return lib
        }
        // B.1 path 2: compile the single shader source (`swift test`). `.process` places it at the bundle root.
        guard let url = Bundle.module.url(forResource: "AutoColor", withExtension: "metal")
            ?? Bundle.module.url(forResource: "AutoColor", withExtension: "metal", subdirectory: "Shaders") else {
            throw AutoColorError.shaderCompilationFailed("AutoColor.metal not found in bundle")
        }
        let source = try String(contentsOf: url, encoding: .utf8)
        let options = MTLCompileOptions()
        if #available(macOS 15, iOS 18, *) {
            options.mathMode = .safe
        } else {
            options.fastMathEnabled = false
        }
        do {
            return try device.makeLibrary(source: source, options: options)
        } catch {
            throw AutoColorError.shaderCompilationFailed(error.localizedDescription)
        }
    }
}

/// Bounded single-entry cache for the intermediate RGB texture (instance-scoped, never global).
private final class TextureSlot: Sendable {
    let state = OSAllocatedUnfairLock<MTLTexture?>(uncheckedState: nil)
}

/// A LUT table uploaded to a GPU buffer.
package final class GPULUTBuffer: @unchecked Sendable {
    package let buffer: MTLBuffer
    package let size: Int

    init(buffer: MTLBuffer, size: Int) {
        self.buffer = buffer
        self.size = size
    }
}

/// GPU renderer sharing one code path for export, playback, and analysis (B.5).
/// Stored properties are immutable after init; the texture cache is internally synchronized by CoreVideo.
package final class MetalColorProcessor: @unchecked Sendable {
    package let device: MTLDevice
    private let queue: MTLCommandQueue
    private let renderRGBA: MTLComputePipelineState
    private let lumaPSO: MTLComputePipelineState
    private let chromaPSO: MTLComputePipelineState
    private let linearPSO: MTLComputePipelineState
    private let boxPSO: MTLComputePipelineState
    private let textureCache: CVMetalTextureCache
    private let placeholder: MTLBuffer
    private let intermediate = TextureSlot()

    package init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let device else { throw AutoColorError.invalidConfiguration("no Metal device available") }
        self.device = device
        guard let q = device.makeCommandQueue() else { throw AutoColorError.invalidConfiguration("cannot create command queue") }
        queue = q
        let lib = try MetalShaderLibrary.load(device: device)
        func pso(_ name: String) throws -> MTLComputePipelineState {
            guard let f = lib.makeFunction(name: name) else { throw AutoColorError.shaderCompilationFailed("missing \(name)") }
            return try device.makeComputePipelineState(function: f)
        }
        renderRGBA = try pso("renderToRGBA")
        lumaPSO = try pso("rgbToLuma")
        chromaPSO = try pso("rgbToChroma")
        linearPSO = try pso("sourceToLinear")
        boxPSO = try pso("boxDownsample")
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw AutoColorError.invalidConfiguration("cannot create CVMetalTextureCache")
        }
        textureCache = cache
        guard let ph = device.makeBuffer(length: 16 * 8, options: .storageModeShared) else {
            throw AutoColorError.memoryBudgetExceeded("placeholder buffer")
        }
        placeholder = ph
    }

    /// Uploads a LUT as float4 nodes.
    package func upload(_ lut: LUT3D) throws -> GPULUTBuffer {
        let nodes = lut.table.map { SIMD4<Float>($0, 1) }
        guard let b = device.makeBuffer(bytes: nodes, length: nodes.count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared) else {
            throw AutoColorError.memoryBudgetExceeded("LUT buffer")
        }
        return GPULUTBuffer(buffer: b, size: lut.size)
    }

    // MARK: Texture wrapping

    /// Retains CVMetalTexture wrappers until GPU completion (B.5 / Streaming Memory).
    private final class Retained: @unchecked Sendable { var objects: [AnyObject] = [] }

    private func texture(_ pb: CVPixelBuffer, plane: Int, format: MTLPixelFormat, retain: Retained) throws -> MTLTexture {
        let planar = CVPixelBufferIsPlanar(pb)
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        var tex: CVMetalTexture?
        let st = CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, format, w, h, plane, &tex)
        guard st == kCVReturnSuccess, let tex, let mtl = CVMetalTextureGetTexture(tex) else {
            throw AutoColorError.unsupportedPixelFormat(CVPixelBufferGetPixelFormatType(pb))
        }
        retain.objects.append(tex)
        return mtl
    }

    private func sourceTextures(_ pb: CVPixelBuffer, layout: SourcePixelLayout, retain: Retained) throws -> (MTLTexture, MTLTexture) {
        switch layout.kind {
        case .biplanarYCbCr:
            let ten = layout.bitDepth > 8
            let y = try texture(pb, plane: 0, format: ten ? .r16Unorm : .r8Unorm, retain: retain)
            let c = try texture(pb, plane: 1, format: ten ? .rg16Unorm : .rg8Unorm, retain: retain)
            return (y, c)
        case .rgb:
            let t = try texture(pb, plane: 0, format: layout.pixelFormat == kCVPixelFormatType_32BGRA ? .bgra8Unorm : .rgba16Float, retain: retain)
            return (t, t)
        }
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pso: MTLComputePipelineState, width: Int, height: Int) {
        let tw = pso.threadExecutionWidth
        let th = max(1, pso.maxTotalThreadsPerThreadgroup / tw)
        enc.setComputePipelineState(pso)
        enc.dispatchThreadgroups(MTLSize(width: (width + tw - 1) / tw, height: (height + th - 1) / th, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    private func intermediateTexture(width: Int, height: Int) throws -> MTLTexture {
        let device = device
        return try intermediate.state.withLockUnchecked { slot -> MTLTexture in
            if let t = slot, t.width == width, t.height == height { return t }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            guard let t = device.makeTexture(descriptor: d) else { throw AutoColorError.memoryBudgetExceeded("intermediate texture") }
            slot = t
            return t
        }
    }

    // MARK: Rendering

    /// Renders `source` into `destination` (BGRA, RGBA half, or 10-bit 4:2:0) and waits for GPU completion.
    /// Returns the number of pixels whose user-LUT input was outside the LUT domain (H.4 OOD counter).
    @discardableResult
    package func render(source: CVPixelBuffer, destination: CVPixelBuffer, parameters: [Float],
                        look: GPULUTBuffer?, residualLeft: GPULUTBuffer?, residualRight: GPULUTBuffer?,
                        permit: CapacityController.Permit? = nil) throws -> Int {
        try autoreleasepool {
            try renderUnpooled(source: source, destination: destination, parameters: parameters, look: look, residualLeft: residualLeft,
                               residualRight: residualRight, permit: permit)
        }
    }

    private func renderUnpooled(source: CVPixelBuffer, destination: CVPixelBuffer, parameters: [Float],
                                look: GPULUTBuffer?, residualLeft: GPULUTBuffer?, residualRight: GPULUTBuffer?,
                                permit: CapacityController.Permit?) throws -> Int {
        // C.4: the caller's permit is released on every pre-submission exit; after submission only GPU completion
        // releases it (installed below before `commit`).
        var submitted = false
        defer { if !submitted { permit?.release() } }
        let layout = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(source))
        let retain = Retained()
        let (p0, p1) = try sourceTextures(source, layout: layout, retain: retain)
        guard let cb = queue.makeCommandBuffer() else { throw AutoColorError.invalidConfiguration("command buffer") }
        let w = CVPixelBufferGetWidth(destination), h = CVPixelBufferGetHeight(destination)
        guard w == CVPixelBufferGetWidth(source), h == CVPixelBufferGetHeight(source) else {
            throw AutoColorError.invalidConfiguration("source/destination dimensions differ")
        }
        let dstFormat = CVPixelBufferGetPixelFormatType(destination)
        let tenBit = dstFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || dstFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let rgbTarget: MTLTexture
        if tenBit {
            guard w % 2 == 0, h % 2 == 0 else { throw AutoColorError.invalidConfiguration("4:2:0 output requires even dimensions") }
            rgbTarget = try intermediateTexture(width: w, height: h)
        } else if dstFormat == kCVPixelFormatType_32BGRA {
            rgbTarget = try texture(destination, plane: 0, format: .bgra8Unorm, retain: retain)
        } else if dstFormat == kCVPixelFormatType_64RGBAHalf {
            rgbTarget = try texture(destination, plane: 0, format: .rgba16Float, retain: retain)
        } else {
            throw AutoColorError.unsupportedPixelFormat(dstFormat)
        }
        guard let enc = cb.makeComputeCommandEncoder() else { throw AutoColorError.invalidConfiguration("encoder") }
        var params = parameters
        enc.setBytes(&params, length: params.count * 4, index: 0)
        enc.setBuffer(look?.buffer ?? placeholder, offset: 0, index: 1)
        enc.setBuffer(residualLeft?.buffer ?? placeholder, offset: 0, index: 2)
        enc.setBuffer(residualRight?.buffer ?? placeholder, offset: 0, index: 3)
        guard let counter = device.makeBuffer(length: 4, options: .storageModeShared) else { throw AutoColorError.memoryBudgetExceeded("OOD counter") }
        counter.contents().storeBytes(of: UInt32(0), as: UInt32.self)
        enc.setBuffer(counter, offset: 0, index: 4)
        enc.setTexture(p0, index: 0)
        enc.setTexture(p1, index: 1)
        enc.setTexture(rgbTarget, index: 2)
        dispatch(enc, renderRGBA, width: w, height: h)
        if tenBit {
            let yTex = try texture(destination, plane: 0, format: .r16Unorm, retain: retain)
            let cTex = try texture(destination, plane: 1, format: .rg16Unorm, retain: retain)
            enc.setTexture(rgbTarget, index: 0)
            enc.setTexture(yTex, index: 1)
            dispatch(enc, lumaPSO, width: w, height: h)
            enc.setTexture(cTex, index: 1)
            dispatch(enc, chromaPSO, width: w / 2, height: h / 2)
        }
        enc.endEncoding()
        if let permit { cb.addCompletedHandler { _ in permit.release() } }
        submitted = true
        try commitAndWait(cb, retaining: retain)
        return Int(counter.contents().load(as: UInt32.self))
    }

    private func commitAndWait(_ cb: MTLCommandBuffer, retaining: Retained) throws {
        cb.commit()
        cb.waitUntilCompleted()
        withExtendedLifetime(retaining) {}
        if let e = cb.error { throw AutoColorError.validationFailed("GPU error: \(e.localizedDescription)") }
    }

    /// Converts a source surface to full-resolution linear DWG (identity grade) plus an exact box-filtered proxy.
    package func analyze(source: CVPixelBuffer, parameters: [Float], proxyWidth: Int, proxyHeight: Int,
                         includeFullResolution: Bool) throws -> (full: [SIMD4<Float>]?, proxy: [SIMD4<Float>], width: Int, height: Int) {
        try autoreleasepool {
            try analyzeUnpooled(source: source, parameters: parameters, proxyWidth: proxyWidth, proxyHeight: proxyHeight,
                                includeFullResolution: includeFullResolution)
        }
    }

    private func analyzeUnpooled(source: CVPixelBuffer, parameters: [Float], proxyWidth: Int, proxyHeight: Int,
                                 includeFullResolution: Bool) throws -> (full: [SIMD4<Float>]?, proxy: [SIMD4<Float>], width: Int, height: Int) {
        let layout = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(source))
        let retain = Retained()
        let (p0, p1) = try sourceTextures(source, layout: layout, retain: retain)
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        let stride = MemoryLayout<SIMD4<Float>>.stride
        guard let full = device.makeBuffer(length: w * h * stride, options: .storageModeShared),
              let proxy = device.makeBuffer(length: proxyWidth * proxyHeight * stride, options: .storageModeShared),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw AutoColorError.memoryBudgetExceeded("analysis buffers")
        }
        var params = parameters
        var dims = SIMD2<UInt32>(UInt32(w), UInt32(h))
        enc.setBytes(&params, length: params.count * 4, index: 0)
        enc.setTexture(p0, index: 0)
        enc.setTexture(p1, index: 1)
        enc.setBuffer(full, offset: 0, index: 1)
        enc.setBytes(&dims, length: 8, index: 2)
        dispatch(enc, linearPSO, width: w, height: h)
        var d4 = SIMD4<UInt32>(UInt32(w), UInt32(h), UInt32(proxyWidth), UInt32(proxyHeight))
        enc.setBuffer(full, offset: 0, index: 0)
        enc.setBuffer(proxy, offset: 0, index: 1)
        enc.setBytes(&d4, length: 16, index: 2)
        dispatch(enc, boxPSO, width: proxyWidth, height: proxyHeight)
        enc.endEncoding()
        try commitAndWait(cb, retaining: retain)
        let proxyArr = Array(UnsafeBufferPointer(start: proxy.contents().assumingMemoryBound(to: SIMD4<Float>.self), count: proxyWidth * proxyHeight))
        let fullArr = includeFullResolution
            ? Array(UnsafeBufferPointer(start: full.contents().assumingMemoryBound(to: SIMD4<Float>.self), count: w * h)) : nil
        return (fullArr, proxyArr, w, h)
    }
}
