import AutoColorCore
import Foundation
import simd

/// Loss terms (E.2); skin and reference terms are zero when unavailable.
package struct LossBreakdown: Sendable {
    package var exposure = 0.0, neutral = 0.0, skin = 0.0, clip = 0.0, noise = 0.0, temporal = 0.0, baseline = 0.0, reference = 0.0
    package var total: Double { exposure + neutral + 1.2 * skin + 3.0 * clip + 2.5 * noise + 0.5 * temporal + baseline + 2.0 * reference }
}

/// Strategy 2 — bounded iterative refinement around the analytical baseline (E.2, G.6).
package struct IterativeRefinementStrategy: Sendable {
    package var budget: Int
    /// 200 instead of the G.6 default of 80: the budget the restarts need to converge (README decision 25).
    package static let defaultBudget = 200
    package var order: [OptimizationCoordinate]

    package init(budget: Int = IterativeRefinementStrategy.defaultBudget, order: [OptimizationCoordinate] = OptimizationCoordinate.standard) {
        self.budget = budget
        self.order = order
    }

    /// Per-coordinate trust bounds: global ∩ |p − p_base| ≤ r_p · c_group.
    package static func trustBounds(_ base: GradeParameters, _ c: KeyframeConfidence, order: [OptimizationCoordinate]) -> ([Double], [Double]) {
        var lo = [Double](), hi = [Double]()
        for k in order {
            let r = k.trustRadius * (k.isTonal ? c.cExp : c.cWB)
            let b = k.get(base)
            lo.append(max(k.bounds.lowerBound, b - r))
            hi.append(min(k.bounds.upperBound, b + r))
        }
        return (lo, hi)
    }

    package func loss(_ ev: KeyframeEvaluator, _ p: GradeParameters, base: GradeParameters, previous: GradeParameters?,
                      dt: Double, c: KeyframeConfidence) -> LossBreakdown {
        let m = ev.measure(p)
        var l = LossBreakdown()
        // With a reference, L_exposure / L_neutral have weight 0 and L_ref drives the match (E.2).
        if ev.reference == nil {
            l.exposure = c.cExp * pow((m.p50DI - c.target) / 0.25, 2)
            l.neutral = c.cWB * simd_length_squared(m.sceneAB) / (0.04 * 0.04)
        }
        l.reference = m.referenceError
        // L_skin: mask confidence × error, gated by (1 − coloredLightIntent) × illuminant evidence (G.5).
        l.skin = Double(ev.stats.skinMaskConfidence) * m.skinError
            * (1 - Double(c.priors.coloredLightIntent)) * Double(c.priors.illuminantEvidenceConfidence)
        l.clip = max(0, m.clipFraction - ev.identity.clipFraction - 0.002) / 0.01
        l.noise = pow(max(0, m.noiseGain - ev.noiseGainCap), 2)
        let coords = order
        if let previous {
            l.temporal = coords.reduce(0) { $0 + pow(($1.get(p) - $1.get(previous)) / $1.trustRadius, 2) } / Double(coords.count) / max(dt, 0.5)
        }
        let dev = coords.reduce(0) { $0 + pow(($1.get(p) - $1.get(base)) / $1.trustRadius, 2) } / Double(coords.count)
        l.baseline = (1.5 - min(c.cExp, c.cWB)) * dev
        return l
    }

    package func refine(_ ev: KeyframeEvaluator, base: GradeParameters, previous: GradeParameters?, dt: Double,
                        c: KeyframeConfidence, start: GradeParameters? = nil) -> (GradeParameters, evaluations: Int, loss: Double) {
        let (lo, hi) = Self.trustBounds(base, c, order: order)
        var cd = CoordinateDescent(steps: order.map(\.initialStep), lower: lo, upper: hi, budget: budget)
        cd.minimumSweeps = 3
        func params(_ x: [Double]) -> GradeParameters {
            var p = base
            for (k, v) in zip(order, x) { p = k.set(p, v) }
            return p
        }
        let objective = { (x: [Double]) -> Double in self.loss(ev, params(x), base: base, previous: previous, dt: dt, c: c).total }
        var r = cd.minimize(start: order.map { $0.get(start ?? base) }, objective: objective)
        var used = r.evaluations
        // Restarts (SD-2, README decision 25). The G.6 rule halves the steps after a non-improving sweep and then stops at
        // once, so it can end before trying the smaller steps, at a point that depends on coordinate order. Restart the same
        // descent from the best point with the initial steps while the remaining budget allows at least one full sweep and
        // the restart improves. A restart only accepts improvements, so the result is never worse than plain G.6.
        while budget - used >= 1 + 2 * order.count {
            var again = cd
            again.budget = budget - used
            let next = again.minimize(start: r.point, objective: objective)
            used += next.evaluations
            guard next.loss < r.loss - 1e-12 else { break }
            r = next
        }
        return (params(r.point), used, r.loss)
    }
}

/// Within-shot Gaussian smoothing (E.5), Jacobi update, reprojected into trust bounds.
package enum TemporalSmoother {
    package static func smooth(times: [Double], grades: [GradeParameters], bases: [GradeParameters],
                               confidences: [KeyframeConfidence], sigma: Double = 1.5,
                               coordinates: [OptimizationCoordinate] = OptimizationCoordinate.standard) -> [GradeParameters] {
        guard grades.count > 1 else { return grades }
        let coords = coordinates
        return grades.indices.map { i in
            var out = grades[i]
            let (lo, hi) = IterativeRefinementStrategy.trustBounds(bases[i], confidences[i], order: coords)
            for (ci, k) in coords.enumerated() {
                var num = 0.0, den = 0.0
                for j in grades.indices where abs(times[j] - times[i]) <= 3 * sigma + 1e-12 {
                    let w = exp(-pow(times[j] - times[i], 2) / (2 * sigma * sigma))
                    num += w * k.get(grades[j])
                    den += w
                }
                out = k.set(out, min(max(num / den, lo[ci]), hi[ci]))
            }
            return out
        }
    }
}
