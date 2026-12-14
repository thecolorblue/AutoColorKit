import AutoColorCore
import Foundation
import Metal

/// Statistics of one frame (CTA-861.3 light levels + log2 luminance histogram).
public struct FrameStats: Sendable, Hashable {
    /// Maximum over pixels of max(R, G, B) in cd/m².
    public var maxRGBNits: Float
    /// Mean over pixels of max(R, G, B) in cd/m² (frame-average light level).
    public var averageMaxRGBNits: Float
    public var pixelCount: Int
    /// Luminance histogram over `HDRStatistics.histogramRangeLog2` with `HDRStatistics.histogramBins` bins.
    public var histogram: [UInt32]

    public init(maxRGBNits: Float, averageMaxRGBNits: Float, pixelCount: Int, histogram: [UInt32]) {
        self.maxRGBNits = maxRGBNits
        self.averageMaxRGBNits = averageMaxRGBNits
        self.pixelCount = pixelCount
        self.histogram = histogram
    }
}

/// Accumulated statistics of a clip. Combine frames with the pure `HDRStatistics.merge`.
public struct ClipStats: Sendable, Hashable {
    /// MaxCLL: maximum content light level over all frames (cd/m²).
    public var maxCLL: Float
    /// MaxFALL: maximum frame-average light level over all frames (cd/m²).
    public var maxFALL: Float
    public var frameCount: Int
    public var histogram: [UInt64]

    public static let empty = ClipStats(maxCLL: 0, maxFALL: 0, frameCount: 0, histogram: Array(repeating: 0, count: HDRStatistics.histogramBins))

    /// Integer values for `kCVImageBufferContentLightLevelInfoKey` / HEVC SEI (rounded up, clamped to 65535).
    public var contentLightLevel: (maxCLL: Int, maxFALL: Int) {
        (Int(min(maxCLL.rounded(.up), 65535)), Int(min(maxFALL.rounded(.up), 65535)))
    }
}

/// An in-flight measurement. Read `result()` after the command buffer has completed.
public final class FrameStatsHandle: @unchecked Sendable {
    let partials: MTLBuffer
    let histogram: MTLBuffer
    let groups: Int
    let pixelCount: Int

    init(partials: MTLBuffer, histogram: MTLBuffer, groups: Int, pixelCount: Int) {
        self.partials = partials
        self.histogram = histogram
        self.groups = groups
        self.pixelCount = pixelCount
    }

    /// Finishes the reduction on the CPU (pure, deterministic order). Call only after GPU completion.
    public func result() -> FrameStats {
        let p = partials.contents().assumingMemoryBound(to: SIMD2<Float>.self)
        var maxV: Float = 0
        var sum = 0.0
        for i in 0..<groups {
            maxV = max(maxV, p[i].x)
            sum += Double(p[i].y)
        }
        let h = histogram.contents().assumingMemoryBound(to: UInt32.self)
        let hist = (0..<HDRStatistics.histogramBins).map { h[$0] }
        return FrameStats(maxRGBNits: maxV, averageMaxRGBNits: Float(sum / Double(max(pixelCount, 1))), pixelCount: pixelCount, histogram: hist)
    }
}

/// GPU HDR statistics using the H.4 256-thread shared-memory binary-tree reduction (`hdr_stats_reduce`).
public enum HDRStatistics {
    public static let histogramBins = 128
    /// log2(cd/m²) range of the histogram: 2⁻¹⁰ … 2¹⁴ (≈0.001 … 16 384 nits).
    public static let histogramRangeLog2: ClosedRange<Float> = -10...14

    /// Mirrors `HDRStatsParams` in `AutoColor.metal`.
    struct Params {
        var transferKind: Int32
        var a: Float, b: Float, c: Float
        var referenceWhite: Float
        var pad0: Float = 0, pad1: Float = 0, pad2: Float = 0
        var lumaWeights: SIMD3<Float>
        var width: UInt32, height: UInt32
        var histMinLog2: Float, histMaxLog2: Float
        var bins: UInt32
    }

    /// Encodes a measurement of `texture` (values encoded in `space`) into `commandBuffer`. Never commits.
    public static func measure(_ texture: MTLTexture, space: ColorSpace, commandBuffer: MTLCommandBuffer,
                               library: LookShaderLibrary) throws -> FrameStatsHandle {
        let tg = 16
        let gx = (texture.width + tg - 1) / tg, gy = (texture.height + tg - 1) / tg
        let device = library.device
        guard let partials = device.makeBuffer(length: gx * gy * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared),
              let hist = device.makeBuffer(length: histogramBins * 4, options: .storageModeShared),
              let enc = commandBuffer.makeComputeCommandEncoder() else {
            throw AutoColorError.memoryBudgetExceeded("HDR statistics buffers")
        }
        memset(hist.contents(), 0, histogramBins * 4)
        var params = try Self.params(space, width: texture.width, height: texture.height)
        enc.setComputePipelineState(library.hdrStatsPipeline)
        enc.setTexture(texture, index: 0)
        enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBuffer(partials, offset: 0, index: 1)
        enc.setBuffer(hist, offset: 0, index: 2)
        enc.dispatchThreadgroups(MTLSize(width: gx, height: gy, depth: 1), threadsPerThreadgroup: MTLSize(width: tg, height: tg, depth: 1))
        enc.endEncoding()
        return FrameStatsHandle(partials: partials, histogram: hist, groups: gx * gy, pixelCount: texture.width * texture.height)
    }

    static func params(_ space: ColorSpace, width: Int, height: Int) throws -> Params {
        var kind: Int32 = 0
        var a: Float = 0, b: Float = 0, c: Float = 0
        var white: Float = 100
        switch space.transfer.normalized {
        case .standard(let f): kind = Int32(TransferFunction.allCases.firstIndex(of: f)!)
        case .gamma(let g): kind = 20; a = g
        case .pq(let w): kind = 21; a = w; white = w
        case .hlg(let w, let p, let g):
            kind = 22; a = w; b = p; c = Float(Transfer.resolvedHLGGamma(peakNits: Double(p), override: g.map(Double.init))); white = w
        }
        let y = space.primaries.luminanceWeights
        return Params(transferKind: kind, a: a, b: b, c: c, referenceWhite: white, lumaWeights: SIMD3<Float>(Float(y.x), Float(y.y), Float(y.z)),
                      width: UInt32(width), height: UInt32(height), histMinLog2: histogramRangeLog2.lowerBound,
                      histMaxLog2: histogramRangeLog2.upperBound, bins: UInt32(histogramBins))
    }

    /// Pure accumulation of one frame into clip statistics.
    public static func merge(_ a: ClipStats, _ b: FrameStats) -> ClipStats {
        ClipStats(maxCLL: max(a.maxCLL, b.maxRGBNits), maxFALL: max(a.maxFALL, b.averageMaxRGBNits), frameCount: a.frameCount + 1,
                  histogram: zip(a.histogram, b.histogram).map { $0 + UInt64($1) })
    }
}
