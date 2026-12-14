@preconcurrency import AVFoundation
@testable import AutoColorAnalysis
@testable import AutoColorCore
import AutoColorKit
@testable import AutoColorRender
@testable import AutoColorStrategies
import AutoColorTestSupport
import Darwin
import Foundation
import simd
import Testing

/// Process physical footprint in bytes (task_vm_info.phys_footprint).
func physFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? info.phys_footprint : 0
}

@Suite("F.2 fixture suite (fixtures 2, 4, 5, 7)", .serialized)
struct FixtureSuiteTests {
    @Test("F.2 fixture 5: 4 cuts recalled, flash and dissolve are not cuts, one dissolve, ramp keyframe in shot D")
    func cutsFlashDissolveRamp() async throws {
        let dir = Fixtures.temporaryURL("f5")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("f5.mov")
        // Five dark, distinct scenes; flash 70–71 (white); 16-frame dissolve 120–135 (B → C, linear-light crossfade of two
        // broad gradients); +1.0 EV ramp in linear light over 170–205 that then holds (shot D spans 165–209).
        func scene(_ shot: Int, _ x: Int, _ y: Int) -> SIMD3<Float> {
            let gx = Float(x) / 320, gy = Float(y) / 180
            switch shot {
            case 0: return SIMD3(0.35 + 0.25 * gx, 0.12 + 0.1 * gy, 0.08)
            case 1: return SIMD3(0.10 + 0.30 * gx, 0.10 + 0.35 * gy, 0.10 + 0.2 * gx)
            case 2: return SIMD3(0.25 + 0.30 * gy, 0.30 + 0.30 * gx, 0.30 + 0.25 * gy)
            case 3: return SIMD3(0.12, 0.25 + 0.2 * gx, 0.38 + 0.15 * gy)
            default: return SIMD3(0.40 + 0.1 * gy, 0.08, 0.30 + 0.2 * gx)
            }
        }
        let cuts = [0, 40, 100, 165, 210]
        func toLinear(_ c: SIMD3<Float>) -> SIMD3<Float> { SIMD3(pow(c.x, 2.4), pow(c.y, 2.4), pow(c.z, 2.4)) }
        func toCode(_ l: SIMD3<Float>) -> SIMD3<Float> { SIMD3(pow(l.x, 1 / 2.4), pow(l.y, 1 / 2.4), pow(l.z, 1 / 2.4)) }
        try await Fixtures.writeSDRVideo(to: url, width: 320, height: 180, frames: 240, fps: 24) { f, x, y in
            let shot = cuts.lastIndex { $0 <= f }!
            var c = scene(shot, x, y)
            if f == 70 || f == 71 { return SIMD3(repeating: 1) }
            if f >= 120 && f <= 135 {
                let u = Float(f - 119) / 17
                c = toCode(toLinear(scene(1, x, y)) * (1 - u) + toLinear(scene(2, x, y)) * u)
            }
            if shot == 3 && f >= 170 {
                let ev = Float(min(f, 205) - 170) / 35
                c = toCode(toLinear(c) * pow(2, ev))
            }
            return simd_clamp(c, .zero, .one)
        }
        var config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR))
        config.strategy.enableVision = false
        let analyzer = VideoAnalyzer(processor: try MetalColorProcessor())
        let scene = try await analyzer.analyze(assetURL: url, config: config, mode: .accurate)
        defer { Task { try? await scene.proxyStore.close(); try? await scene.recordStore.close() } }
        let fps = 24.0
        let cutFrames = scene.boundaries.filter { $0.kind == .hardCut }.map { Int(($0.startSeconds * fps).rounded()) }
        for c in [40, 100, 165, 210] { #expect(cutFrames.contains { abs($0 - c) <= 1 }, "cut at \(c) recalled; found \(cutFrames)") }
        #expect(!cutFrames.contains { (69...73).contains($0) || (119...136).contains($0) }, "flash/dissolve are not hard cuts: \(cutFrames)")
        let dissolves = scene.boundaries.filter { $0.kind == .dissolve }
        #expect(dissolves.count == 1)
        if let d = dissolves.first { #expect(d.startSeconds * fps <= 121.5 && d.endSeconds * fps >= 134.5, "dissolve \(d.startSeconds * fps)–\(d.endSeconds * fps)") }
        #expect(!scene.flashRanges.isEmpty)
        // Keyframes never sit on flash frames.
        for shot in scene.shots {
            for s in try await scene.recordStore.allStatistics(shotID: shot.id) {
                #expect(!(70...71).contains(Int((s.timestamp.seconds * fps).rounded())))
            }
        }
    }

    @Test("F.2 fixture 2: low-light noisy chart — noise amplification ≤ 2× and Δ mean DI ≤ 0.14 at full resolution")
    func lowLightNoisy() async throws {
        let output = OutputConfiguration.recommended(input: .rec709SDR, output: .rec709SDR)
        let ot = try OutputTransform(output)
        var rng = SplitMix64(seed: Fixtures.seed)
        // Mean DI ≈ 0.14 with DI-domain Gaussian noise σ = 0.025.
        let img = (0..<(320 * 180)).map { i -> SIMD3<Float> in
            let x = i % 320
            let base = 0.10 + 0.08 * Double(x) / 320
            let (n1, n2) = rng.nextNormalPair()
            let (n3, _) = rng.nextNormalPair()
            return PrimaryGrade.decodeDI(SIMD3(base + 0.025 * n1, base + 0.025 * n2, base + 0.025 * n3)).float
        }
        let scene = try await makeKitScene([[img]], output: ot)
        var config = ColorPipelineConfiguration(output: output)
        config.strategy.priorOverrides = [0: SceneSemanticPriors(exposureEvidenceConfidence: 1, illuminantEvidenceConfidence: 1)]
        let r = try await HybridColorStrategy(selection: .refined).solve(scene: scene, config: config, reference: nil, context: StrategyContext())
        var tl = r.timeline
        tl.provenance.evidence = tl.provenance.evidence.map { var e = $0; e.exposureConfidence = 1; e.whiteBalanceConfidence = 1; return e }
        let v = FullResValidator(timeline: tl, output: ot, userLook: nil, residuals: [:])
        let m = try v.measure(FullResFrame(pixels: img.map { SIMD4($0, 1) }, width: 320, height: 180), time: tl.keyframes[0].timeSeconds, cExp: 1, cWB: 1)
        #expect(m.noiseGain <= 2.0, "noise gain \(m.noiseGain)")
        #expect(m.deltaLuma <= 0.14, "Δ mean DI \(m.deltaLuma)")
    }

    @Test("F.2 fixture 4: HDR PQ specular highlights stay within [800, 1000] nits with clipFrac ≤ 0.002")
    func hdrSpecular() async throws {
        let output = OutputConfiguration(profile: .rec2020PQ, referenceWhiteNits: 203, peakNits: 1000, toneMappingMode: .filmicRolloff)
        let ot = try OutputTransform(output)
        // Linear DWG relative to 203-nit reference white: midtones at 100 nits, 2% speculars at 950 nits.
        let img = (0..<(320 * 180)).map { i -> SIMD3<Float> in
            let x = i % 320, y = i / 320
            if (x % 50 == 0 || x % 50 == 1) && y % 10 < 7 { return SIMD3(repeating: Float(950.0 / 203)) }
            return SIMD3<Float>(repeating: Float(100.0 / 203)) * SIMD3(1, 0.98, 1.02)
        }
        let scene = try await makeKitScene([[img]], output: ot)
        var config = ColorPipelineConfiguration(output: output)
        config.strategy.priorOverrides = [0: SceneSemanticPriors(exposureEvidenceConfidence: 1, illuminantEvidenceConfidence: 1)]
        let r = try await HybridColorStrategy(selection: .refined).solve(scene: scene, config: config, reference: nil, context: StrategyContext())
        let pipe = CPURenderPipeline(parameters: r.timeline.keyframes[0].parameters, output: ot)
        var nits = [Double]()
        var clipped = 0
        for p in img {
            let res = pipe.render(SIMD3<Double>(p))
            if res.clipped { clipped += 1 }
            nits.append((ColorMatrices.rec2020Y * res.linear).sum() * 203)
        }
        nits.sort()
        let p999 = ScalarMath.orderStatistic(sorted: nits, q: 0.999) ?? 0
        #expect(p999 >= 800 && p999 <= 1000, "p99.9 specular \(p999) nits")
        #expect(Double(clipped) / Double(img.count) <= 0.002)
    }

    @Test("F.2 fixture 7: 1080p 60 s memory plateau ≤ 25 MB (opt-in: AUTOCOLOR_LONG_TESTS=1)",
          .enabled(if: ProcessInfo.processInfo.environment["AUTOCOLOR_LONG_TESTS"] == "1"))
    func longAssetMemory() async throws {
        let dir = Fixtures.temporaryURL("f7")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("long.mov")
        try await Fixtures.writeSDRVideo(to: src, width: 1920, height: 1080, frames: 1440, fps: 24) { f, x, y in
            SIMD3(0.2 + 0.3 * Float(x) / 1920, 0.2 + 0.3 * Float(y) / 1080, 0.3 + 0.2 * Float(f % 240) / 240)
        }
        var config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR))
        config.strategy.enableVision = false
        config.strategy.deviceBudget = .forTier(.constrained)
        let pipeline = AutoColorPipeline(lutAssetRoot: dir.appendingPathComponent("assets"))
        let samples = SampleBox()
        let (scene, timeline, _) = try await pipeline.analyze(assetURL: src, config: config, strategy: .analytical) { p in samples.add(p, physFootprint()) }
        let spillDir = await scene.proxyStore.spillDirectory
        try await scene.proxyStore.close()
        try await scene.recordStore.close()
        if let spillDir { #expect(!FileManager.default.fileExists(atPath: spillDir.path), "spill files removed") }
        let out = dir.appendingPathComponent("out.mov")
        _ = try await pipeline.export(assetURL: src, outputURL: out, timeline: timeline, config: config) { p in samples.add(1 + p, physFootprint()) }
        // Export phase: after the first 10 s (1/6 of progress), footprint grows ≤ 25 MB.
        let export = samples.values.filter { $0.0 >= 1 }
        let warm = export.filter { $0.0 >= 1 + 1.0 / 6 }
        if let first = warm.first?.1, let peak = warm.map(\.1).max() {
            let growth = Double(Int64(peak) - Int64(first)) / 1_048_576
            print("PERF fixture7 export footprint growth MB=\(growth) peak MB=\(Double(peak) / 1_048_576)")
            #expect(growth <= 25, "footprint grew \(growth) MB after warm-up")
        }
    }
}

