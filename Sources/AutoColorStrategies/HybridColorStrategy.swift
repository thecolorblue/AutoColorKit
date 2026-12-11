import AutoColorAnalysis
import AutoColorCore
import Foundation

/// Solver output with diagnostics.
package struct StrategyResult: Sendable {
    package var timeline: GradeTimeline
    package var diagnostics: [Diagnostic]
    package var evaluationsByShot: [Int: Int]
}

/// Strategy protocol (B.2).
package protocol ColorCorrectionStrategy: Sendable {
    func solve(scene: AnalyzedScene, config: ColorPipelineConfiguration, reference: AnalyzedScene?) async throws -> StrategyResult
}

/// Default hybrid order (steps 1–7): baseline → optional refinement → smoothing → validation/fallback.
package struct HybridColorStrategy: ColorCorrectionStrategy {
    package var selection: StrategySelection

    package init(selection: StrategySelection) { self.selection = selection }

    private struct Solved {
        var time: Double
        var evaluator: KeyframeEvaluator
        var confidence: KeyframeConfidence
        var baseline: GradeParameters
        var refined: GradeParameters
    }

    package func solve(scene: AnalyzedScene, config: ColorPipelineConfiguration, reference: AnalyzedScene?) async throws -> StrategyResult {
        guard reference == nil else {
            throw AutoColorError.invalidConfiguration("reference matching is not available in this build (see README)")
        }
        if config.userLookLUT?.descriptor.placement == .completeOutputTransform {
            throw AutoColorError.invalidConfiguration("automatic solving is prohibited with a complete-output user LUT (H.3)")
        }
        try config.validate()
        let output = try OutputTransform(config.output)
        let baselineStrategy = AnalyticalBaselineStrategy()
        let refiner = IterativeRefinementStrategy(budget: config.strategy.evaluationBudget)
        var diags = [Diagnostic]()
        var keyframes = [GradeKeyframe]()
        var evals = [Int: Int]()

        for shot in scene.shots {
            try Task.checkCancellation()
            let stats = await scene.recordStore.allStatistics(shotID: shot.id)
            let refs = await scene.recordStore.allProxies(shotID: shot.id)
            guard !stats.isEmpty else {
                diags.append(.make("noUsableAnalysisFrames", shotID: shot.id, "identity grade used"))
                keyframes.append(GradeKeyframe(shotID: shot.id, timeSeconds: shot.startSeconds, parameters: .identity))
                continue
            }
            var solved = [Solved]()
            var evalCount = 0
            for (s, ref) in zip(stats, refs) {
                let proxy = AnalyzedScene.rgb(fromProxy: try await scene.proxyStore.load(ref))
                let ev = KeyframeEvaluator(stats: s, proxy: proxy, output: output)
                let priors = (config.strategy.priorOverrides[shot.id] ?? s.priors).clamped()
                let c = AnalyticalBaselineStrategy.confidence(stats: s, priors: priors)
                let base = baselineStrategy.solve(ev, confidence: c, diagnostics: &diags)
                var refined = base
                if selection != .analytical {
                    let prev = solved.last
                    let r = refiner.refine(ev, base: base, previous: prev?.refined, dt: prev.map { s.timestamp.seconds - $0.time } ?? 0, c: c)
                    refined = r.0
                    evalCount += r.evaluations
                }
                solved.append(Solved(time: s.timestamp.seconds, evaluator: ev, confidence: c, baseline: base, refined: refined))
            }
            evals[shot.id] = evalCount
            let times = solved.map(\.time)
            let smoothed = TemporalSmoother.smooth(times: times, grades: solved.map(\.refined), bases: solved.map(\.baseline),
                                                   confidences: solved.map(\.confidence))
            let smoothedBase = TemporalSmoother.smooth(times: times, grades: solved.map(\.baseline), bases: solved.map(\.baseline),
                                                       confidences: solved.map(\.confidence))
            let final = try validate(solved: solved, candidates: smoothed, baselines: smoothedBase, shotID: shot.id, diagnostics: &diags)
            for (k, p) in zip(solved, final) {
                keyframes.append(GradeKeyframe(shotID: shot.id, timeSeconds: k.time, parameters: p))
            }
        }
        diags.append(.make("validationCoverage", "validated \(keyframes.count) keyframes on proxy/weighted samples"))
        let provenance = TimelineProvenance(sourceSHA256: scene.sourceSHA256, durationSeconds: scene.durationSeconds,
                                            inputProfile: scene.inputProfile, inputNormalization: scene.inputNormalization)
        let timeline = GradeTimeline(keyframes: keyframes, shotBoundaries: scene.boundaries, shots: scene.shots, provenance: provenance)
        try timeline.validate()
        return StrategyResult(timeline: timeline, diagnostics: diags, evaluationsByShot: evals)
    }

    /// Step-7 validation (E.5 thresholds) with fallback to smoothed baseline, then identity (G.8).
    private func validate(solved: [Solved], candidates: [GradeParameters], baselines: [GradeParameters], shotID: Int,
                          diagnostics: inout [Diagnostic]) throws -> [GradeParameters] {
        func ok(_ i: Int, _ p: GradeParameters) -> Bool {
            let ev = solved[i].evaluator
            let m = ev.measure(p)
            return m.clipFraction <= ev.identity.clipFraction + 0.01 && m.noiseGain <= ev.noiseGainCap * 1.15
                && ev.intentOK(m, cExp: solved[i].confidence.cExp, cWB: solved[i].confidence.cWB)
        }
        var out = candidates
        for i in out.indices where !ok(i, out[i]) {
            if ok(i, baselines[i]) {
                out[i] = baselines[i]
                diagnostics.append(.make("fallbackToBaseline", shotID: shotID, time: solved[i].time, "refined grade failed validation"))
            } else {
                out[i] = .identity
                diagnostics.append(.make("fallbackToIdentity", shotID: shotID, time: solved[i].time, "baseline failed validation"))
            }
        }
        // Exposure slope between adjacent keyframes.
        let slopeBad = zip(out.indices, out.indices.dropFirst()).contains { a, b in
            abs(Double(out[b].exposure - out[a].exposure)) / max(solved[b].time - solved[a].time, 1e-6) > 0.6
        }
        if slopeBad {
            diagnostics.append(.make("fallbackToIdentity", shotID: shotID, "exposure slope exceeded 0.6 EV/s; shot reset to identity"))
            out = out.map { _ in .identity }
        }
        return out
    }
}
