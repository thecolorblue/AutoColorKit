@testable import AutoColorAnalysis
@testable import AutoColorCore
@testable import AutoColorStrategies
import AutoColorTestSupport
import Foundation
import simd
import Testing

/// Builds a keyframe evaluator from a linear-DWG 320×180 image.
func evaluator(_ img: [SIMD3<Float>], output: OutputTransform, priors: SceneSemanticPriors? = nil) -> KeyframeEvaluator {
    let proxy = Fixtures.proxy(from: img, width: 320, height: 180)
    var s = StatisticsCalculator.compute(shotID: 0, timestamp: MediaTimestamp(value: 12, timescale: 24), proxy: proxy,
                                         full: img.map { SIMD4<Float>($0, 1) }, width: 320, height: 180, output: output)
    if let priors { s.priors = priors }
    return KeyframeEvaluator(stats: s, proxy: proxy, output: output)
}

let fullEvidence = SceneSemanticPriors(exposureEvidenceConfidence: 1, illuminantEvidenceConfidence: 1)

@Suite("G.6 coordinate descent")
struct CoordinateDescentTests {
    @Test("H.4 one-coordinate quadratic golden: +0.25, +0.5, retain, seven evaluations")
    func golden() {
        let cd = CoordinateDescent(steps: [0.25], lower: [-1], upper: [1], budget: 80)
        let r = cd.minimize(start: [0]) { pow($0[0] - 0.5, 2) }
        #expect(r.point == [0.5])
        #expect(r.evaluations == 7)
        #expect(r.acceptedLosses.count == 2)
    }

    @Test("Budget is respected and pairs are never split; fixed sweeps run without early stop")
    func budget() {
        let cd = CoordinateDescent(steps: [0.1, 0.1], lower: [-1, -1], upper: [1, 1], budget: 8)
        let r = cd.minimize(start: [0, 0]) { pow($0[0] - 0.9, 2) + pow($0[1] + 0.9, 2) }
        #expect(r.evaluations <= 8 && (r.evaluations - 1) % 2 == 0)
        var fixed = CoordinateDescent(steps: [0.25], lower: [-1], upper: [1], budget: 1)
        fixed.fixedSweeps = 20
        #expect(fixed.minimize(start: [0]) { abs($0[0] - 0.3) }.evaluations == 41)
        let nan = CoordinateDescent(steps: [0.25], lower: [-1], upper: [1], budget: 20).minimize(start: [0]) { $0[0] > 0 ? .nan : 1 - $0[0] }
        #expect(nan.point[0] <= 0)
    }
}

@Suite("Strategy 1 analytical baseline")
struct BaselineTests {
    let output = try! OutputTransform(OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 100, toneMappingMode: .bypass))

    @Test("Missing evidence yields exact identity (H.4)")
    func identity() {
        let ev = evaluator(Fixtures.chart().map { $0 * 0.25 }, output: output, priors: SceneSemanticPriors())
        var d = [Diagnostic]()
        let c = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: SceneSemanticPriors())
        #expect(AnalyticalBaselineStrategy().solve(ev, confidence: c, diagnostics: &d) == .identity)
    }

    @Test("Tier classification precedence")
    func tiers() {
        let ev = evaluator(Fixtures.chart().map { $0 * 0.25 }, output: output)
        let c1 = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: fullEvidence)
        #expect(c1.tier == 1 && c1.target == 0.33)
        let night = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: SceneSemanticPriors(darknessIntent: 0.85))
        #expect(night.tier == 3)
        let bright = evaluator(Fixtures.chart().map { $0 * Float(pow(2, 1.5)) }, output: output)
        #expect(AnalyticalBaselineStrategy.confidence(stats: bright.stats, priors: fullEvidence).tier == 0)
    }

    @Test("WB Gauss-Newton recovers a known source white")
    func whiteBalance() throws {
        let inv = WhiteBalance.matrix(temperature: 0.5, tint: 0.1).inverse
        let e = inv * SIMD3<Double>(1, 1, 1)
        let r = try #require(AnalyticalBaselineStrategy.solveWhiteBalance(illuminant: e))
        #expect(abs(r.0 - 0.5) < 0.02 && abs(r.1 - 0.1) < 0.02, "\(r)")
        // With E.1's mean normalization the exact fit is biased but keeps the correct sign.
        let n = try #require(AnalyticalBaselineStrategy.solveWhiteBalance(illuminant: e / (e.sum() / 3)))
        #expect(n.0 > 0, "\(n)")
    }

    @Test("Underexposed chart: baseline brightens within constraints")
    func exposure() {
        let ev = evaluator(Fixtures.chart().map { $0 * 0.25 }, output: output, priors: fullEvidence)
        let c = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: fullEvidence)
        var d = [Diagnostic]()
        let p = AnalyticalBaselineStrategy().solve(ev, confidence: c, diagnostics: &d)
        #expect(p.exposure > 0)
        #expect(AnalyticalBaselineStrategy().passes(ev, p, c))
    }
}

