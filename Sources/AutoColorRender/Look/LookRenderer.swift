import AutoColorCore
import CoreVideo
import Foundation
import Metal

/// Per-frame rendering options.
public struct LookRenderOptions: Sendable, Hashable {
    /// Throw when a `CVPixelBuffer`'s color attachments disagree with `look.inputSpace` (default: render anyway and
    /// report the mismatch).
    public var strictColorSpace: Bool
    /// Chroma siting for biplanar YCbCr input without a siting attachment (C.2; HEVC default `.left`).
    public var defaultChromaSiting: ChromaSiting

    public init(strictColorSpace: Bool = false, defaultChromaSiting: ChromaSiting = .left) {
        self.strictColorSpace = strictColorSpace
        self.defaultChromaSiting = defaultChromaSiting
    }
}

/// What happened while encoding one frame (a stack value; no heap allocation).
public struct LookRenderReport: Sendable, Hashable {
    /// The source buffer's attachments described a different color space than `look.inputSpace`.
    public var colorSpaceMismatch: Bool
    /// The source buffer carried no color attachments; `look.inputSpace` was assumed.
    public var untaggedSource: Bool
}

/// Mirrors `YCbCrParams` / `LookIO` in `AutoColor.metal` (2 × 8 floats).
struct LookIOParams {
    var inRange: Float = 1, inBits: Float = 10, inKr: Float = 0.2126, inKb: Float = 0.0722, inSiting: Float = 0, inSubY: Float = 2, p0: Float = 0, p1: Float = 0
    var outRange: Float = 1, outBits: Float = 10, outKr: Float = 0.2126, outKb: Float = 0.0722, outSiting: Float = 2, outSubY: Float = 2, p2: Float = 0, p3: Float = 0
}

/// Stateless GPU application of a `CompiledLook` (Update Plan §7.3). The caller owns the command buffer (this never
/// commits), the `CVMetalTextureCache`, and every surface. The `MTLTexture` path performs no Swift heap allocation;
/// the `CVPixelBuffer` path additionally creates the `CVMetalTexture` wrappers CoreVideo requires and retains them
/// (one small array and a completion handler) until GPU completion.
public enum LookRenderer {
    /// Encodes `source → destination` for RGBA textures (`bgra8Unorm`, `rgba16Float`, `rgba32Float`, …).
    public static func encode(_ compiled: CompiledLook, source: MTLTexture, destination: MTLTexture, commandBuffer: MTLCommandBuffer) throws {
        guard source.width == destination.width, source.height == destination.height else {
            throw AutoColorError.invalidConfiguration("source/destination dimensions differ")
        }
        var io = LookIOParams()
        try dispatch(compiled, pso: compiled.pipelines.rgbaToRGBA, io: &io, source, source, destination, nil,
                     width: destination.width, height: destination.height, commandBuffer: commandBuffer)
    }

