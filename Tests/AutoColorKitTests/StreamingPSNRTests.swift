@preconcurrency import AVFoundation
import AutoColorAnalysis
@testable import AutoColorCore
import AutoColorKit
@testable import AutoColorRender
import AutoColorStrategies
import AutoColorTestSupport
import Foundation
import simd
import Testing

/// Phase 1 streaming check: export → decode → compare with the CPU reference render of the decoded source (PSNR in
/// full-range encoded RGB). Values are printed as `PERF psnr …` and recorded in Docs/phase-1-report.md.
@Suite("P1 streaming PSNR", .serialized)
struct StreamingPSNRTests {
    func decode(_ url: URL, format: OSType) async throws -> [CVPixelBuffer] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
        reader.add(out)
        reader.startReading()
        var frames = [CVPixelBuffer]()
        while let sb = out.copyNextSampleBuffer() { if let pb = CMSampleBufferGetImageBuffer(sb) { frames.append(pb) } }
        return frames
    }

    @Test("SDR (HEVC Main10 Rec.709) and HDR (HEVC Main10 HLG) deliveries reproduce the CPU reference", arguments: [false, true])
    func psnr(hdr: Bool) async throws {
        let dir = Fixtures.temporaryURL("psnr")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src.mov")
        try await Fixtures.writeSDRVideo(to: src, width: 320, height: 180, frames: 24) { _, x, y in
            SIMD3(0.15 + 0.6 * Float(x) / 320, 0.15 + 0.6 * Float(y) / 180, 0.4)
        }
        let pipeline = AutoColorPipeline(lutAssetRoot: dir.appendingPathComponent("assets"))
        let outputProfile: ColorSpaceProfile = hdr ? .rec2020HLG : .rec709SDR
        var config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: outputProfile))
        config.strategy.enableVision = false
        let (scene, timeline, _) = try await pipeline.analyze(assetURL: src, config: config, strategy: .analytical)
        try await scene.proxyStore.close()
        try await scene.recordStore.close()
        let out = dir.appendingPathComponent("out.mov")
        _ = try await pipeline.export(assetURL: src, outputURL: out, timeline: timeline, config: config, codec: .hevcMain10)
        let sources = try await decode(src, format: kCVPixelFormatType_32BGRA)
        let outputs = try await decode(out, format: kCVPixelFormatType_64RGBAHalf)
        #expect(outputs.count == sources.count)
        let input = try InputTransform(profile: .rec709SDR, normalization: config.inputNormalization)
        let ot = try OutputTransform(config.output)
        var se = 0.0, n = 0.0
        for (i, (s, o)) in zip(sources, outputs).enumerated() where i % 4 == 0 {
            let pipe = CPURenderPipeline(parameters: try timeline.evaluate(at: Double(i) / 24), output: ot)
            CVPixelBufferLockBaseAddress(s, .readOnly)
            let base = CVPixelBufferGetBaseAddress(s)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(s)
            for y in stride(from: 2, to: 178, by: 5) {
                for x in stride(from: 2, to: 318, by: 5) {
                    let p = base + y * row + x * 4
                    let e = SIMD3<Double>(Double(p[2]), Double(p[1]), Double(p[0])) / 255
                    let ref = pipe.render(input.toLinearDWG(e)).encoded
                    let got = SIMD3<Double>(Fixtures.readHalf(o, x: x, y: y))
                    se += simd_length_squared(got - ref)
                    n += 3
                }
            }
            CVPixelBufferUnlockBaseAddress(s, .readOnly)
        }
        let psnr = 10 * log10(1 / max(se / n, 1e-12))
        print("PERF psnr \(hdr ? "HLG" : "SDR") dB=\(psnr)")
        #expect(psnr >= 40, "streaming PSNR \(psnr) dB")
    }
}
