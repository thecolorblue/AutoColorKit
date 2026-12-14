import AutoColorCore
import CoreVideo
import Foundation
import simd

/// Mirrors the flat parameter indices in `Shaders/AutoColor.metal`.
package enum GPUIndex {
    static let m = 0, inTF = 9, inRefWhite = 10, inHLGPeak = 11, inHLGGamma = 12, inRange = 13, inKr = 14, inKb = 15
    static let pivot = 16, contrast = 17, lift = 18, gammaPow = 21, gain = 24, shadows = 27, highlights = 28
    static let sat = 29, vib = 30, lookOn = 31, lookK = 32, lookSize = 33, resLOn = 34, resROn = 35, resMix = 36
    static let resSize = 37, gradeOn = 38, outMode = 39, rMax = 40, outM = 41, outY = 50, outTF = 53
    static let outRefWhite = 54, outPeak = 55, outHLGGamma = 56, outKr = 57, outKb = 58, outRange = 59
    static let lookDMin = 60, lookDMax = 63, inBits = 66, inFormat = 67, inSiting = 68, lookPreserve = 69
    static let lookMode = 70, lookTF = 71, lookM = 72, lookMInv = 81
    static let count = 90
}

/// Decoded pixel layout of a source surface.
package struct SourcePixelLayout: Sendable, Hashable {
    package enum Kind: Sendable, Hashable { case biplanarYCbCr, rgb }
    package var kind: Kind
    package var bitDepth: Int
    package var range: SignalRange
    package var pixelFormat: OSType

    package static func from(pixelFormat f: OSType) throws -> SourcePixelLayout {
        switch f {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: return SourcePixelLayout(kind: .biplanarYCbCr, bitDepth: 10, range: .video, pixelFormat: f)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: return SourcePixelLayout(kind: .biplanarYCbCr, bitDepth: 10, range: .full, pixelFormat: f)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: return SourcePixelLayout(kind: .biplanarYCbCr, bitDepth: 8, range: .video, pixelFormat: f)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return SourcePixelLayout(kind: .biplanarYCbCr, bitDepth: 8, range: .full, pixelFormat: f)
        case kCVPixelFormatType_32BGRA: return SourcePixelLayout(kind: .rgb, bitDepth: 8, range: .full, pixelFormat: f)
        case kCVPixelFormatType_64RGBAHalf: return SourcePixelLayout(kind: .rgb, bitDepth: 16, range: .full, pixelFormat: f)
        default: throw AutoColorError.unsupportedPixelFormat(f)
        }
    }
}

/// Static (per-export) GPU configuration: input interpretation + output rendering.
package struct GPUStaticConfiguration: Sendable {
    package let inputProfile: ColorSpaceProfile
    package let normalization: InputNormalization
    package let output: OutputConfiguration
    package let siting: ChromaSiting
    package let toDWG: [Float]

    package init(inputProfile: ColorSpaceProfile, normalization: InputNormalization, output: OutputConfiguration,
                 siting: ChromaSiting = .left) throws {
        _ = try InputTransform(profile: inputProfile, normalization: normalization)
        _ = try OutputTransform(output)
        self.inputProfile = inputProfile
        self.normalization = normalization
        self.output = output
        self.siting = siting
        toDWG = ColorMatrices.toDWG(inputProfile.primaries).rowMajorValues.map(Float.init)
    }
}

/// Per-frame GPU look/residual state.
package struct GPULookState: Sendable {
    package var lookEnabled = false
    package var lookIntensity: Float = 1
    package var lookSize = 2
    package var lookDomainMin: SIMD3<Float> = .zero
    package var lookDomainMax: SIMD3<Float> = .one
    package var lookPreserveOutOfDomain = false
    package var residualLeft = false
    package var residualRight = false
    package var residualMix: Float = 0
    package var residualSize = 2
    /// Look-LUT placement: `.completeOutputTransform` replaces A.6 on the GPU (H.3).
    package var lookPlacement: LUTPlacement = .postPrimaryLook
    /// Look-LUT input profile (any scene-referred look profile; DWG/DI takes the fast path).
    package var lookProfile: ColorSpaceProfile = .dwgDI

    package init() {}

    /// Look state for a loaded user LUT.
    package init(lut l: LoadedLUT) {
        lookEnabled = true
        lookIntensity = l.descriptor.intensity
        lookSize = l.lut.size
        lookDomainMin = l.lut.domainMin
        lookDomainMax = l.lut.domainMax
        lookPreserveOutOfDomain = l.descriptor.outOfDomainBehavior != .clampWithDiagnostic
        lookPlacement = l.descriptor.placement
        lookProfile = l.descriptor.inputProfile
    }
}

