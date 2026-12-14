@preconcurrency import AVFoundation
import AutoColorAnalysis
import AutoColorCore
import AutoColorKit
@testable import AutoColorRender
import AutoColorStrategies
import AutoColorTestSupport
import CoreVideo
import Foundation
import Metal
import simd
import Testing

/// Reads every frame of an asset through a video composition as RGBA half.
func readComposited(_ asset: AVAsset, composition: AVVideoComposition?,
                     sourceFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) async throws -> [CVPixelBuffer] {
    let reader = try AVAssetReader(asset: asset)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf]
    let out: AVAssetReaderOutput
    if let composition {
        let o = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: settings)
        o.videoComposition = composition
        out = o
    } else {
        out = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: sourceFormat,
                                                                         kCVPixelBufferMetalCompatibilityKey as String: true])
    }
    reader.add(out)
    reader.startReading()
    var frames = [CVPixelBuffer]()
    while let sb = out.copyNextSampleBuffer() {
        if let pb = CMSampleBufferGetImageBuffer(sb) { frames.append(pb) }
    }
    if reader.status == .failed { throw reader.error ?? AutoColorError.validationFailed("reader failed") }
    return frames
}

@Suite("B.5 playback compositor", .serialized)
struct CompositionTests {
    @Test("makeVideoComposition renders the export path (F.1 ≤ 1e-4) and validates like export")
    func playbackMatchesExportPath() async throws {
        let dir = Fixtures.temporaryURL("comp")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src.mov")
        try await Fixtures.writeSDRVideo(to: src, frames: 12) { i, x, y in
            SIMD3(0.2 + Float(x) / 128 * 0.4, 0.15 + Float(y) / 72 * 0.3, 0.1 + Float(i) * 0.01)
        }
        let root = dir.appendingPathComponent("assets")
        let pipeline = AutoColorPipeline(lutAssetRoot: root)
        let lookRef = try LUTAssetStore(root: root).save(try CinematicLook.tealOrange.makeLUT(size: 17))
        var config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR), userLookLUT: lookRef)
        config.strategy.priorOverrides = [0: SceneSemanticPriors(exposureEvidenceConfidence: 0.8, illuminantEvidenceConfidence: 0.8)]
        let (scene, timeline, _) = try await pipeline.analyze(assetURL: src, config: config, strategy: .analytical)
        try await scene.proxyStore.close()
        try await scene.recordStore.close()
        let asset = AVURLAsset(url: src)
        let composition = try await pipeline.makeVideoComposition(asset: asset, timeline: timeline, config: config)
        let played = try await readComposited(asset, composition: composition)
        #expect(played.count == 12)

        // Reference: the exporter's render call on the decoded source frames.
        // The compositor receives whichever of its accepted source formats AVFoundation chooses on this platform; the export
        // path renders the same frame through the same kernels. Compare against references decoded in each accepted format
        // and require one of them to match (same source frame → same output).
        let processor = try MetalColorProcessor()
        let look = try LUTAssetStore(root: root).load(lookRef)
        let staticConfig = try GPUStaticConfiguration(inputProfile: timeline.provenance.inputProfile, normalization: config.inputNormalization,
                                                      output: config.output, siting: timeline.provenance.inputChromaSiting ?? .left)
        let plan = try PipelineRenderPlan(processor: processor, timeline: timeline, staticConfig: staticConfig, userLook: look, residuals: [:],
                                          firstPTSSeconds: timeline.provenance.firstPTS.seconds)
        var worst: Float = .infinity
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_32BGRA,
                       kCVPixelFormatType_64RGBAHalf] {
            guard let sources = try? await readComposited(asset, composition: nil, sourceFormat: format), sources.count == played.count else { continue }
            var w: Float = 0
            for (i, (s, p)) in zip(sources, played).enumerated() {
                let width = CVPixelBufferGetWidth(s), height = CVPixelBufferGetHeight(s)
                let ref = Fixtures.pixelBuffer(width: width, height: height, format: kCVPixelFormatType_64RGBAHalf)
                try plan.render(source: s, destination: ref, at: Double(i) / 24)
                for y in stride(from: 0, to: height, by: 7) { for x in stride(from: 0, to: width, by: 9) {
                    w = max(w, simd_reduce_max(simd_abs(Fixtures.readHalf(ref, x: x, y: y) - Fixtures.readHalf(p, x: x, y: y))))
                } }
            }
            worst = min(worst, w)
        }
        #expect(worst <= 1e-4, "playback vs export render path max diff \(worst)")

        // Same validation as export.
        var tampered = timeline
        tampered.provenance.sourceSHA256 = String(repeating: "0", count: 64)
        await #expect(throws: AutoColorError.self) { try await pipeline.makeVideoComposition(asset: asset, timeline: tampered, config: config) }
        let composition2 = AVMutableComposition()
        await #expect(throws: AutoColorError.self) { try await pipeline.makeVideoComposition(asset: composition2, timeline: timeline, config: config) }
    }

    @Test("AVVideoComposition.grading applies host looks per frame and passes through on nil")
    func grading() async throws {
        let dir = Fixtures.temporaryURL("grading")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src.mov")
        try await Fixtures.writeSDRVideo(to: src, frames: 8) { _, _, _ in SIMD3(0.4, 0.4, 0.4) }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let library = try LookShaderLibrary(device: device)
        let look = Look(inputSpace: .rec709, outputSpace: .rec709, operations: [.matrix(Matrix3x4(matrix3x3: [0.5, 0, 0, 0, 1, 0, 0, 0, 1]))])
        let compiled = try LookCompiler.compile(look, library: library, options: LookCompileOptions(videoSurfaces: true))
        let asset = AVURLAsset(url: src)
        let composition = try await AVVideoComposition.grading(asset: asset, device: device) { t in t.seconds < 4.0 / 24 ? compiled : nil }
        let frames = try await readComposited(asset, composition: composition)
        #expect(frames.count == 8)
        let first = Fixtures.readHalf(frames[0], x: 10, y: 10), last = Fixtures.readHalf(frames[7], x: 10, y: 10)
        #expect(abs(first.x - 0.5 * first.y) < 0.02, "graded frame halves red: \(first)")
        #expect(abs(last.x - last.y) < 0.02, "pass-through frame unchanged: \(last)")
    }
}
