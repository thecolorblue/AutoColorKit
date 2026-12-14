import AutoColorCore
import Foundation

/// Pure helpers applying a validated advisor response (E.3 "Validation & application", B.2).
/// Priors blend before the final analytical baseline; deltas only shift Strategy 2's start, never the anchor.
package enum AdvisorIntegration {
    /// E.3 critique trigger: mean final post-refinement `L` over a shot's keyframes must exceed this.
    package static let critiqueLossThreshold = 0.5
    /// E.3 delta clamp: `0.5 * r_p * c_group`.
    package static let deltaTrustFraction = 0.5

    /// The E.2 coordinate each `AdvisorDeltas` field shifts.
    package static var deltaCoordinates: [(WritableKeyPath<AdvisorDeltas, Float?>, OptimizationCoordinate)] {[
        (\.exposure, .exposure), (\.temperature, .temperature), (\.tint, .tint), (\.contrast, .contrast),
        (\.shadows, .shadows), (\.highlights, .highlights), (\.saturation, .saturation),
    ]}

    /// (a) Blends the five prior fields toward the response by `response.confidence` (clamped to `[0,1]`).
    package static func blendPriors(_ base: SceneSemanticPriors, response: AdvisorResponse) -> SceneSemanticPriors {
        let c = response.confidence.isFinite ? min(max(response.confidence, 0), 1) : 0
        let r = response.priors
        func mix(_ a: Float, _ b: Float) -> Float { a + (b - a) * c }
        return SceneSemanticPriors(
            darknessIntent: mix(base.darknessIntent, r.darknessIntent),
            coloredLightIntent: mix(base.coloredLightIntent, r.coloredLightIntent),
            highKeyIntent: mix(base.highKeyIntent, r.highKeyIntent),
            exposureEvidenceConfidence: mix(base.exposureEvidenceConfidence, r.exposureEvidenceConfidence),
            illuminantEvidenceConfidence: mix(base.illuminantEvidenceConfidence, r.illuminantEvidenceConfidence)
        ).clamped()
    }

    /// (b) Clamps each delta to `±0.5 * r_p * c_group` (tonal → `cExp`, color → `cWB`); non-finite → nil.
    package static func clampedDeltas(_ deltas: AdvisorDeltas, confidence c: KeyframeConfidence) -> AdvisorDeltas {
        clampedDeltas(deltas, cExp: c.cExp, cWB: c.cWB)
    }

    package static func clampedDeltas(_ deltas: AdvisorDeltas, cExp: Double, cWB: Double) -> AdvisorDeltas {
        deltaCoordinates.reduce(into: AdvisorDeltas()) { out, pair in
            guard let d = deltas[keyPath: pair.0], d.isFinite else { return }
            let limit = deltaLimit(pair.1, cExp: cExp, cWB: cWB)
            out[keyPath: pair.0] = Float(min(max(Double(d), -limit), limit))
        }
    }

    /// `0.5 * r_p * c_group`, with the group confidence clamped to `[0,1]`.
    package static func deltaLimit(_ k: OptimizationCoordinate, cExp: Double, cWB: Double) -> Double {
        let g = k.isTonal ? cExp : cWB
        let cg = g.isFinite ? min(max(g, 0), 1) : 0
        return deltaTrustFraction * k.trustRadius * cg
    }

    /// (c) Returns a new refinement start: `start + delta` per field, projected into the coordinate bounds.
    /// The caller passes already-clamped deltas; the baseline anchor itself is never modified.
    package static func apply(deltas: AdvisorDeltas, to start: GradeParameters) -> GradeParameters {
        deltaCoordinates.reduce(start) { p, pair in
            guard let d = deltas[keyPath: pair.0], d.isFinite else { return p }
            let k = pair.1
            let v = min(max(k.get(p) + Double(d), k.bounds.lowerBound), k.bounds.upperBound)
            return k.set(p, v)
        }
    }

    /// (d) E.3 critique trigger.
    package static func critiqueNeeded(meanLoss: Double) -> Bool {
        meanLoss.isFinite && meanLoss > critiqueLossThreshold
    }

    /// (e) E.3 telemetry from keyframe statistics plus the current Vision priors.
    package static func telemetry(from stats: KeyframeStatistics, priors: SceneSemanticPriors) -> AdvisorTelemetry {
        AdvisorTelemetry(
            p10DI: Float(stats.proxyLumaDI.p10), p50DI: Float(stats.proxyLumaDI.p50), p90DI: Float(stats.proxyLumaDI.p90),
            castOklab: [Float(stats.oklabMean.y), Float(stats.oklabMean.z)],
            shadowNoise: stats.noise.shadowSigma, clipFraction: Float(stats.identityClipFraction),
            visionPriors: priors)
    }
}