@Suite("Exposure domain for HDR→SDR delivery")
struct ExposureDomainTests {
    let sdr = try! OutputTransform(OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 100, toneMappingMode: .bypass))
    let hdrToSDR = try! OutputTransform(.recommended(input: .rec2020HLG, output: .rec709SDR))

    @Test("Domain follows the output tone mapping and round-trips")
    func roundTrip() {
        #expect(ExposureDomain(output: sdr) == .scene)
        #expect(ExposureDomain(output: hdrToSDR) == .hdrToSDR)
        for di in [0.1, 0.25, 0.38, 0.5, 0.6] {
            #expect(ExposureDomain.scene.displayDI(fromScene: di) == di)
            #expect(abs(ExposureDomain.hdrToSDR.sceneDI(fromDisplay: ExposureDomain.hdrToSDR.displayDI(fromScene: di)) - di) < 1e-9)
        }
        // The tier-0 target (0.38 DI display) corresponds to roughly reference white in an HLG scene.
        let sceneLin = Transfer.decodeDI(ExposureDomain.hdrToSDR.sceneDI(fromDisplay: 0.38))
        #expect(sceneLin > 0.9 && sceneLin < 1.3, "\(sceneLin)")
    }

    @Test("Well-exposed HLG daylight is not pulled down when delivered as SDR")
    func hlgDaylightNotDarkened() {
        // Chart median ≈ 0.18 → scale so the HLG scene median sits near reference white (daylight exposure).
        let img = Fixtures.chart().map { $0 * 4 }
        let ev = evaluator(img, output: hdrToSDR, priors: fullEvidence)
        let scene = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: fullEvidence)
        let display = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: fullEvidence, domain: .hdrToSDR)
        var d = [Diagnostic]()
        let pScene = AnalyticalBaselineStrategy().solve(ev, confidence: scene, diagnostics: &d)
        let pDisplay = AnalyticalBaselineStrategy().solve(ev, confidence: display, diagnostics: &d)
        // Judged in scene DI the clip reads as overexposed; judged as displayed it needs at most a small trim.
        #expect(pScene.exposure < -0.3, "scene-domain exposure \(pScene.exposure)")
        #expect(abs(pDisplay.exposure) < 0.25, "display-domain exposure \(pDisplay.exposure)")
    }

    @Test("Underexposed HLG still brightens")
    func hlgUnderexposed() {
        let ev = evaluator(Fixtures.chart().map { $0 * 0.5 }, output: hdrToSDR, priors: fullEvidence)
        let c = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: fullEvidence, domain: .hdrToSDR)
        var d = [Diagnostic]()
        #expect(AnalyticalBaselineStrategy().solve(ev, confidence: c, diagnostics: &d).exposure > 0)
    }
}

