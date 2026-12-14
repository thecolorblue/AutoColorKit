import AutoColorCore
import Foundation
import simd

/// Resolved confidence state for one keyframe (E.1/E.2).
package struct KeyframeConfidence: Sendable, Hashable {
    package var priors: SceneSemanticPriors
    package var cExp: Double
    package var cWB: Double
    package var confWB: Double
    package var tier: Int
    package var target: Double
    package var maxExpBoost: Double
    package var maxShadows: Double
    package var noiseGate: Double
}

/// The luminance domain in which exposure tiers and targets are judged.
///
/// The tier thresholds and targets in `AnalyticalBaselineStrategy.confidence` are calibrated for display-referred
/// delivery where scene luminance below the A.6 knee reaches the display unchanged (SDR in, SDR out). When an HDR
/// source is delivered as SDR, the HDR→SDR compression renders the same scene luminance much darker (0.38 DI ≈ 57%
/// code for SDR, ≈36% through the compression), so a normally exposed HLG clip would read as overexposed. In that
/// mode the source median is first mapped to the SDR-equivalent DI it will display at, judged there, and the target
/// is mapped back to scene DI for the solver.
package enum ExposureDomain: Sendable, Hashable {
    case scene
    case hdrToSDR

    package init(output: OutputTransform) {
        self = output.config.toneMappingMode == .hdrToSDR ? .hdrToSDR : .scene
    }

    /// Scene `Y_DI` → the DI of the display luminance it renders at.
    package func displayDI(fromScene di: Double) -> Double {
        switch self {
        case .scene: return di
        case .hdrToSDR: return Transfer.encodeDI(OutputTransform.hdrToSDRLuminance(Transfer.decodeDI(di)))
        }
    }

    /// Display-equivalent DI → the scene `Y_DI` that renders at it.
    package func sceneDI(fromDisplay di: Double) -> Double {
        switch self {
        case .scene: return di
        case .hdrToSDR: return Transfer.encodeDI(OutputTransform.hdrToSDRLuminanceInverse(Transfer.decodeDI(di)))
        }
    }
}