    /// Encodes between pixel buffers: `BGRA8`, `RGBA16F` (`64RGBAHalf`), `RGBA32F` (`128RGBAFloat`), and 8/10-bit
    /// 4:2:0 / 4:2:2 biplanar video/full range. YCbCr input uses the C.2 reconstruction; YCbCr output the C.2 filter.
    @discardableResult
    public static func encode(_ compiled: CompiledLook, source: CVPixelBuffer, destination: CVPixelBuffer, textureCache: CVMetalTextureCache,
                              commandBuffer: MTLCommandBuffer, options: LookRenderOptions = LookRenderOptions()) throws -> LookRenderReport {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        guard w == CVPixelBufferGetWidth(destination), h == CVPixelBufferGetHeight(destination) else {
            throw AutoColorError.invalidConfiguration("source/destination dimensions differ")
        }
        var report = LookRenderReport(colorSpaceMismatch: false, untaggedSource: false)
        let attachments = CVBufferCopyAttachments(source, .shouldPropagate) as? [String: Any] ?? [:]
        if let tagged = ColorSpace(imageBufferAttachments: attachments) {
            if !tagged.matchesEncoding(compiled.look.inputSpace) {
                if options.strictColorSpace {
                    throw AutoColorError.invalidConfiguration("source is tagged \(tagged.primaries)/\(tagged.transfer) but the look expects its inputSpace")
                }
                report.colorSpaceMismatch = true
            }
        } else {
            report.untaggedSource = true
        }
        let src = try SurfaceLayout(source)
        let dst = try SurfaceLayout(destination)
        var io = LookIOParams()
        let inK = YCbCr.coefficients(src.matrix(attachments, fallback: compiled.look.inputSpace))
        io.inRange = src.videoRange ? 0 : 1
        io.inBits = Float(src.bits)
        io.inKr = Float(inK.kr)
        io.inKb = Float(inK.kb)
        io.inSiting = siting(attachments, default: options.defaultChromaSiting)
        io.inSubY = src.subY
        let outK = YCbCr.coefficients(dst.matrix([:], fallback: compiled.look.outputSpace))
        io.outRange = dst.videoRange ? 0 : 1
        io.outBits = Float(dst.bits)
        io.outKr = Float(outK.kr)
        io.outKb = Float(outK.kb)
        io.outSubY = dst.subY

        var retained = [CVMetalTexture]()
        retained.reserveCapacity(4)
        func texture(_ pb: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat) throws -> MTLTexture {
            let planar = CVPixelBufferIsPlanar(pb)
            let pw = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
            let ph = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
            var t: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, format, pw, ph, plane, &t) == kCVReturnSuccess,
                  let t, let mtl = CVMetalTextureGetTexture(t) else {
                throw AutoColorError.unsupportedPixelFormat(CVPixelBufferGetPixelFormatType(pb))
            }
            retained.append(t)
            return mtl
        }
        let in0 = try texture(source, 0, src.planar ? src.lumaFormat : src.rgbFormat)
        let in1 = src.planar ? try texture(source, 1, src.chromaFormat) : in0
        if dst.planar {
            guard w % 2 == 0, dst.subY < 1.5 || h % 2 == 0 else { throw AutoColorError.invalidConfiguration("subsampled output needs even dimensions") }
            guard let pso = src.planar ? compiled.pipelines.ycbcrToYCbCr : compiled.pipelines.rgbaToYCbCr else {
                throw AutoColorError.invalidConfiguration("compile with LookCompileOptions(videoSurfaces: true) for YCbCr surfaces")
            }
            let y = try texture(destination, 0, dst.lumaFormat), c = try texture(destination, 1, dst.chromaFormat)
            try dispatch(compiled, pso: pso, io: &io, in0, in1, y, c, width: c.width, height: c.height, commandBuffer: commandBuffer)
        } else {
            let pso: MTLComputePipelineState
            if src.planar {
                guard let p = compiled.pipelines.ycbcrToRGBA else {
                    throw AutoColorError.invalidConfiguration("compile with LookCompileOptions(videoSurfaces: true) for YCbCr surfaces")
                }
                pso = p
            } else {
                pso = compiled.pipelines.rgbaToRGBA
            }
            try dispatch(compiled, pso: pso, io: &io, in0, in1, try texture(destination, 0, dst.rgbFormat), nil, width: w, height: h,
                         commandBuffer: commandBuffer)
        }
        if let tags = compiled.look.outputSpace.imageBufferAttachments {
            for (k, v) in tags { CVBufferSetAttachment(destination, k as CFString, v as CFString, .shouldPropagate) }
        }
        let keep = RetainedTextures(textures: retained)
        commandBuffer.addCompletedHandler { _ in withExtendedLifetime(keep) {} }
        return report
    }

    static func siting(_ a: [String: Any], default d: ChromaSiting) -> Float {
        let s = a[kCVImageBufferChromaLocationTopFieldKey as String] as? String
        if s == kCVImageBufferChromaLocation_Center as String { return 1 }
        if s == kCVImageBufferChromaLocation_TopLeft as String { return 2 }
        if s == kCVImageBufferChromaLocation_Left as String { return 0 }
        switch d {
        case .left: return 0
        case .center: return 1
        case .topLeft: return 2
        }
    }

    /// Encodes one dispatch. Textures are passed individually so the `MTLTexture` path performs no Swift heap allocation.
    private static func dispatch(_ compiled: CompiledLook, pso: MTLComputePipelineState, io: inout LookIOParams,
                                 _ t0: MTLTexture, _ t1: MTLTexture, _ t2: MTLTexture, _ t3: MTLTexture?,
                                 width: Int, height: Int, commandBuffer: MTLCommandBuffer) throws {
        guard let enc = commandBuffer.makeComputeCommandEncoder() else { throw AutoColorError.invalidConfiguration("cannot create compute encoder") }
        enc.setComputePipelineState(pso)
        enc.setBuffer(compiled.uniforms, offset: 0, index: 0)
        enc.setBytes(&io, length: MemoryLayout<LookIOParams>.stride, index: 1)
        enc.setBuffer(compiled.lut3D[0], offset: 0, index: 2)
        enc.setBuffer(compiled.lut3D[1], offset: 0, index: 3)
        enc.setBuffer(compiled.lut1D[0], offset: 0, index: 4)
        enc.setBuffer(compiled.lut1D[1], offset: 0, index: 5)
        enc.setTexture(t0, index: 0)
        enc.setTexture(t1, index: 1)
        enc.setTexture(t2, index: 2)
        if let t3 { enc.setTexture(t3, index: 3) }
        let tw = pso.threadExecutionWidth
        let th = max(1, pso.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreadgroups(MTLSize(width: (width + tw - 1) / tw, height: (height + th - 1) / th, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        enc.endEncoding()
    }
}

/// Keeps `CVMetalTexture` wrappers alive until GPU completion; owned solely by the completion handler.
struct RetainedTextures: @unchecked Sendable { let textures: [CVMetalTexture] }

/// Pixel-buffer layout classification for the look renderer.
struct SurfaceLayout {
    var planar: Bool
    var bits: Int
    var videoRange: Bool
    var subY: Float
    var rgbFormat: MTLPixelFormat = .invalid
    var lumaFormat: MTLPixelFormat = .invalid
    var chromaFormat: MTLPixelFormat = .invalid

    init(_ pb: CVPixelBuffer) throws {
        let f = CVPixelBufferGetPixelFormatType(pb)
        switch f {
        case kCVPixelFormatType_32BGRA: self.init(rgb: .bgra8Unorm)
        case kCVPixelFormatType_64RGBAHalf: self.init(rgb: .rgba16Float)
        case kCVPixelFormatType_128RGBAFloat: self.init(rgb: .rgba32Float)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: self.init(bits: 10, video: true, subY: 2)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: self.init(bits: 10, video: false, subY: 2)
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange: self.init(bits: 10, video: true, subY: 1)
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange: self.init(bits: 10, video: false, subY: 1)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: self.init(bits: 8, video: true, subY: 2)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: self.init(bits: 8, video: false, subY: 2)
        default: throw AutoColorError.unsupportedPixelFormat(f)
        }
    }

    init(rgb: MTLPixelFormat) {
        planar = false
        bits = 16
        videoRange = false
        subY = 1
        rgbFormat = rgb
    }

    init(bits b: Int, video: Bool, subY s: Float) {
        planar = true
        bits = b
        videoRange = video
        subY = s
        lumaFormat = b > 8 ? .r16Unorm : .r8Unorm
        chromaFormat = b > 8 ? .rg16Unorm : .rg8Unorm
    }

    func matrix(_ a: [String: Any], fallback: ColorSpace) -> YCbCrMatrix {
        let m = a[kCVImageBufferYCbCrMatrixKey as String] as? String
        if m == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String { return .bt2020NCL }
        if m == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String { return .bt709 }
        return fallback.primaries == .rec2020 ? .bt2020NCL : .bt709
    }
}
