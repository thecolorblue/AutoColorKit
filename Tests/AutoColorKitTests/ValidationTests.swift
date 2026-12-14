@preconcurrency import AVFoundation
import AutoColorAnalysis
import AutoColorCore
import AutoColorKit
import AutoColorStrategies
import AutoColorTestSupport
import Foundation
import Testing

@Suite("G.8 / H.2 export validation and reference residuals", .serialized)
struct ValidationTests {
    @Test("Export re-validates at full resolution: extreme edits fail, missing evidence is rejected")
    func fullResolution() async throws {
        let dir = Fixtures.temporaryURL("validate")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src.mov")
        try await Fixtures.writeSDRVideo(to: src, frames: 12) { _, x, y in SIMD3(0.2 + Float(x) / 128 * 0.5, 0.2 + Float(y) / 72 * 0.4, 0.3) }
        let pipeline = AutoColorPipeline(lutAssetRoot: dir.appendingPathComponent("assets"))
        let config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR))
        let (scene, timeline, _) = try await pipeline.analyze(assetURL: src, config: config, strategy: .refined)
        try await scene.proxyStore.close()
        try await scene.recordStore.close()
        #expect(timeline.provenance.evidence.count == timeline.keyframes.count)
        let out = dir.appendingPathComponent("ok.mov")
        let d = try await pipeline.export(assetURL: src, outputURL: out, timeline: timeline, config: config)
        #expect(d.events.contains { $0.code == "validationCoverage" && $0.message.contains("full-resolution") })
        var extreme = timeline
        extreme.keyframes = extreme.keyframes.map { var k = $0; k.parameters.exposure = 3.5; return k }
        await #expect(throws: AutoColorError.self) { try await pipeline.export(assetURL: src, outputURL: out, timeline: extreme, config: config) }
        var noEvidence = timeline
        noEvidence.provenance.evidence = []
        await #expect(throws: AutoColorError.self) { try await pipeline.export(assetURL: src, outputURL: out, timeline: noEvidence, config: config) }
    }

    @Test("Reference analysis attaches fingerprinted residual LUTs; editing primaries makes them stale")
    func referenceResiduals() async throws {
        let dir = Fixtures.temporaryURL("reference")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src.mov"), ref = dir.appendingPathComponent("ref.mov")
        try await Fixtures.writeSDRVideo(to: src, frames: 24) { _, x, y in
            SIMD3(0.25 + Float(x) / 128 * 0.4, 0.22 + Float(y) / 72 * 0.3, 0.12 + Float(x + y) / 200 * 0.2)
        }
        try await Fixtures.writeSDRVideo(to: ref, frames: 12) { _, x, y in
            SIMD3(0.2 + Float(x) / 128 * 0.35, 0.22 + Float(y) / 72 * 0.3, 0.2 + Float(x + y) / 200 * 0.3)
        }
        let pipeline = AutoColorPipeline(lutAssetRoot: dir.appendingPathComponent("assets"))
        var config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR))
        config.strategy.priorOverrides = [0: SceneSemanticPriors(exposureEvidenceConfidence: 0.8, illuminantEvidenceConfidence: 0.8)]
        config.strategy.deviceBudget = .forTier(.constrained)
        let (scene, timeline, diags) = try await pipeline.analyze(assetURL: src, config: config, strategy: .refined, referenceURL: ref)
        try await scene.proxyStore.close()
        try await scene.recordStore.close()
        #expect(timeline.provenance.referenceSHA256?.count == 64)
        let removed = diags.events.contains { $0.code == "residualLUTRemoved" || $0.code == "residualDomainFailure" }
        #expect(!timeline.shotResidualLUTMap.isEmpty || removed, "residual attached or its removal diagnosed")
        guard !timeline.shotResidualLUTMap.isEmpty else { return }
        let reloaded = try StrictJSONDecoding.decode(GradeTimeline.self, from: try CanonicalJSONEncoder().encode(timeline))
        let out = dir.appendingPathComponent("out.mov")
        _ = try await pipeline.export(assetURL: src, outputURL: out, timeline: reloaded, config: config)
        var edited = reloaded
        edited.keyframes[0].parameters.saturation += 0.05
        await #expect(throws: AutoColorError.staleResidualLUT) { try await pipeline.export(assetURL: src, outputURL: out, timeline: edited, config: config) }
    }
}
