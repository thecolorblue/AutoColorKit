@testable import AutoColorAnalysis
@testable import AutoColorCore
@testable import AutoColorStrategies
import AutoColorTestSupport
import Foundation
import simd
import Testing

/// Builds an analyzed scene from per-shot keyframe images (320×180 linear DWG).
func makeScene(_ shots: [[[SIMD3<Float>]]], output: OutputTransform, sha: String = String(repeating: "c", count: 64)) async throws -> AnalyzedScene {
    let ps = ProxyStore(maxInRAM: 16)
    let rs = AnalysisRecordStore()
    var ranges = [ShotRange]()
    var boundaries = [ShotBoundary]()
    for (id, frames) in shots.enumerated() {
        let start = Double(id) * 4
        ranges.append(ShotRange(id: id, startSeconds: start, endSeconds: start + 4))
        if id > 0 { boundaries.append(ShotBoundary(kind: .hardCut, startSeconds: start, endSeconds: start, outgoingShotID: id - 1, incomingShotID: id)) }
        for (k, img) in frames.enumerated() {
            let proxy = Fixtures.proxy(from: img, width: 320, height: 180)
            let ts = MediaTimestamp(value: Int64((start + 1 + Double(k)) * 24), timescale: 24)
            let s = StatisticsCalculator.compute(shotID: id, timestamp: ts, proxy: proxy, full: img.map { SIMD4<Float>($0, 1) },
                                                 width: 320, height: 180, output: output)
            let ref = try await ps.store(pixels: proxy.flatMap { [Float16($0.x), Float16($0.y), Float16($0.z), 1] }, timestamp: ts, shotID: id)
            try await rs.append(s, proxy: ref)
        }
    }
    return AnalyzedScene(assetURL: nil, sourceSHA256: sha, shots: ranges, boundaries: boundaries, recordStore: rs, proxyStore: ps,
                         inputProfile: .dwgLinear, inputNormalization: InputNormalization(), durationSeconds: Double(shots.count) * 4,
                         flashRanges: [], diagnostics: [])
}

/// Deterministic mock advisor.
struct MockAdvisor: ColorAdvisorProvider {
    enum Mode: Sendable { case respond(AdvisorResponse), fail, cancel }
    let mode: Mode
    let capabilities = AdvisorCapabilities(supportsImages: true)
    func advise(_ request: AdvisorRequest) async throws -> AdvisorResponse {
        try request.validate()
        switch mode {
        case .respond(let r): return r
        case .fail: throw AutoColorError.validationFailed("advisor transport failed (status 503)")
        case .cancel: throw CancellationError()
        }
    }
}