/// Strategy 1 — deterministic analytical baseline (E.1, G.6 "Baseline without a reference").
package struct AnalyticalBaselineStrategy: Sendable {
    package init() {}

    /// Resolves confidence, tier, and the exposure target (in scene `Y_DI`). Tiers are classified on the median's
    /// display-equivalent DI (see `ExposureDomain`).
    package static func confidence(stats: KeyframeStatistics, priors p: SceneSemanticPriors,
                                   domain: ExposureDomain = .scene) -> KeyframeConfidence {
        let lab = Oklab.fromDWG(stats.shadesOfGray)
        let castMag = (lab.y * lab.y + lab.z * lab.z).squareRoot()
        let confWB = ScalarMath.clamp(1 - Double(p.coloredLightIntent), 0.1, 1) * ScalarMath.smoothstep(0.015, 0.06, castMag)
            * ScalarMath.clamp(1 - stats.chromaVariance / 0.08, 0.2, 1)
        let cExp = Double(p.exposureEvidenceConfidence) * (1 - Double(p.darknessIntent))
        let cWB = stats.eligibleMidtonePixelCount < 16 ? 0 : confWB * Double(p.illuminantEvidenceConfidence)
        let sceneP50 = stats.proxyLumaDI.p50
        let p50 = domain.displayDI(fromScene: sceneP50)
        let dark = Double(p.darknessIntent)
        let tier: Int, displayTarget: Double, boost: Double, shadows: Double
        if p50 < 0.10 || dark >= 0.75 {
            (tier, displayTarget, boost, shadows) = (3, p50, 0.25, 0.15)
        } else if (p50 >= 0.10 && p50 < 0.18) || (p50 < 0.28 && dark >= 0.5) {
            (tier, displayTarget, boost, shadows) = (2, max(p50, 0.22), 0.6, 0.25)
        } else if p50 >= 0.18 && p50 < 0.28 {
            (tier, displayTarget, boost, shadows) = (1, 0.33, 1.2, 0.40)
        } else {
            (tier, displayTarget, boost, shadows) = (0, 0.38, 1.5, 0.35)
        }
        // Tier 3 keeps the source median exactly; the others map the display target back to scene DI.
        let target = tier == 3 ? sceneP50 : domain.sceneDI(fromDisplay: displayTarget)
        let sigma = Double(stats.noise.shadowSigma)
        let gate = ScalarMath.clamp(1 - (sigma - 0.008) / 0.025, 0.15, 1)
        return KeyframeConfidence(priors: p, cExp: cExp, cWB: cWB, confWB: confWB, tier: tier, target: target,
                                  maxExpBoost: boost, maxShadows: shadows, noiseGate: gate)
    }

    /// Five-iteration Gauss–Newton WB fit (G.6 step 1). Returns nil when singular/non-finite.
    package static func solveWhiteBalance(illuminant e: SIMD3<Double>) -> (Double, Double)? {
        func residual(_ t: Double, _ n: Double) -> SIMD3<Double> {
            WhiteBalance.matrix(temperature: t, tint: n) * e - SIMD3(1, 1, 1)
        }
        var t = 0.0, n = 0.0
        let h = 1e-4
        for _ in 0..<5 {
            let r = residual(t, n)
            let jt = (residual(t + h, n) - residual(t - h, n)) / (2 * h)
            let jn = (residual(t, n + h) - residual(t, n - h)) / (2 * h)
            let a11 = simd_dot(jt, jt) + 1e-6, a12 = simd_dot(jt, jn), a22 = simd_dot(jn, jn) + 1e-6
            let b1 = -simd_dot(jt, r), b2 = -simd_dot(jn, r)
            let det = a11 * a22 - a12 * a12
            guard abs(det) > 1e-18 else { return nil }
            t = ScalarMath.clamp(t + (b1 * a22 - b2 * a12) / det, -1, 1)
            n = ScalarMath.clamp(n + (a11 * b2 - a12 * b1) / det, -1, 1)
        }
        return t.isFinite && n.isFinite ? (t, n) : nil
    }

    /// Computes the conservative baseline for one keyframe and enforces G.6 step-4 constraints.
    package func solve(_ ev: KeyframeEvaluator, confidence c: KeyframeConfidence, diagnostics: inout [Diagnostic]) -> GradeParameters {
        let s = ev.stats
        var p = GradeParameters.identity
        // 1. White balance.
        if c.cWB > 0 {
            if let (t, n) = Self.solveWhiteBalance(illuminant: s.shadesOfGray) {
                p.temperature = Float(ScalarMath.clamp(t * 0.75 * c.cWB, -0.6, 0.6))
                p.tint = Float(ScalarMath.clamp(n * 0.75 * c.cWB, -0.4, 0.4))
            } else {
                diagnostics.append(.make("wbSolveFailed", shotID: s.shotID, time: s.timestamp.seconds, "singular WB solve"))
            }
        }
        // 2. Exposure and shadows.
        let p50 = s.proxyLumaDI.p50
        var ev2 = log2(max(Transfer.decodeDI(c.target), 1e-6) / max(Transfer.decodeDI(p50), 1e-6))
        ev2 = ScalarMath.clamp(ev2, -1.5, c.maxExpBoost) * c.cExp
        let hasNoise = s.noise.hasShadowEvidence
        if ev2 > 0 { ev2 = hasNoise ? ev2 * c.noiseGate : 0 } else { ev2 *= 1 - Double(c.priors.highKeyIntent) }
        p.exposure = Float(ev2)
        let median = ev.measure(p).p50DI
        p.shadows = hasNoise ? Float(ScalarMath.clamp((c.target - median) / 0.12, 0, c.maxShadows) * c.cExp * c.noiseGate) : 0
        // 3. Contrast.
        let spread = s.proxyLumaDI.p90 - s.proxyLumaDI.p10
        let proposal = ScalarMath.clamp(1 + 0.5 * (0.55 / max(spread, 0.15) - 1), 0.85, 1.25)
        p.contrast = Float(1 + c.cExp * (proposal - 1))
        // 4. Constraints with strength back-off toward identity.
        if passes(ev, p, c) { return p }
        var strength = 0.5
        while strength >= 1.0 / 256 {
            let cand = GradeParameters.identity.interpolated(to: p, t: Float(strength))
            if passes(ev, cand, c) { return cand }
            strength /= 2
        }
        return .identity
    }

    package func passes(_ ev: KeyframeEvaluator, _ p: GradeParameters, _ c: KeyframeConfidence) -> Bool {
        let m = ev.measure(p)
        return m.clipFraction <= ev.identity.clipFraction + 0.002 && m.noiseGain <= ev.noiseGainCap
            && ev.intentOK(m, cExp: c.cExp, cWB: c.cWB)
    }
}