final class SampleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [(Double, UInt64)] = []
    func add(_ p: Double, _ f: UInt64) { lock.lock(); v.append((p, f)); lock.unlock() }
    var values: [(Double, UInt64)] { lock.lock(); defer { lock.unlock() }; return v }
}

/// Analyzed scene from 320×180 linear DWG keyframes (one shot per entry).
func makeKitScene(_ shots: [[[SIMD3<Float>]]], output: OutputTransform) async throws -> AnalyzedScene {
    let ps = ProxyStore(maxInRAM: 16)
    let rs = AnalysisRecordStore()
    var ranges = [ShotRange]()
    for (id, frames) in shots.enumerated() {
        ranges.append(ShotRange(id: id, startSeconds: Double(id) * 4, endSeconds: Double(id + 1) * 4))
        for (k, img) in frames.enumerated() {
            let proxy = Fixtures.proxy(from: img, width: 320, height: 180)
            let seconds: Double = Double(id) * 4 + 1 + Double(k)
            let ts = MediaTimestamp(value: Int64(seconds * 24), timescale: 24)
            let s = StatisticsCalculator.compute(shotID: id, timestamp: ts, proxy: proxy, full: img.map { SIMD4<Float>($0, 1) },
                                                 width: 320, height: 180, output: output)
            let half: [Float16] = proxy.flatMap { p -> [Float16] in [Float16(p.x), Float16(p.y), Float16(p.z), Float16(1)] }
            let ref = try await ps.store(pixels: half, timestamp: ts, shotID: id)
            try await rs.append(s, proxy: ref)
        }
    }
    var boundaries = [ShotBoundary]()
    for (a, b) in zip(ranges, ranges.dropFirst()) {
        boundaries.append(ShotBoundary(kind: .hardCut, startSeconds: b.startSeconds, endSeconds: b.startSeconds, outgoingShotID: a.id, incomingShotID: b.id))
    }
    return AnalyzedScene(assetURL: nil, sourceSHA256: String(repeating: "c", count: 64), shots: ranges, boundaries: boundaries,
                         recordStore: rs, proxyStore: ps, inputProfile: .dwgLinear, inputNormalization: InputNormalization(),
                         durationSeconds: Double(shots.count) * 4, flashRanges: [], diagnostics: [])
}