@Suite("Solver integration: reference, residual LUT, advisor, related shots", .serialized)
struct SolverIntegrationTests {
    static let output = OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 100, toneMappingMode: .bypass)
    static let evidence = SceneSemanticPriors(exposureEvidenceConfidence: 1, illuminantEvidenceConfidence: 1)

    static func oklabDistance(_ a: [SIMD3<Double>], _ b: [SIMD3<Double>]) -> Double {
        func moments(_ x: [SIMD3<Double>]) -> SIMD3<Double> { x.map(Oklab.fromDWG).reduce(.zero, +) / Double(x.count) }
        return simd_length(moments(a) - moments(b))
    }

    @Test("F.2 fixture 6: reference matching + Sliced-OT residual reduce the reference distance by ≥ 40%")
    func referenceMatching() async throws {
        let ot = try OutputTransform(Self.output)
        let chart = Fixtures.chart().map { $0 * 0.6 }
        let shifted = chart.map { $0 * SIMD3<Float>(1.12, 1.0, 0.86) }
        let source = try await makeScene([[shifted, shifted]], output: ot)
        let reference = try await makeScene([[chart]], output: ot, sha: String(repeating: "d", count: 64))
        var config = ColorPipelineConfiguration(output: Self.output)
        config.strategy.priorOverrides = [0: Self.evidence]
        config.strategy.deviceBudget = .forTier(.constrained)
        let r = try await HybridColorStrategy(selection: .refined).solve(scene: source, config: config, reference: reference, context: StrategyContext())
        #expect(r.timeline.provenance.referenceSHA256 == reference.sourceSHA256)
        #expect(r.timeline.provenance.evidence.count == 2)
        let src = Fixtures.proxy(from: shifted, width: 320, height: 180).map { SIMD3<Double>($0) }
        let ref = Fixtures.proxy(from: chart, width: 320, height: 180).map { SIMD3<Double>($0) }
        let grade = r.timeline.keyframes[0].parameters
        let residual = r.residuals.first?.loaded.lut
        let pipe = CPURenderPipeline(parameters: grade, output: ot, residualLeft: residual, residualRight: residual)
        let graded = src.map { pipe.gradedLinear($0) }
        let before = Self.oklabDistance(src, ref), after = Self.oklabDistance(graded, ref)
        #expect(after <= 0.6 * before, "reference distance \(before) → \(after)")
        if let c = r.residuals.first {
            #expect(c.loaded.descriptor.id == ResidualFingerprint.residualID(fingerprint: c.fingerprint))
            #expect(c.loaded.descriptor.outOfDomainBehavior == .preserveInput && c.provenance.lutSize == 17)
        }
        // Deterministic.
        let again = try await HybridColorStrategy(selection: .refined).solve(scene: source, config: config, reference: reference, context: StrategyContext())
        #expect(again.timeline.keyframes == r.timeline.keyframes)
        #expect(again.residuals.map(\.loaded.lut) == r.residuals.map(\.loaded.lut))
        // Multi-shot references are rejected.
        let multi = try await makeScene([[chart], [chart]], output: ot)
        await #expect(throws: AutoColorError.self) { try await HybridColorStrategy(selection: .refined).solve(scene: source, config: config, reference: multi, context: StrategyContext()) }
    }

    @Test("Advisor: priors blend, responses recorded, failures fall back offline, cancellation propagates")
    func advisor() async throws {
        let ot = try OutputTransform(Self.output)
        let scene = try await makeScene([[Fixtures.chart().map { $0 * 0.3 }]], output: ot)
        var config = ColorPipelineConfiguration(output: Self.output)
        config.strategy.priorOverrides = [0: Self.evidence]
        let dark = AdvisorResponse(sceneType: "night", darknessIntent: 1, coloredLightIntent: 0, highKeyIntent: 0, exposureEvidenceConfidence: 1,
                                   illuminantEvidenceConfidence: 1, confidence: 1, suggestedDeltas: AdvisorDeltas(exposure: 0.05), rationale: "dark scene")
        let plain = try await HybridColorStrategy(selection: .hybrid).solve(scene: scene, config: config, reference: nil, context: StrategyContext())
        let advised = try await HybridColorStrategy(selection: .hybrid).solve(scene: scene, config: config, reference: nil,
                                                                              context: StrategyContext(advisor: MockAdvisor(mode: .respond(dark))))
        #expect(advised.advisorResponses == [dark])
        #expect(advised.timeline.provenance.evidence[0].priors.darknessIntent == 1)
        #expect(advised.timeline.keyframes[0].parameters.exposure < plain.timeline.keyframes[0].parameters.exposure,
                "darkness intent suppresses brightening")
        let failing = try await HybridColorStrategy(selection: .hybrid).solve(scene: scene, config: config, reference: nil,
                                                                              context: StrategyContext(advisor: MockAdvisor(mode: .fail)))
        #expect(failing.diagnostics.contains { $0.code == "advisorUnavailable" })
        #expect(failing.timeline.keyframes == plain.timeline.keyframes, "offline fallback is deterministic")
        let invalid = AdvisorResponse(schemaVersion: 2, sceneType: "x", darknessIntent: 0, coloredLightIntent: 0, highKeyIntent: 0,
                                      exposureEvidenceConfidence: 0, illuminantEvidenceConfidence: 0, confidence: 0)
        let rejected = try await HybridColorStrategy(selection: .hybrid).solve(scene: scene, config: config, reference: nil,
                                                                               context: StrategyContext(advisor: MockAdvisor(mode: .respond(invalid))))
        #expect(rejected.diagnostics.contains { $0.code == "advisorInvalidResponse" })
        await #expect(throws: AutoColorError.cancelled) {
            try await HybridColorStrategy(selection: .hybrid).solve(scene: scene, config: config, reference: nil,
                                                                    context: StrategyContext(advisor: MockAdvisor(mode: .cancel)))
        }
        await #expect(throws: AutoColorError.self) {
            try await HybridColorStrategy(selection: .refined).solve(scene: scene, config: config, reference: nil,
                                                                     context: StrategyContext(advisor: MockAdvisor(mode: .fail)))
        }
    }

    @Test("Related-shot matching pulls grouped shots toward their group median")
    func relatedShots() async throws {
        let ot = try OutputTransform(Self.output)
        let a = Fixtures.chart().map { $0 * 0.35 }, b = Fixtures.chart().map { $0 * 0.6 * SIMD3<Float>(1.05, 1, 0.95) }
        let scene = try await makeScene([[a], [b]], output: ot)
        var config = ColorPipelineConfiguration(output: Self.output)
        config.strategy.priorOverrides = [0: Self.evidence, 1: Self.evidence]
        let free = try await HybridColorStrategy(selection: .refined).solve(scene: scene, config: config, reference: nil, context: StrategyContext())
        config.strategy.shotGroups = [[0, 1]]
        let grouped = try await HybridColorStrategy(selection: .refined).solve(scene: scene, config: config, reference: nil, context: StrategyContext())
        let statsA = try await scene.recordStore.allStatistics(shotID: 0)[0], statsB = try await scene.recordStore.allStatistics(shotID: 1)[0]
        let evA = KeyframeEvaluator(stats: statsA, proxy: Fixtures.proxy(from: a, width: 320, height: 180), output: ot)
        let evB = KeyframeEvaluator(stats: statsB, proxy: Fixtures.proxy(from: b, width: 320, height: 180), output: ot)
        // G.6 group objective: mean output DI over the source midtone mask.
        func meanDI(_ img: [SIMD3<Float>], _ p: GradeParameters) -> Double { (img == a ? evA : evB).measure(p).renderedMeanDI }
        #expect(!grouped.diagnostics.contains { $0.code.hasPrefix("fallback") }, "\(grouped.diagnostics.map(\.code))")
        let gapFree = abs(meanDI(a, free.timeline.keyframes[0].parameters) - meanDI(b, free.timeline.keyframes[1].parameters))
        let gapGrouped = abs(meanDI(a, grouped.timeline.keyframes[0].parameters) - meanDI(b, grouped.timeline.keyframes[1].parameters))
        // G.6 group objective: distance of each shot's output DI and display chroma to the group median (mean of two),
        // ((ΔDI / 0.25)² + |Δab|² / 0.04²). Matching must not make it worse than solving the shots independently.
        func groupObjective(_ r: StrategyResult) -> Double {
            let ma = evA.measure(r.timeline.keyframes[0].parameters), mb = evB.measure(r.timeline.keyframes[1].parameters)
            let di = (ma.renderedMeanDI + mb.renderedMeanDI) / 2, ab = (ma.displayAB + mb.displayAB) / 2
            return [ma, mb].reduce(0) { $0 + pow(($1.renderedMeanDI - di) / 0.25, 2) + simd_length_squared($1.displayAB - ab) / (0.04 * 0.04) }
        }
        #expect(groupObjective(grouped) <= groupObjective(free) + 1e-9, "grouped \(groupObjective(grouped)) vs free \(groupObjective(free))")
        #expect(gapGrouped <= 0.06, "grouped shots stay within the F.2 exposure tolerance")
        config.strategy.shotGroups = [[0, 5]]
        await #expect(throws: AutoColorError.self) { try await HybridColorStrategy(selection: .refined).solve(scene: scene, config: config, reference: nil, context: StrategyContext()) }
    }

    @Test("Skin loss: zero inside the skin band, positive outside, zero for neutral chroma")
    func skinError() {
        #expect(KeyframeEvaluator.skinError(SIMD3(0.6, 0.06, 0.06)) == 0)
        #expect(KeyframeEvaluator.skinError(SIMD3(0.6, -0.06, 0.06)) > 0)
        #expect(KeyframeEvaluator.skinError(SIMD3(0.6, 0, 0)) > 0, "zero chroma: no hue loss but chroma below 0.03")
        let pure = KeyframeEvaluator.skinError(SIMD3(0.6, 0.0, 0.0))
        #expect(abs(pure - pow(0.03, 2) / pow(0.06, 2)) < 1e-12)
    }
}
