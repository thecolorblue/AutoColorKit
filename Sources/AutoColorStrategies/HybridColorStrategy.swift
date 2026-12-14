import AutoColorAnalysis
import AutoColorCore
import Foundation
import simd

/// A synthesized residual LUT for one shot, before the Kit stores it as an asset (G.3 / G.7).
package struct ResidualCandidate: Sendable {
    package var shotID: Int
    package var loaded: LoadedLUT
    package var fingerprint: String
    package var provenance: ResidualProvenance
}

/// Solver output with diagnostics.
package struct StrategyResult: Sendable {
    /// Timeline without residual asset references (the Kit attaches them after saving `residuals`).
    package var timeline: GradeTimeline
    package var residuals: [ResidualCandidate]
    package var diagnostics: [Diagnostic]
    package var evaluationsByShot: [Int: Int]
    package var advisorResponses: [AdvisorResponse]
    /// Smoothed baseline per keyframe (same order as `timeline.keyframes`), the G.8 first fallback.
    package var fallbackBaselines: [GradeParameters] = []
}

/// Optional inputs beyond configuration.
package struct StrategyContext: Sendable {
    package var userLook: LoadedLUT?
    package var advisor: (any ColorAdvisorProvider)?
    package init(userLook: LoadedLUT? = nil, advisor: (any ColorAdvisorProvider)? = nil) {
        self.userLook = userLook
        self.advisor = advisor
    }
}

/// Strategy protocol (B.2).
package protocol ColorCorrectionStrategy: Sendable {
    func solve(scene: AnalyzedScene, config: ColorPipelineConfiguration, reference: AnalyzedScene?, context: StrategyContext) async throws -> StrategyResult
}

