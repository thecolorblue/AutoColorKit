import AutoColorCore
import Foundation
import simd

/// Deterministic probe values across DWG linear (including negative and HDR values).
public enum LookProbes {
    public static var linear: [SIMD3<Double>] {
        var rng = SplitMix64(seed: 0x10_0C_0001)
        var out: [SIMD3<Double>] = [.zero, SIMD3(repeating: 0.18), SIMD3(repeating: 1), SIMD3(4, 2, 1), SIMD3(0.05, 0.02, 0.3), SIMD3(-0.01, 0.2, 0.1)]
        for _ in 0..<64 { out.append(SIMD3(rng.nextUniform(), rng.nextUniform(), rng.nextUniform()) * 2) }
        return out
    }

    public static var unit: [SIMD3<Double>] {
        var rng = SplitMix64(seed: 0x10_0C_0002)
        return (0..<128).map { _ in SIMD3(rng.nextUniform(), rng.nextUniform(), rng.nextUniform()) }
    }

    /// One sample of every L1/L4 operation case (DI-domain safe parameters).
    public static var everyOperation: [ColorOperation] {
        let lut = try! LUT3D.generate(size: 5) { SIMD3($0.x * 0.9 + 0.05, $0.y, $0.z * $0.z) }
        let shaper = try! LUT1D.generate(size: 64) { SIMD3($0.x.squareRoot(), $0.y.squareRoot(), $0.z.squareRoot()) }
        var g = GradeParameters.identity
        g.exposure = 0.3
        g.saturation = 1.2
        return [
            .cdl(CDL(slope: SIMD3(1.1, 1, 0.9), offset: SIMD3(0.01, 0, -0.01), power: SIMD3(1, 1.1, 0.95), saturation: 0.9)),
            .matrix(Matrix3x4(values: [1.1, 0.02, 0, 0.01, 0, 0.95, 0.05, 0, 0.01, 0, 1, -0.01])),
            .curves(Curves(master: [SIMD2(0, 0), SIMD2(0.5, 0.55), SIMD2(1, 1)], red: [SIMD2(0, 0.02), SIMD2(1, 0.98)])),
            .exposure(stops: 0.5),
            .whiteBalance(WhiteBalanceOp(temperature: 0.2, tint: -0.1)),
            .saturation(1.3),
            .contrast(ContrastOp(amount: 1.2, softness: 0.6)),
            .range(.videoToFull(bitDepth: 10)),
            .clamp(ClampOp(lower: 0, upper: 1)),
            .filmFade(FilmFade(amount: 0.03, contrast: 1.1)),
            .splitTone(SplitTone(amount: 1, shadowTint: SIMD2(-0.02, -0.01), highlightTint: SIMD2(0.01, 0.02))),
            .hueShaping([HueBand(centerDegrees: 240, widthDegrees: 50, hueShiftDegrees: -10, saturationScale: 0.9)]),
            .primaryGrade(g),
            .transfer(.standard(.davinciIntermediate), .decode),
            .gamut(from: .dwg, to: .rec709, adaptation: .bradford),
            .gamutMap(.desaturateNegative(luminance: .rec709)),
            .lut1D(shaper),
            .lut3D(try! LookLUT3D(lut: lut, shaper: nil)),
            .blend(Blend(a: [.exposure(stops: 1)], b: [.saturation(0.5)], amount: 0.25)),
            .toneMap(.filmicRolloff(referenceWhiteNits: 203, peakNits: 1000)),
            .log(LogParameters(base: 2, logSideSlope: 0.1, logSideOffset: 0.5, linSideSlope: 1, linSideOffset: 0.01)),
        ]
    }
}


extension LookProbes {
    /// L4 operations and every transfer variant (GPU parity coverage beyond `everyOperation`).
    public static var extendedOperations: [ColorOperation] {
        var ops: [ColorOperation] = [
            .toneMap(.hdrToSDR), .toneMap(.bt2390EETF(targetPeakNits: 400, sourcePeakNits: 1000, referenceWhiteNits: 203)),
            .toneMap(.bt2446MethodA(targetPeakNits: 1000, referenceWhiteNits: 203)),
            .toneMap(.hdr10PlusBezier(HDR10PlusCurve(kneePointX: 0.1, kneePointY: 0.15, anchors: [0.3, 0.5, 0.65, 0.75, 0.85],
                                                     targetDisplayLuminance: 600, sourceMaxLuminance: 4000))),
            .gamutMap(.softCompression(threshold: 0.8, limit: 1.2, power: 1.2)),
            .log(LogParameters(base: 10, logSideSlope: 0.25, logSideOffset: 0.6, linSideSlope: 5, linSideOffset: 0.05, linSideBreak: 0.01)),
            .log(LogParameters(base: 2, logSideSlope: 0.1, logSideOffset: 0.5, linSideSlope: 1, linSideOffset: 0.01, direction: .decode)),
            .transfer(.gamma(2.2), .decode), .transfer(.gamma(2.2), .encode),
            .transfer(.pq(referenceWhiteNits: 203), .decode), .transfer(.pq(referenceWhiteNits: 203), .encode),
            .transfer(.hlg(referenceWhiteNits: 203, peakNits: 1000, systemGamma: nil), .decode),
            .transfer(.hlg(referenceWhiteNits: 203, peakNits: 1000, systemGamma: nil), .encode),
            .cdl(CDL(slope: SIMD3(1.1, 1, 0.9), power: SIMD3(1.2, 1, 0.8), saturation: 1.1, style: .clamping)),
            .curves(Curves(master: [SIMD2(0, 0.05), SIMD2(0.3, 0.25), SIMD2(0.7, 0.8), SIMD2(1, 0.95)], interpolation: .naturalCubicSpline)),
            .curves(Curves(green: [SIMD2(0, 0), SIMD2(0.5, 0.6), SIMD2(1, 1)], interpolation: .linear)),
            .lut3D(try! LookLUT3D(lut: try! LUT3D.generate(size: 9) { $0 * $0 }, interpolation: .trilinear)),
            .lut3D(try! LookLUT3D(lut: try! LUT3D.generate(size: 5, domainMin: SIMD3(repeating: 0.2), domainMax: SIMD3(repeating: 0.8)) { $0 * 0.5 },
                                  outOfDomain: .passThrough)),
            .lut3D(try! LookLUT3D(lut: try! LUT3D.generate(size: 9) { SIMD3($0.y, $0.z, $0.x) },
                                  shaper: try! LUT1D.generate(size: 256) { SIMD3($0.x.squareRoot(), $0.y.squareRoot(), $0.z.squareRoot()) })),
            .range(RangeOp(minIn: 0.1, maxIn: 0.9, minOut: 0, maxOut: 1, clamp: true)),
            .clamp(ClampOp(lower: 0.1, upper: nil)),
            .splitTone(SplitTone(amount: 0.8, shadowTint: SIMD2(-0.02, -0.01), midtoneTint: SIMD2(0.005, 0.01), highlightTint: SIMD2(0.01, 0.02),
                                 balance: 0.3, globalTint: SIMD2(0.003, 0.006), globalSaturation: 0.9, saturatedScale: 0.85)),
            .filmFade(FilmFade(amount: 0.04, toeWidth: 0.3, highlightRolloff: 0.5, contrast: 1.2)),
        ]
        for f in TransferFunction.allCases where f != .pq && f != .hlg {
            ops.append(.transfer(.standard(f), .decode))
            ops.append(.transfer(.standard(f), .encode))
        }
        return ops
    }
}
