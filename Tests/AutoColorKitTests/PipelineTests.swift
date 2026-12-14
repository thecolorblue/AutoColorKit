@preconcurrency import AVFoundation
import AutoColorAnalysis
import AutoColorCore
import AutoColorKit
import AutoColorStrategies
import AutoColorTestSupport
import Foundation
import Testing

/// Public-surface client compilation and end-to-end facade behaviour (ordinary imports only, H.5).
@Suite("AutoColorPipeline facade", .serialized)
struct PipelineTests {
    @Test("Analyze → save/reload timeline → export → exportLUT with a cinematic look")
    func endToEnd() async throws {
        let dir = Fixtures.temporaryURL("e2e")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src.mov")
        try await Fixtures.writeSDRVideo(to: src, frames: 48) { _, x, y in
            SIMD3(0.15 + Float(x) / 128 * 0.3, 0.12 + Float(y) / 72 * 0.2, 0.1)
        }
        let root = dir.appendingPathComponent("assets")
        let pipeline = AutoColorPipeline(lutAssetRoot: root)
        let lookRef = try LUTAssetStore(root: root).save(try CinematicLook.tealOrange.makeLUT(size: 17))
        var config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR), userLookLUT: lookRef)
        config.strategy.priorOverrides = [0: SceneSemanticPriors(exposureEvidenceConfidence: 0.8, illuminantEvidenceConfidence: 0.8)]
        let (scene, timeline, diags) = try await pipeline.analyze(assetURL: src, config: config, strategy: .refined)
        #expect(scene.shots.count == 1)
        #expect(diags.sourceSHA256 == timeline.provenance.sourceSHA256)
        try await scene.proxyStore.close()
        try await scene.recordStore.close()

        let data = try CanonicalJSONEncoder().encode(timeline)
        let reloaded = try JSONDecoder().decode(GradeTimeline.self, from: data)
        let fresh = AutoColorPipeline(lutAssetRoot: root)
        let out = dir.appendingPathComponent("out.mov")
        let e = try await fresh.export(assetURL: src, outputURL: out, timeline: reloaded, config: config, codec: .hevcMain10)
        #expect(e.frameCount == 48)
        #expect(e.timelineSHA256.count == 64)

        let desc = LUTDescriptor(id: UUID(), size: 17, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero, domainMax: .one,
                                 shaper: .none, placement: .postPrimaryLook, outOfDomainBehavior: .clampWithDiagnostic, intensity: 1)
        let cube = dir.appendingPathComponent("look.cube"), manifest = dir.appendingPathComponent("look.json")
        try await fresh.exportLUT(timeline: reloaded, at: 1.0, config: config, descriptor: desc, outputCubeURL: cube, manifestURL: manifest)
        #expect(try CubeFile.parse(String(contentsOf: cube, encoding: .utf8)).size == 17)
        let m = try JSONDecoder().decode(LUTManifest.self, from: Data(contentsOf: manifest))
        #expect(m.cubeFile == "look.cube" && m.sha256.count == 64)

        var complete = desc
        complete.placement = .completeOutputTransform
        complete.inputProfile = .rec709SDR
        complete.outputProfile = .rec709SDR
        try await fresh.exportLUT(timeline: reloaded, at: 1.0, config: config, descriptor: complete, outputCubeURL: cube, manifestURL: manifest)

        // Invalidation: wrong source hash, normalization, container, and URL placement.
        var tampered = reloaded
        tampered.provenance.sourceSHA256 = String(repeating: "0", count: 64)
        await #expect(throws: AutoColorError.self) { try await fresh.export(assetURL: src, outputURL: out, timeline: tampered, config: config) }
        var cfg2 = config
        cfg2.inputNormalization.referenceWhiteNits = 100
        await #expect(throws: AutoColorError.self) { try await fresh.export(assetURL: src, outputURL: out, timeline: reloaded, config: cfg2) }
        await #expect(throws: AutoColorError.self) {
            try await fresh.export(assetURL: src, outputURL: dir.appendingPathComponent("x.mp4"), timeline: reloaded, config: config)
        }
        await #expect(throws: AutoColorError.self) {
            try await fresh.exportLUT(timeline: reloaded, at: 1.0, config: config, descriptor: desc, outputCubeURL: cube,
                                      manifestURL: dir.appendingPathComponent("sub/m.json"))
        }
    }

    @Test("Facade argument validation")
    func validation() async throws {
        let pipeline = AutoColorPipeline(lutAssetRoot: Fixtures.temporaryURL("root"))
        let config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR))
        let url = Fixtures.temporaryURL("missing.mov")
        await #expect(throws: AutoColorError.self) {
            _ = try await pipeline.analyze(assetURL: url, config: config, referenceInterpretation: ReferenceInterpretation())
        }
        await #expect(throws: AutoColorError.self) {
            _ = try await pipeline.analyze(assetURL: URL(string: "https://example.com/a.mov")!, config: config)
        }
        struct MockAdvisor: ColorAdvisorProvider {
            var capabilities: AdvisorCapabilities { AdvisorCapabilities(supportsImages: true) }
            func advise(_ request: AdvisorRequest) async throws -> AdvisorResponse { throw AutoColorError.cancelled }
        }
        await #expect(throws: AutoColorError.self) {
            _ = try await pipeline.analyze(assetURL: url, config: config, strategy: .refined, advisor: MockAdvisor())
        }
        let prov = TimelineProvenance(sourceSHA256: "a", durationSeconds: 2, inputProfile: .rec709SDR, inputNormalization: InputNormalization())
        var two = GradeTimeline.constant(.identity, provenance: prov)
        var p = GradeParameters.identity
        p.exposure = 1
        two.keyframes.append(GradeKeyframe(shotID: 0, timeSeconds: 1, parameters: p))
        let d = LUTDescriptor(id: UUID(), size: 17, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero, domainMax: .one,
                              shaper: .none, placement: .postPrimaryLook, outOfDomainBehavior: .clampWithDiagnostic, intensity: 1)
        let dir = Fixtures.temporaryURL("lut")
        await #expect(throws: AutoColorError.nonStaticTimelineForLUTExport) {
            try await pipeline.exportLUT(timeline: two, at: nil, config: config, descriptor: d, outputCubeURL: dir.appendingPathComponent("a.cube"),
                                         manifestURL: dir.appendingPathComponent("a.json"))
        }
    }
}
