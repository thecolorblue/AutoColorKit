import AutoColorCore
import Foundation
import simd

/// Measurements of one candidate grade on a keyframe (G.5).
package struct CandidateMeasurement: Sendable {
    package var p50DI: Double
    package var sceneAB: SIMD2<Double>
    package var renderedMeanDI: Double
    package var displayAB: SIMD2<Double>
    package var clipFraction: Double
    package var noiseGain: Double
}

/// Per-keyframe solver context: fixed samples, masks, and identity reference measurements.
/// All decisions use CPU Double (H.4). Proxy pixels are subsampled deterministically for speed (see README).
package struct KeyframeEvaluator: Sendable {
    package static let proxySampleCount = 4096
    package static let maxShadowSamples = 192

    package let stats: KeyframeStatistics
    package let output: OutputTransform
    package let samples: [SIMD3<Double>]
    package let midMask: [Bool]
    package let weighted: [RGBSample]
    package let shadowSamples: [SIMD3<Double>]
    private let outToXYZ: Mat3
    private var identityNoiseNorm: Double = 1
    package private(set) var identity: CandidateMeasurement!

    package init(stats: KeyframeStatistics, proxy: [SIMD3<Float>], output: OutputTransform) {
        self.stats = stats
        self.output = output
        let n = proxy.count
        let m = min(Self.proxySampleCount, n)
        samples = (0..<m).map { SIMD3<Double>(proxy[Int((Double($0) + 0.5) * Double(n) / Double(m))]) }
        let mask = samples.map { p -> Bool in
            let y = PrimaryGrade.lumaDI(p)
            return y >= 0.15 && y <= 0.85 && !output.render(p).clipped
        }
        // Empty midtone masks use all pixels (G.5 intent validation).
        midMask = mask.contains(true) ? mask : Array(repeating: true, count: mask.count)
        weighted = stats.rgbSamples
        let shadows = stats.rgbSamples.map { SIMD3<Double>($0.linearDWG) }.filter { PrimaryGrade.lumaDI($0) < 0.25 }
        let stride = max(1, shadows.count / Self.maxShadowSamples)
        shadowSamples = Swift.stride(from: 0, to: shadows.count, by: stride).map { shadows[$0] }.prefix(Self.maxShadowSamples).map { $0 }
        outToXYZ = ColorMatrices.rgbToXYZ(output.config.profile.primaries)
        identityNoiseNorm = max(gradientNorm(PrimaryGrade(.identity)), 1e-6)
        identity = measure(.identity)
    }

    /// `noiseGainCap = clamp(0.035 / max(sigma_shadows, 0.002), 1.1, 4.0)` (E.2).
    package var noiseGainCap: Double {
        min(max(0.035 / max(Double(stats.noise.shadowSigma), 0.002), 1.1), 4.0)
    }

    private func outputLumaDI(_ grade: PrimaryGrade, _ rgb: SIMD3<Double>) -> Double {
        let lin = PrimaryGrade.decodeDI(grade.applyToDI(rgb))
        let r = output.render(lin)
        return PrimaryGrade.lumaDI(output.outputLinearToDWG(r.linear))
    }

    /// RMS central-difference gradient norm of output DI luminance over shadow samples (G.5 Noise).
    private func gradientNorm(_ grade: PrimaryGrade) -> Double {
        guard !shadowSamples.isEmpty else { return 0 }
        let eps = 1e-4
        var acc = 0.0
        for s in shadowSamples {
            let v = PrimaryGrade.encodeDI(s)
            var g2 = 0.0
            for c in 0..<3 {
                var vp = v, vm = v
                vp[c] += eps
                vm[c] -= eps
                let d = (outputLumaDI(grade, PrimaryGrade.decodeDI(vp)) - outputLumaDI(grade, PrimaryGrade.decodeDI(vm))) / (2 * eps)
                g2 += d * d
            }
            acc += g2
        }
        return (acc / Double(shadowSamples.count)).squareRoot()
    }

    package func measure(_ p: GradeParameters) -> CandidateMeasurement {
        let grade = PrimaryGrade(p)
        var lumas = [Double]()
        lumas.reserveCapacity(samples.count)
        var sceneAB = SIMD2<Double>.zero, dispAB = SIMD2<Double>.zero
        var renderedDI = 0.0
        var maskCount = 0.0
        for (i, s) in samples.enumerated() {
            let lin = PrimaryGrade.decodeDI(grade.applyToDI(s))
            lumas.append(PrimaryGrade.lumaDI(lin))
            guard midMask[i] else { continue }
            maskCount += 1
            let lab = Oklab.fromDWG(lin)
            sceneAB += SIMD2(lab.y, lab.z)
            let r = output.render(lin)
            renderedDI += PrimaryGrade.lumaDI(output.outputLinearToDWG(r.linear))
            let dlab = Oklab.fromXYZ(outToXYZ * r.linear)
            dispAB += SIMD2(dlab.y, dlab.z)
        }
        lumas.sort()
        let k = max(maskCount, 1)
        var clipW = 0.0, totalW = 0.0
        for w in weighted {
            totalW += w.weight
            let lin = PrimaryGrade.decodeDI(grade.applyToDI(SIMD3<Double>(w.linearDWG)))
            if output.render(lin).clipped { clipW += w.weight }
        }
        let gain = shadowSamples.isEmpty ? 1 : gradientNorm(grade) / identityNoiseNorm
        return CandidateMeasurement(p50DI: ScalarMath.orderStatistic(sorted: lumas, q: 0.5) ?? 0, sceneAB: sceneAB / k,
                                    renderedMeanDI: renderedDI / k, displayAB: dispAB / k,
                                    clipFraction: totalW > 0 ? clipW / totalW : 0, noiseGain: gain)
    }

    /// E.2 intent-preservation limits by confidence tier.
    package static func intentLimits(_ conf: Double) -> (luma: Double, chroma: Double) {
        if conf < 0.35 { return (0.06, 0.015) }
        if conf < 0.70 { return (0.14, 0.035) }
        return (0.28, 0.070)
    }

    package func intentOK(_ m: CandidateMeasurement, cExp: Double, cWB: Double) -> Bool {
        let dl = abs(m.renderedMeanDI - identity.renderedMeanDI)
        let dc = simd_length(m.displayAB - identity.displayAB)
        return dl <= Self.intentLimits(cExp).luma + 1e-9 && dc <= Self.intentLimits(cWB).chroma + 1e-9
    }
}