@Suite("Strategy 2 refinement and E.5 smoothing")
struct RefinementTests {
    let output = try! OutputTransform(OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 100, toneMappingMode: .bypass))

    @Test("F.2 fixture 1: -2 EV chart reaches the Tier-1 target within ±0.026 DI")
    func exposureGate() {
        let ev = evaluator(Fixtures.chart().map { $0 * 0.25 }, output: output, priors: fullEvidence)
        let c = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: fullEvidence)
        var d = [Diagnostic]()
        let base = AnalyticalBaselineStrategy().solve(ev, confidence: c, diagnostics: &d)
        let (p, evals, _) = IterativeRefinementStrategy().refine(ev, base: base, previous: nil, dt: 0, c: c)
        #expect(evals <= IterativeRefinementStrategy.defaultBudget)
        let m = ev.measure(p)
        #expect(abs(m.p50DI - 0.33) <= 0.026, "p50 \(m.p50DI)")
    }

    @Test("F.2 fixture 1: 10000 K white is neutralized by at least half")
    func wbGate() {
        let inv = WhiteBalance.matrix(temperature: 1, tint: 0).inverse
        let img = Fixtures.chart().map { (inv * (SIMD3<Double>($0) * 0.5)).float }
        let ev = evaluator(img, output: output, priors: fullEvidence)
        let c = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: fullEvidence)
        var d = [Diagnostic]()
        let base = AnalyticalBaselineStrategy().solve(ev, confidence: c, diagnostics: &d)
        let (p, _, _) = IterativeRefinementStrategy().refine(ev, base: base, previous: nil, dt: 0, c: c)
        func metric(_ g: GradeParameters) -> Double {
            let grade = PrimaryGrade(g)
            let px = img.enumerated().filter { $0.offset / 320 < 36 || $0.offset / 320 >= 144 }.map { SIMD3<Double>($0.element) }
            return px.reduce(0) { acc, v in
                let lab = Oklab.fromDWG(PrimaryGrade.decodeDI(grade.applyToDI(v)))
                return acc + (lab.y * lab.y + lab.z * lab.z).squareRoot() / max(lab.x, 1e-6)
            } / Double(px.count)
        }
        #expect(metric(p) <= 0.5 * metric(.identity), "\(metric(p)) vs \(metric(.identity))")
    }

    @Test("Low-confidence intent fixtures stay within E.2 low limits")
    func intent() {
        let priors = SceneSemanticPriors(darknessIntent: 0.85, coloredLightIntent: 0.85, exposureEvidenceConfidence: 0.1, illuminantEvidenceConfidence: 0.1)
        let night = (0..<(320 * 180)).map { i -> SIMD3<Float> in
            let u = (Double(i % 320) + 0.5) / 320
            return SIMD3(repeating: Float(Transfer.decodeDI(0.08 + 0.01 * u)))
        }
        let blue = SIMD3<Float>(Oklab.toDWG(SIMD3(0.45, 0.14 * cos(270 * .pi / 180), 0.14 * sin(270 * .pi / 180))).float)
        for img in [night, [SIMD3<Float>](repeating: blue, count: 320 * 180)] {
            let ev = evaluator(img, output: output, priors: priors)
            let c = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: priors)
            var d = [Diagnostic]()
            let base = AnalyticalBaselineStrategy().solve(ev, confidence: c, diagnostics: &d)
            let (p, _, _) = IterativeRefinementStrategy().refine(ev, base: base, previous: nil, dt: 0, c: c)
            let m = ev.measure(p)
            #expect(abs(m.renderedMeanDI - ev.identity.renderedMeanDI) <= 0.06)
            #expect(simd_length(m.displayAB - ev.identity.displayAB) <= 0.015)
        }
    }

    @Test("F.1 evaluation-order stability (forward vs reversed)")
    func orderStability() {
        let ev = evaluator(Fixtures.chart().map { $0 * 0.25 }, output: output, priors: fullEvidence)
        let c = AnalyticalBaselineStrategy.confidence(stats: ev.stats, priors: fullEvidence)
        var d = [Diagnostic]()
        let base = AnalyticalBaselineStrategy().solve(ev, confidence: c, diagnostics: &d)
        let fwd = IterativeRefinementStrategy()
        let rev = IterativeRefinementStrategy(order: OptimizationCoordinate.standard.reversed())
        let l1 = fwd.refine(ev, base: base, previous: nil, dt: 0, c: c).loss
        let l2 = rev.refine(ev, base: base, previous: nil, dt: 0, c: c).loss
        // Plain G.6 stops at 0.0191 (forward) vs 0.0209 (reversed), 9.6% apart, because the steps are halved and the descent
        // stops before trying them. With restarts and the 200-evaluation default, both orders reach the same minimum
        // (SD-2, README decision 25).
        #expect(l1.isFinite && l2.isFinite)
        #expect(abs(l1 - l2) / max(l1, 1e-4) <= 0.05, "\(l1) vs \(l2)")
    }

    @Test("Smoothing is Jacobi, within shot, and reprojected to trust bounds")
    func smoothing() {
        func g(_ e: Float) -> GradeParameters { var p = GradeParameters.identity; p.exposure = e; return p }
        let conf = KeyframeConfidence(priors: fullEvidence, cExp: 0.1, cWB: 0.1, confWB: 1, tier: 0, target: 0.38, maxExpBoost: 1.5,
                                      maxShadows: 0.35, noiseGate: 1)
        let out = TemporalSmoother.smooth(times: [0, 1, 2], grades: [g(0), g(1), g(0)], bases: [g(0), g(0), g(0)],
                                          confidences: [conf, conf, conf])
        #expect(out.allSatisfy { abs($0.exposure) <= 0.1 + 1e-6 })
        #expect(TemporalSmoother.smooth(times: [0], grades: [g(1)], bases: [g(0)], confidences: [conf]) == [g(1)])
    }
}