package enum GPUParameterBlock {
    package static func transferCode(_ tf: TransferFunction) -> Float {
        Float(TransferFunction.allCases.firstIndex(of: tf)!)
    }

    /// Builds the flat parameter array for one frame.
    package static func make(config: GPUStaticConfiguration, layout: SourcePixelLayout,
                             grade: GradeParameters?, look: GPULookState) -> [Float] {
        var p = [Float](repeating: 0, count: GPUIndex.count)
        let toDWG = ColorMatrices.toDWG(config.inputProfile.primaries)
        let pg = grade.map(PrimaryGrade.init)
        let m = (pg?.linearMatrix ?? .identity3) * toDWG
        for (i, v) in m.rowMajorValues.enumerated() { p[GPUIndex.m + i] = Float(v) }
        p[GPUIndex.inTF] = transferCode(config.inputProfile.transferFunction)
        p[GPUIndex.inRefWhite] = config.normalization.referenceWhiteNits
        p[GPUIndex.inHLGPeak] = config.normalization.hlgPeakNits
        p[GPUIndex.inHLGGamma] = Float(Transfer.resolvedHLGGamma(peakNits: Double(config.normalization.hlgPeakNits),
                                                                  override: config.normalization.hlgSystemGamma.map(Double.init)))
        let inRange = layout.kind == .rgb ? SignalRange.full : layout.range
        p[GPUIndex.inRange] = inRange == .video ? 0 : 1
        let inK = YCbCr.coefficients(config.inputProfile.ycbcrMatrix ?? .bt709)
        p[GPUIndex.inKr] = Float(inK.kr)
        p[GPUIndex.inKb] = Float(inK.kb)
        p[GPUIndex.inBits] = Float(layout.bitDepth)
        p[GPUIndex.inFormat] = layout.kind == .rgb ? 1 : 0
        p[GPUIndex.inSiting] = switch config.siting { case .left: 0; case .center: 1; case .topLeft: 2 }

        if let pg {
            p[GPUIndex.gradeOn] = 1
            p[GPUIndex.pivot] = Float(pg.pivot)
            p[GPUIndex.contrast] = Float(pg.contrast)
            for i in 0..<3 {
                p[GPUIndex.lift + i] = Float(pg.lift[i])
                p[GPUIndex.gammaPow + i] = Float(pg.gammaPower[i])
                p[GPUIndex.gain + i] = Float(pg.gain[i])
            }
            p[GPUIndex.shadows] = Float(pg.shadows)
            p[GPUIndex.highlights] = Float(pg.highlights)
            p[GPUIndex.sat] = Float(pg.saturation)
            p[GPUIndex.vib] = Float(pg.vibrance)
            p[GPUIndex.lookOn] = look.lookEnabled ? 1 : 0
            p[GPUIndex.lookK] = look.lookIntensity * pg.parameters.userLUTIntensity
            p[GPUIndex.lookSize] = Float(look.lookSize)
            p[GPUIndex.lookPreserve] = look.lookPreserveOutOfDomain ? 1 : 0
            for i in 0..<3 {
                p[GPUIndex.lookDMin + i] = look.lookDomainMin[i]
                p[GPUIndex.lookDMax + i] = look.lookDomainMax[i]
            }
            p[GPUIndex.resLOn] = look.residualLeft ? 1 : 0
            p[GPUIndex.resROn] = look.residualRight ? 1 : 0
            p[GPUIndex.resMix] = look.residualMix
            p[GPUIndex.resSize] = Float(look.residualSize)
            p[GPUIndex.lookMode] = look.lookPlacement == .completeOutputTransform ? 1 : 0
            p[GPUIndex.lookTF] = transferCode(look.lookProfile.transferFunction)
            let conv = LookSpaceConverter(profile: look.lookProfile)
            for (i, v) in conv.fromDWG.rowMajorValues.enumerated() { p[GPUIndex.lookM + i] = Float(v) }
            for (i, v) in conv.toDWG.rowMajorValues.enumerated() { p[GPUIndex.lookMInv + i] = Float(v) }
        } else {
            p[GPUIndex.lookTF] = transferCode(.davinciIntermediate)
            for i in [0, 4, 8] {
                p[GPUIndex.lookM + i] = 1
                p[GPUIndex.lookMInv + i] = 1
            }
        }

        let out = config.output
        switch out.toneMappingMode {
        case .filmicRolloff: p[GPUIndex.outMode] = 0
        case .bypass: p[GPUIndex.outMode] = 1
        case .hdrToSDR: p[GPUIndex.outMode] = 2
        }
        p[GPUIndex.rMax] = Float(out.rMax)
        for (i, v) in ColorMatrices.fromDWG(out.profile.primaries).rowMajorValues.enumerated() { p[GPUIndex.outM + i] = Float(v) }
        let oy = ColorMatrices.yWeights(out.profile.primaries)
        for i in 0..<3 { p[GPUIndex.outY + i] = Float(oy[i]) }
        p[GPUIndex.outTF] = transferCode(out.profile.transferFunction)
        p[GPUIndex.outRefWhite] = out.referenceWhiteNits
        p[GPUIndex.outPeak] = out.peakNits
        p[GPUIndex.outHLGGamma] = Float(Transfer.resolvedHLGGamma(peakNits: Double(out.peakNits), override: out.hlgSystemGamma.map(Double.init)))
        let outK = YCbCr.coefficients(out.profile.ycbcrMatrix ?? .bt709)
        p[GPUIndex.outKr] = Float(outK.kr)
        p[GPUIndex.outKb] = Float(outK.kb)
        p[GPUIndex.outRange] = out.profile.range == .video ? 0 : 1
        return p
    }
}
