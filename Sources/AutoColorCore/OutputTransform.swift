import Foundation
import simd

/// Output rendering transform (A.6). CPU Double reference.
package struct OutputTransform: Sendable {
    package let config: OutputConfiguration
    package let fromDWG: Mat3
    package let outY: Vec3
    package let rMax: Double
    package let hlgGamma: Double

    package init(_ config: OutputConfiguration) throws {
        try config.validate()
        self.config = config
        fromDWG = ColorMatrices.fromDWG(config.profile.primaries)
        outY = ColorMatrices.yWeights(config.profile.primaries)
        rMax = config.rMax
        hlgGamma = Transfer.resolvedHLGGamma(peakNits: Double(config.peakNits), override: config.hlgSystemGamma.map(Double.init))
    }

    package struct Result: Sendable {
        /// Display-linear output RGB normalized to reference white (after clamp).
        package var linear: Vec3
        /// Transfer-encoded output RGB in `[0,1]`.
        package var encoded: Vec3
        /// Whether irreversible output clipping occurred (G.5).
        package var clipped: Bool
    }

    /// A.6 tone curve shared by SDR/HDR.
    package static func toneCurve(_ y: Double, rMax: Double) -> Double {
        toneCurve(y, knee: rMax <= 1.05 ? 0.60 : 0.80 * rMax, rMax: rMax)
    }

    /// A.6 shoulder with an explicit knee: identity below `knee`, rational roll-off toward `rMax` above it.
    package static func toneCurve(_ y: Double, knee k: Double, rMax: Double) -> Double {
        y <= k ? y : k + (rMax - k) * ((y - k) / ((y - k) + (rMax - k)))
    }

    /// HDR→SDR whole-range compression, applied to luminance before the SDR shoulder.
    /// `y' = scale * y^exponent` above `toe`, linear below it (finite slope at black, so no noise gain), followed by
    /// the A.6 shoulder with its knee at `knee` instead of 0.60.
    /// The constants are a least-squares fit (RMS 0.004 code) to Apple's AVFoundation SDR render of iPhone HLG footage
    /// over 0.004–5× reference white: reference white (HLG 0.75) → ≈57% code, and the 1000-nit HLG peak
    /// (≈4.93× reference white) → ≈96% code.
    package enum HDRToSDR {
        package static let scale = 0.261
        package static let exponent = 0.87
        package static let toe = 0.01
        package static let knee = 0.79
    }

    package static func hdrCompress(_ y: Double) -> Double {
        let t = HDRToSDR.toe
        if y >= t { return HDRToSDR.scale * pow(y, HDRToSDR.exponent) }
        return HDRToSDR.scale * pow(t, HDRToSDR.exponent) * (y / t)
    }

    /// Full HDR→SDR luminance mapping: scene luminance (relative to reference white) → SDR display-linear luminance.
    package static func hdrToSDRLuminance(_ y: Double) -> Double {
        toneCurve(hdrCompress(max(y, 0)), knee: HDRToSDR.knee, rMax: 1)
    }

    /// Exact inverse of `hdrToSDRLuminance` for display luminance in `[0, 1)`; values at or above 1 are clamped just below.
    package static func hdrToSDRLuminanceInverse(_ d: Double) -> Double {
        let k = HDRToSDR.knee
        let yd = min(max(d, 0), 1 - 1e-9)
        let m = yd <= k ? yd : k + (1 - k) * ((yd - k) / (1 - yd))
        let t = HDRToSDR.toe
        let mToe = HDRToSDR.scale * pow(t, HDRToSDR.exponent)
        return m >= mToe ? pow(m / HDRToSDR.scale, 1 / HDRToSDR.exponent) : m * t / mToe
    }

    /// A.6 step 1 in linear DWG: luminance tone curve (with optional HDR→SDR compression) and highlight
    /// desaturation. Shared by the pipeline and the Look layer's `.toneMap` operators.
    package static func toneMapDWG(_ rgb: Vec3, rMax: Double, hdrToSDR: Bool) -> Vec3 {
        let yIn = max((ColorMatrices.dwgY * rgb).sum(), 0)
        let yOut = hdrToSDR ? toneCurve(hdrCompress(yIn), knee: HDRToSDR.knee, rMax: rMax) : toneCurve(yIn, rMax: rMax)
        var tm = yIn > 1e-6 ? rgb * (yOut / yIn) : rgb
        let t = ScalarMath.smoothstep(0.75 * rMax, rMax, yOut)
        tm = simd_mix(tm, Vec3(repeating: yOut), Vec3(repeating: 0.35 * t))
        return tm
    }

    /// A.6 step 2 negative-component desaturation toward output luminance `outY`.
    package static func desaturateNegative(_ out: Vec3, outY: Vec3) -> Vec3 {
        guard min(out.x, out.y, out.z) < 0 else { return out }
        let yo = max((outY * out).sum(), 0)
        var alpha = 1.0
        for c in [out.x, out.y, out.z] where c < 0 {
            alpha = min(alpha, yo / max(yo - c, 1e-6))
        }
        return simd_mix(Vec3(repeating: yo), out, Vec3(repeating: alpha))
    }

    /// Tone + gamut map linear DWG to output-linear RGB (before clamp), per A.6 steps 1–2.
    package func mapToOutputLinear(_ rgb: Vec3) -> Vec3 {
        if config.toneMappingMode == .bypass { return fromDWG * rgb }
        let tm = Self.toneMapDWG(rgb, rMax: rMax, hdrToSDR: config.toneMappingMode == .hdrToSDR)
        return Self.desaturateNegative(fromDWG * tm, outY: outY)
    }

    /// Output clamp limit before transfer encoding.
    package var clampLimit: Double { config.toneMappingMode == .bypass && !config.profile.isHDR ? 1.0 : rMax }

    package func render(_ rgb: Vec3) -> Result {
        let pre = mapToOutputLinear(rgb)
        let eps = 1e-6
        let limit = clampLimit
        let clipped = min(pre.x, pre.y, pre.z) < -eps || max(pre.x, pre.y, pre.z) > limit + eps
        let lin = simd_clamp(pre, .zero, Vec3(repeating: limit))
        return Result(linear: lin, encoded: encode(lin), clipped: clipped)
    }

    /// A.6 step 3 output transfer encoding.
    package func encode(_ lin: Vec3) -> Vec3 {
        let w = Double(config.referenceWhiteNits)
        let enc: Vec3
        switch config.profile.transferFunction {
        case .pq:
            enc = Vec3(Transfer.encodePQNits(lin.x * w), Transfer.encodePQNits(lin.y * w), Transfer.encodePQNits(lin.z * w))
        case .hlg:
            let e = Transfer.hlgInverseOOTF(lin * w, peakNits: Double(config.peakNits), gamma: hlgGamma)
            enc = Vec3(Transfer.encodeHLGOETF(e.x), Transfer.encodeHLGOETF(e.y), Transfer.encodeHLGOETF(e.z))
        default:
            let tf = config.profile.transferFunction
            enc = Vec3(Transfer.encode(tf, lin.x), Transfer.encode(tf, lin.y), Transfer.encode(tf, lin.z))
        }
        return simd_clamp(enc, .zero, .one)
    }

    /// Inverse of `encode`: transfer-encoded output → display-linear relative to reference white.
    package func decode(_ enc: Vec3) -> Vec3 {
        let w = Double(config.referenceWhiteNits)
        switch config.profile.transferFunction {
        case .pq:
            return Vec3(Transfer.decodePQNits(enc.x), Transfer.decodePQNits(enc.y), Transfer.decodePQNits(enc.z)) / w
        case .hlg:
            let e = Vec3(Transfer.decodeHLGInvOETF(enc.x), Transfer.decodeHLGInvOETF(enc.y), Transfer.decodeHLGInvOETF(enc.z))
            return Transfer.hlgOOTF(e, peakNits: Double(config.peakNits), gamma: hlgGamma) / w
        default:
            let tf = config.profile.transferFunction
            return Vec3(Transfer.decode(tf, enc.x), Transfer.decode(tf, enc.y), Transfer.decode(tf, enc.z))
        }
    }

    /// Output-linear (relative to reference white) → linear DWG, for display measurements (G.5).
    package func outputLinearToDWG(_ lin: Vec3) -> Vec3 { ColorMatrices.toDWG(config.profile.primaries) * lin }
}