@Suite("Hybrid strategy and advisor types")
struct HybridTests {
    @Test("Advisor response validation")
    func advisor() throws {
        let ok = AdvisorResponse(schemaVersion: 1, sceneType: "day", darknessIntent: 0, coloredLightIntent: 0, highKeyIntent: 0,
                                 exposureEvidenceConfidence: 0.5, illuminantEvidenceConfidence: 0.5, confidence: 0.5,
                                 suggestedDeltas: AdvisorDeltas(), rationale: "")
        try ok.validate()
        var bad = ok
        bad.confidence = 2
        #expect(throws: AutoColorError.self) { try bad.validate() }
        #expect(AdvisorCapabilities(supportsImages: true).supportsImages)
    }

    @Test("Hybrid solve produces a valid timeline from an analyzed scene")
    func hybrid() async throws {
        let output = OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 100, toneMappingMode: .bypass)
        let ot = try OutputTransform(output)
        let img = Fixtures.chart().map { $0 * 0.25 }
        let proxy = Fixtures.proxy(from: img, width: 320, height: 180)
        let ps = ProxyStore(maxInRAM: 4)
        let rs = AnalysisRecordStore()
        for (i, t) in [24, 72].enumerated() {
            let s = StatisticsCalculator.compute(shotID: 0, timestamp: MediaTimestamp(value: Int64(t), timescale: 24), proxy: proxy,
                                                 full: img.map { SIMD4<Float>($0, 1) }, width: 320, height: 180, output: ot)
            let ref = try await ps.store(pixels: proxy.flatMap { [Float16($0.x), Float16($0.y), Float16($0.z), 1] },
                                         timestamp: s.timestamp, shotID: 0)
            try await rs.append(s, proxy: ref)
            _ = i
        }
        let scene = AnalyzedScene(assetURL: nil, sourceSHA256: String(repeating: "c", count: 64),
                                  shots: [ShotRange(id: 0, startSeconds: 0, endSeconds: 4), ShotRange(id: 1, startSeconds: 4, endSeconds: 5)],
                                  boundaries: [ShotBoundary(kind: .hardCut, startSeconds: 4, endSeconds: 4, outgoingShotID: 0, incomingShotID: 1)],
                                  recordStore: rs, proxyStore: ps, inputProfile: .dwgLinear, inputNormalization: InputNormalization(),
                                  durationSeconds: 5, flashRanges: [], diagnostics: [])
        var config = ColorPipelineConfiguration(output: output)
        config.strategy.priorOverrides = [0: fullEvidence]
        let r = try await HybridColorStrategy(selection: .refined).solve(scene: scene, config: config, reference: nil)
        #expect(r.timeline.keyframes.count == 3)
        #expect(r.timeline.keyframes[0].parameters.exposure > 0)
        #expect(r.timeline.keyframes[2].parameters == .identity)
        #expect(r.diagnostics.contains { $0.code == "noUsableAnalysisFrames" })
        #expect(try r.timeline.evaluate(at: 4.5) == .identity, "no grade bleeds across the cut")
        let analytical = try await HybridColorStrategy(selection: .analytical).solve(scene: scene, config: config, reference: nil)
        #expect(analytical.evaluationsByShot[0] == 0)
        await #expect(throws: AutoColorError.self) { try await HybridColorStrategy(selection: .refined).solve(scene: scene, config: config, reference: scene) }
        try await ps.close()
    }
}