/// Default hybrid order (E, G.6–G.8): priors (+ advisor) → baseline (or reference fit) → refinement → smoothing →
/// related-shot matching → Step-7 validation/fallback (+ optional critique) → residual LUT synthesis → revalidation.
package struct HybridColorStrategy: ColorCorrectionStrategy {
    package var selection: StrategySelection

    package init(selection: StrategySelection) { self.selection = selection }

    /// Per-keyframe solve state. The proxy and its 36,864-sample evaluator (`heavy`) are loaded only while a pass works on
    /// the keyframe's shot and released afterwards, so memory stays bounded by the largest shot (or shot group) instead of
    /// growing with clip duration (P5 footprint plateau). Reloading is deterministic: same stats, proxy and reference targets.
    struct Solved {
        struct Heavy {
            var proxy: [SIMD3<Float>]
            var evaluator: KeyframeEvaluator
        }
        var time: Double
        var reference: ReferenceTargets?
        var heavy: Heavy?
        var proxy: [SIMD3<Float>] {
            guard let heavy else { preconditionFailure("keyframe data not loaded for this pass") }
            return heavy.proxy
        }
        var evaluator: KeyframeEvaluator {
            get {
                guard let heavy else { preconditionFailure("keyframe data not loaded for this pass") }
                return heavy.evaluator
            }
            set { heavy?.evaluator = newValue }
        }
        var confidence: KeyframeConfidence
        var baseline: GradeParameters
        var start: GradeParameters
        var refined: GradeParameters
        var final: GradeParameters
    }

    struct Shared {
        var config: ColorPipelineConfiguration
        var output: OutputTransform
        var context: StrategyContext
        var coords: [OptimizationCoordinate]
        var refiner: IterativeRefinementStrategy
        var referenceProxy: [SIMD3<Float>]?
    }

    package func solve(scene: AnalyzedScene, config: ColorPipelineConfiguration, reference: AnalyzedScene?) async throws -> StrategyResult {
        try await solve(scene: scene, config: config, reference: reference, context: StrategyContext())
    }

    package func solve(scene: AnalyzedScene, config: ColorPipelineConfiguration, reference: AnalyzedScene?,
                       context: StrategyContext) async throws -> StrategyResult {
        if config.userLookLUT?.descriptor.placement == .completeOutputTransform || context.userLook?.descriptor.placement == .completeOutputTransform {
            throw AutoColorError.invalidConfiguration("automatic solving is prohibited with a complete-output user LUT (H.3)")
        }
        if context.advisor != nil && selection != .hybrid {
            throw AutoColorError.invalidConfiguration("advisor is only accepted for .hybrid strategy")
        }
        try config.validate()
        for g in config.strategy.shotGroups where !g.allSatisfy({ $0 < scene.shots.count }) {
            throw AutoColorError.invalidConfiguration("shot group references unknown shot")
        }
        let coords = OptimizationCoordinate.active(includeUserLUTIntensity: config.strategy.optimizeUserLUTIntensity && context.userLook != nil)
        var shared = Shared(config: config, output: try OutputTransform(config.output), context: context, coords: coords,
                            refiner: IterativeRefinementStrategy(budget: config.strategy.evaluationBudget, order: coords), referenceProxy: nil)
        var diags = [Diagnostic]()
        if let reference { shared.referenceProxy = try await Self.referenceProxy(reference) }

        var shots = [[Solved]]()
        var evals = [Int: Int]()
        var responses = [AdvisorResponse]()
        for shot in scene.shots {
            try Task.checkCancellation()
            var (solved, n, response) = try await solveShot(shot.id, scene: scene, shared: shared, diagnostics: &diags)
            Self.unload(&solved)
            shots.append(solved)
            evals[shot.id] = n
            if let response { responses.append(response) }
        }
        for group in config.strategy.shotGroups {
            for id in Set(group) { try await load(&shots[id], shotID: scene.shots[id].id, scene: scene, shared: shared) }
            matchRelatedShots(&shots, groups: [group], shared: shared)
            for id in Set(group) { Self.unload(&shots[id]) }
        }
        for (i, shot) in scene.shots.enumerated() where !shots[i].isEmpty {
            try await load(&shots[i], shotID: shot.id, scene: scene, shared: shared)
            try validate(&shots[i], shotID: shot.id, userLook: context.userLook, diagnostics: &diags)
            Self.unload(&shots[i])
        }
        if let advisor = context.advisor, config.strategy.enableAdvisorCritique {
            for (i, shot) in scene.shots.enumerated() where !shots[i].isEmpty {
                try await load(&shots[i], shotID: shot.id, scene: scene, shared: shared)
                if let r = try await critique(&shots[i], shotID: shot.id, advisor: advisor, shared: shared, diagnostics: &diags) { responses.append(r) }
                Self.unload(&shots[i])
            }
        }
        var residuals = [ResidualCandidate]()
        var keyframes = [GradeKeyframe]()
        for (i, shot) in scene.shots.enumerated() {
            if shots[i].isEmpty {
                diags.append(.make("noUsableAnalysisFrames", shotID: shot.id, "identity grade used"))
                keyframes.append(GradeKeyframe(shotID: shot.id, timeSeconds: shot.startSeconds, parameters: .identity))
            } else {
                keyframes += shots[i].map { GradeKeyframe(shotID: shot.id, timeSeconds: $0.time, parameters: $0.final) }
            }
        }
        let refInterp = reference.map { _ in ReferenceInterpretation(inputProfile: nil, inputNormalization: config.inputNormalization) }
        if let reference, let refProxy = shared.referenceProxy, config.strategy.enableResidualLUT, let refInterp {
            for (i, shot) in scene.shots.enumerated() where !shots[i].isEmpty {
                try await load(&shots[i], shotID: shot.id, scene: scene, shared: shared)
                defer { Self.unload(&shots[i]) }
                if let r = try synthesizeResidual(&shots[i], shotID: shot.id, keyframes: keyframes, scene: scene, referenceSHA: reference.sourceSHA256,
                                                  interpretation: refInterp, referenceProxy: refProxy, shared: shared, diagnostics: &diags) {
                    residuals.append(r)
                }
            }
        }
        diags.append(.make("validationCoverage", "validated \(keyframes.count) keyframes on all proxy pixels and weighted samples; full-resolution validation runs at export"))
        let evidence = zip(scene.shots, shots).flatMap { shot, solved in
            solved.map { s in
                ValidationEvidence(shotID: shot.id, timeSeconds: s.time,
                                   sourcePTS: MediaTimestamp(value: scene.firstPTS.value + Int64((s.time * Double(scene.firstPTS.timescale)).rounded()),
                                                             timescale: scene.firstPTS.timescale),
                                   priors: s.confidence.priors, exposureConfidence: min(max(s.confidence.cExp, 0), 1),
                                   whiteBalanceConfidence: min(max(s.confidence.cWB, 0), 1))
            }
        }
        let provenance = TimelineProvenance(sourceSHA256: scene.sourceSHA256, firstPTS: scene.firstPTS, durationSeconds: scene.durationSeconds,
                                            inputProfile: scene.inputProfile, inputNormalization: scene.inputNormalization,
                                            inputChromaSiting: scene.inputChromaSiting, referenceSHA256: reference?.sourceSHA256,
                                            referenceInterpretation: refInterp, evidence: evidence)
        let timeline = GradeTimeline(keyframes: keyframes, shotBoundaries: scene.boundaries, shots: scene.shots, provenance: provenance)
        try timeline.validate()
        var baselines = [GradeParameters]()
        for (i, shot) in scene.shots.enumerated() {
            if shots[i].isEmpty { baselines.append(.identity); continue }
            let sb = TemporalSmoother.smooth(times: shots[i].map(\.time), grades: shots[i].map(\.baseline), bases: shots[i].map(\.baseline),
                                             confidences: shots[i].map(\.confidence))
            _ = shot
            baselines += sb
        }
        return StrategyResult(timeline: timeline, residuals: residuals, diagnostics: diags, evaluationsByShot: evals, advisorResponses: responses,
                              fallbackBaselines: baselines)
    }

    /// The single-shot reference's midpoint keyframe proxy (G.7).
    static func referenceProxy(_ reference: AnalyzedScene) async throws -> [SIMD3<Float>] {
        guard reference.shots.count == 1 else {
            throw AutoColorError.invalidConfiguration("reference must be a single-shot video (found \(reference.shots.count) shots)")
        }
        let refs = try await reference.recordStore.allProxies(shotID: 0)
        guard !refs.isEmpty else { throw AutoColorError.invalidConfiguration("reference has no analyzable keyframe") }
        return AnalyzedScene.rgb(fromProxy: try await reference.proxyStore.load(refs[(refs.count - 1) / 2]))
    }

    // MARK: Per-shot solve

    private func solveShot(_ shotID: Int, scene: AnalyzedScene, shared: Shared, diagnostics: inout [Diagnostic]) async throws
        -> ([Solved], Int, AdvisorResponse?) {
        let stats = try await scene.recordStore.allStatistics(shotID: shotID)
        let refs = try await scene.recordStore.allProxies(shotID: shotID)
        guard !stats.isEmpty else { return ([], 0, nil) }
        var proxies = [[SIMD3<Float>]]()
        for ref in refs { proxies.append(AnalyzedScene.rgb(fromProxy: try await scene.proxyStore.load(ref))) }
        let config = shared.config
        let baselineStrategy = AnalyticalBaselineStrategy()
        // Priors: statistics/Vision → caller override (replaces all five fields) → advisor blend (G.5).
        var priors = stats.map { (config.strategy.priorOverrides[shotID] ?? $0.priors).clamped() }
        var response: AdvisorResponse?
        var deltas = AdvisorDeltas()
        if let advisor = shared.context.advisor {
            response = try await initialAdvice(shotID: shotID, stats: stats, proxies: proxies, priors: priors, advisor: advisor,
                                               shared: shared, diagnostics: &diagnostics)
            if let r = response {
                priors = priors.map { AdvisorIntegration.blendPriors($0, response: r) }
                deltas = r.suggestedDeltas
            }
        }
        var solved = [Solved]()
        for (k, s) in stats.enumerated() {
            let ev = KeyframeEvaluator(stats: s, proxy: proxies[k], output: shared.output, userLook: shared.context.userLook)
            let c = AnalyticalBaselineStrategy.confidence(stats: s, priors: priors[k], domain: ExposureDomain(output: shared.output))
            let base = baselineStrategy.solve(ev, confidence: c, diagnostics: &diagnostics)
            solved.append(Solved(time: s.timestamp.seconds, reference: nil, heavy: .init(proxy: proxies[k], evaluator: ev), confidence: c,
                                 baseline: base, start: base, refined: base, final: base))
        }
        // Reference fit replaces the baseline anchor (E.2) and adds L_ref targets.
        if let refProxy = shared.referenceProxy {
            let mid = (solved.count - 1) / 2
            let (lo, hi) = IterativeRefinementStrategy.trustBounds(solved[mid].baseline, solved[mid].confidence, order: ReferenceMatcher.coordinates)
            let fit = try ReferenceMatcher().fit(source: proxies, reference: refProxy, baseline: solved[mid].baseline, bounds: (lo, hi))
            for k in solved.indices {
                let targets = ReferenceTargets.make(proxy: proxies[k], transfer: fit.transfer)
                solved[k].reference = targets
                solved[k].evaluator = KeyframeEvaluator(stats: stats[k], proxy: proxies[k], output: shared.output,
                                                         userLook: shared.context.userLook, reference: targets)
                solved[k].baseline = fit.parameters
            }
        }
        for k in solved.indices {
            let c = solved[k].confidence
            solved[k].start = AdvisorIntegration.apply(deltas: AdvisorIntegration.clampedDeltas(deltas, confidence: c), to: solved[k].baseline)
        }
        let evals = refineAndSmooth(&solved, shared: shared)
        return (solved, evals, response)
    }

    /// Strategy 2 refinement (chronological, temporal term vs the finalized previous keyframe) + E.5 smoothing.
    private func refineAndSmooth(_ solved: inout [Solved], shared: Shared) -> Int {
        var count = 0
        for k in solved.indices {
            var refined = solved[k].start
            if selection != .analytical {
                let prev = k > 0 ? solved[k - 1] : nil
                let r = shared.refiner.refine(solved[k].evaluator, base: solved[k].baseline, previous: prev?.refined,
                                              dt: prev.map { solved[k].time - $0.time } ?? 0, c: solved[k].confidence, start: solved[k].start)
                refined = r.0
                count += r.evaluations
            }
            solved[k].refined = refined
        }
        smooth(&solved, coords: shared.coords)
        return count
    }

    private func smooth(_ solved: inout [Solved], coords: [OptimizationCoordinate]) {
        let times = solved.map(\.time)
        let smoothed = TemporalSmoother.smooth(times: times, grades: solved.map(\.refined), bases: solved.map(\.baseline),
                                               confidences: solved.map(\.confidence), coordinates: coords)
        for k in solved.indices { solved[k].final = smoothed[k] }
    }

    // MARK: Bounded keyframe data

    /// Reloads a shot's proxies from the disk-backed stores and rebuilds its evaluators exactly as `solveShot` built them.
    private func load(_ solved: inout [Solved], shotID: Int, scene: AnalyzedScene, shared: Shared) async throws {
        guard solved.contains(where: { $0.heavy == nil }) else { return }
        let stats = try await scene.recordStore.allStatistics(shotID: shotID)
        let refs = try await scene.recordStore.allProxies(shotID: shotID)
        guard stats.count == solved.count, refs.count == solved.count else {
            throw AutoColorError.invalidConfiguration("analysis store for shot \(shotID) changed during solving")
        }
        for k in solved.indices {
            let proxy = AnalyzedScene.rgb(fromProxy: try await scene.proxyStore.load(refs[k]))
            let ev = KeyframeEvaluator(stats: stats[k], proxy: proxy, output: shared.output, userLook: shared.context.userLook,
                                       reference: solved[k].reference)
            solved[k].heavy = .init(proxy: proxy, evaluator: ev)
        }
    }

    private static func unload(_ solved: inout [Solved]) {
        for k in solved.indices { solved[k].heavy = nil }
    }

    // MARK: Related shots (G.6)

    private func matchRelatedShots(_ shots: inout [[Solved]], groups: [[Int]], shared: Shared) {
        func shotMeans(_ s: [Solved]) -> (Double, SIMD2<Double>)? {
            guard !s.isEmpty else { return nil }
            var di = 0.0, ab = SIMD2<Double>.zero
            for k in s {
                let m = k.evaluator.measure(k.final)
                di += m.renderedMeanDI
                ab += m.displayAB
            }
            return (di / Double(s.count), ab / Double(s.count))
        }
        let coords: [OptimizationCoordinate] = [.exposure, .temperature, .tint]
        for group in groups {
            let means = group.compactMap { shots[$0].isEmpty ? nil : shotMeans(shots[$0]) }
            guard means.count >= 2, let tDI = ScalarMath.median(means.map(\.0)), let tA = ScalarMath.median(means.map(\.1.x)),
                  let tB = ScalarMath.median(means.map(\.1.y)) else { continue }
            for id in group {
                for k in shots[id].indices {
                    let s = shots[id][k]
                    let (lo, hi) = IterativeRefinementStrategy.trustBounds(s.baseline, s.confidence, order: coords)
                    let cd = CoordinateDescent(steps: [0.25, 0.10, 0.08], lower: lo, upper: hi, budget: 61)
                    func params(_ x: [Double]) -> GradeParameters {
                        var p = s.final
                        for (c, v) in zip(coords, x) { p = c.set(p, v) }
                        return p
                    }
                    let ev = s.evaluator
                    let r = cd.minimize(start: coords.map { $0.get(s.final) }) { x in
                        let p = params(x)
                        let m = ev.measure(p)
                        let dev = coords.reduce(0) { $0 + pow(($1.get(p) - $1.get(s.baseline)) / $1.trustRadius, 2) } / Double(coords.count)
                        let lBase = (1.5 - min(s.confidence.cExp, s.confidence.cWB)) * dev
                        let clip = max(0, m.clipFraction - ev.identity.clipFraction - 0.002) / 0.01
                        let noise = pow(max(0, m.noiseGain - ev.noiseGainCap), 2)
                        return pow((m.renderedMeanDI - tDI) / 0.25, 2) + (pow(m.displayAB.x - tA, 2) + pow(m.displayAB.y - tB, 2)) / (0.04 * 0.04)
                            + lBase + 3 * clip + 2.5 * noise
                    }
                    shots[id][k].refined = params(r.point)
                }
                smooth(&shots[id], coords: shared.coords)
            }
        }
    }

    // MARK: Validation (E.5 / G.8)

    private func passes(_ s: Solved, _ p: GradeParameters, evaluator: KeyframeEvaluator? = nil) -> Bool {
        let ev = evaluator ?? s.evaluator
        let m = ev.measure(p)
        return m.clipFraction <= ev.identity.clipFraction + 0.01 && m.noiseGain <= ev.noiseGainCap * 1.15
            && ev.intentOK(m, cExp: s.confidence.cExp, cWB: s.confidence.cWB)
    }

    /// Step-7 validation with fallback to the smoothed baseline, then identity (G.8); exposure-slope reset.
    private func validate(_ solved: inout [Solved], shotID: Int, userLook: LoadedLUT?, diagnostics: inout [Diagnostic]) throws {
        let times = solved.map(\.time)
        let smoothedBase = TemporalSmoother.smooth(times: times, grades: solved.map(\.baseline), bases: solved.map(\.baseline),
                                                   confidences: solved.map(\.confidence))
        for i in solved.indices where !passes(solved[i], solved[i].final) {
            if passes(solved[i], smoothedBase[i]) {
                solved[i].final = smoothedBase[i]
                diagnostics.append(.make("fallbackToBaseline", shotID: shotID, time: solved[i].time, "refined grade failed validation"))
            } else {
                try requireIdentity(solved[i], shotID: shotID, userLook: userLook)
                solved[i].final = .identity
                diagnostics.append(.make("fallbackToIdentity", shotID: shotID, time: solved[i].time, "baseline failed validation"))
            }
        }
        let slopeBad = zip(solved.indices, solved.indices.dropFirst()).contains { a, b in
            abs(Double(solved[b].final.exposure - solved[a].final.exposure)) / max(solved[b].time - solved[a].time, 1e-6) > 0.6
        }
        if slopeBad {
            diagnostics.append(.make("fallbackToIdentity", shotID: shotID, "exposure slope exceeded 0.6 EV/s; shot reset to identity"))
            for i in solved.indices {
                try requireIdentity(solved[i], shotID: shotID, userLook: userLook)
                solved[i].final = .identity
            }
        }
    }

    /// Identity is not assumed safe: if it fails, the user look is responsible (G.8) → `.validationFailed`.
    private func requireIdentity(_ s: Solved, shotID: Int, userLook: LoadedLUT?) throws {
        guard !passes(s, .identity) else { return }
        let m = s.evaluator.measure(.identity)
        let look = userLook.map { " with user look \($0.descriptor.id.uuidString.lowercased())" } ?? ""
        throw AutoColorError.validationFailed("shot \(shotID) @ \(s.time)s fails at identity\(look): clip \(m.clipFraction) vs \(s.evaluator.identity.clipFraction), noise gain \(m.noiseGain)")
    }

    // MARK: Residual LUT (E.4 / G.7)

    private func synthesizeResidual(_ solved: inout [Solved], shotID: Int, keyframes: [GradeKeyframe], scene: AnalyzedScene, referenceSHA: String,
                                    interpretation: ReferenceInterpretation, referenceProxy: [SIMD3<Float>], shared: Shared,
                                    diagnostics: inout [Diagnostic]) throws -> ResidualCandidate? {
        let size = (shared.config.strategy.deviceBudget ?? DeviceBudget.detect()).defaultLUTSize
        // Equal keyframe weighting: 4096 evenly spaced samples of the post-primary (and user look) graded proxies.
        let graded = solved.map { s -> [SIMD3<Double>] in
            let pipe = CPURenderPipeline(parameters: s.final, output: shared.output, userLook: shared.context.userLook)
            return s.proxy.map { pipe.gradedLinear(SIMD3<Double>($0)) }
        }
        let source = StratifiedSampler.select(graded, count: 4096)
        let result = try SlicedOTLUTSynthesizer().synthesize(source: source, reference: referenceProxy.map { SIMD3<Double>($0) }, lutSize: size)
        diagnostics += result.diagnostics.map { d in var x = d; x.shotID = shotID; return x }
        guard let lut = result.lut else { return nil }
        // Revalidate every keyframe with the residual; any failure removes the whole shot residual (G.8).
        for s in solved where !passes(s, s.final, evaluator: s.evaluator.with(residual: lut)) {
            diagnostics.append(.make("residualLUTRemoved", shotID: shotID, time: s.time, "residual LUT failed validation"))
            return nil
        }
        let fp = try ResidualFingerprint.compute(sourceSHA256: scene.sourceSHA256, shotID: shotID, keyframes: keyframes,
                                                 inputProfile: scene.inputProfile, inputNormalization: scene.inputNormalization,
                                                 userLookLUT: shared.config.userLookLUT, referenceSHA256: referenceSHA,
                                                 referenceInterpretation: interpretation, lutSize: size)
        let desc = SlicedOTLUTSynthesizer.descriptor(fingerprint: fp, size: size)
        let titled = try LUT3D(size: lut.size, domainMin: lut.domainMin, domainMax: lut.domainMax, table: lut.table,
                               title: "AutoColorKit \(desc.id.uuidString.lowercased())")
        for k in solved.indices { solved[k].evaluator = solved[k].evaluator.with(residual: lut) }
        return ResidualCandidate(shotID: shotID, loaded: try LoadedLUT(descriptor: desc, lut: titled), fingerprint: fp,
                                 provenance: ResidualProvenance(referenceSHA256: referenceSHA, lutSize: size))
    }

    // MARK: Advisor (E.3)

    private func initialAdvice(shotID: Int, stats: [KeyframeStatistics], proxies: [[SIMD3<Float>]], priors: [SceneSemanticPriors],
                               advisor: any ColorAdvisorProvider, shared: Shared, diagnostics: inout [Diagnostic]) async throws -> AdvisorResponse? {
        let mid = (stats.count - 1) / 2
        let ev = KeyframeEvaluator(stats: stats[mid], proxy: proxies[mid], output: shared.output, userLook: shared.context.userLook)
        var scratch = [Diagnostic]()
        let base = AnalyticalBaselineStrategy().solve(ev, confidence: AnalyticalBaselineStrategy.confidence(stats: stats[mid], priors: priors[mid],
                                                                                                            domain: ExposureDomain(output: shared.output)),
                                                      diagnostics: &scratch)
        var sheet: String?
        if advisor.capabilities.supportsImages {
            let frames = proxies.map { AdvisorFrame(pixels: $0, width: 256, height: 144, grade: base) }
            sheet = try? AdvisorImageRenderer().contactSheet(frames: frames).base64EncodedString()
        }
        let request = AdvisorRequest(requestKind: "initial", shotId: shotID,
                                     telemetry: AdvisorIntegration.telemetry(from: stats[mid], priors: priors[mid]), baselineGrade: base,
                                     contactSheetJPEG: sheet)
        return try await ask(advisor, request, shotID: shotID, diagnostics: &diagnostics)
    }

    private func ask(_ advisor: any ColorAdvisorProvider, _ request: AdvisorRequest, shotID: Int,
                     diagnostics: inout [Diagnostic]) async throws -> AdvisorResponse? {
        do {
            let r = try await advisor.advise(request)
            try r.validate()
            return r
        } catch AutoColorError.cancelled {
            throw AutoColorError.cancelled
        } catch is CancellationError {
            throw AutoColorError.cancelled
        } catch AutoColorError.validationFailed(let m) where m.contains("response") || m.contains("range") || m.contains("rationale")
            || m.contains("schemaVersion") || m.contains("unknown") {
            diagnostics.append(.make("advisorInvalidResponse", shotID: shotID, "advisor response rejected"))
            return nil
        } catch {
            diagnostics.append(.make("advisorUnavailable", shotID: shotID, "advisor unavailable; offline result used"))
            return nil
        }
    }

    /// Optional critique pass (max one per shot) when the mean final loss exceeds 0.5.
    private func critique(_ solved: inout [Solved], shotID: Int, advisor: any ColorAdvisorProvider, shared: Shared,
                          diagnostics: inout [Diagnostic]) async throws -> AdvisorResponse? {
        let losses = solved.indices.map { k -> Double in
            let prev = k > 0 ? solved[k - 1].final : nil
            return shared.refiner.loss(solved[k].evaluator, solved[k].final, base: solved[k].baseline, previous: prev,
                                       dt: k > 0 ? solved[k].time - solved[k - 1].time : 0, c: solved[k].confidence).total
        }
        let mean = losses.reduce(0, +) / Double(max(losses.count, 1))
        guard AdvisorIntegration.critiqueNeeded(meanLoss: mean) else { return nil }
        let mid = (solved.count - 1) / 2
        let s = solved[mid]
        var sheet: String?
        if advisor.capabilities.supportsImages {
            sheet = try? AdvisorImageRenderer().critiqueSheet(before: AdvisorFrame(pixels: s.proxy, width: 256, height: 144, grade: .identity),
                                                              after: AdvisorFrame(pixels: s.proxy, width: 256, height: 144, grade: s.final))
                .base64EncodedString()
        }
        let request = AdvisorRequest(requestKind: "critique", shotId: shotID,
                                     telemetry: AdvisorIntegration.telemetry(from: s.evaluator.stats, priors: s.confidence.priors),
                                     baselineGrade: s.final, contactSheetJPEG: sheet)
        guard let r = try await ask(advisor, request, shotID: shotID, diagnostics: &diagnostics) else { return nil }
        for k in solved.indices {
            solved[k].start = AdvisorIntegration.apply(deltas: AdvisorIntegration.clampedDeltas(r.suggestedDeltas, confidence: solved[k].confidence),
                                                       to: solved[k].final)
        }
        _ = refineAndSmooth(&solved, shared: shared)
        try validate(&solved, shotID: shotID, userLook: shared.context.userLook, diagnostics: &diagnostics)
        return r
    }
}
