@testable import AutoColorAnalysis
@testable import AutoColorCore
import AutoColorRender
import AutoColorTestSupport
import Foundation
import simd
import Testing

@Suite("G.4 event detection")
struct EventDetectorTests {
    /// H.1 literal feature stream: 15 zero distances, dissolve distances, then zero.
    @Test("Confirmed dissolve continues through 0.453125, 0.578125, 1.0 without cuts")
    func literalDissolve() {
        var d = [Double](repeating: 0, count: 140)
        for t in 120...132 { d[t] = 0.1 }
        d[133] = 0.453125; d[134] = 0.578125; d[135] = 1.0
        let e = EventDetector().run(count: 140, distance: { d[$0] }, drift: { a, b in b - a >= 6 ? 0.5 : 0.1 }, brightnessRise: { _, _ in 0 })
        #expect(e.dissolves == [119..<135])
        #expect(e.hardCuts.isEmpty)
    }

    @Test("Continuation band edges: 1.25 terminates and becomes a cut, 0.08 continues")
    func continuationEdges() {
        var d = [Double](repeating: 0, count: 60)
        for t in 20...27 { d[t] = 0.1 }
        d[28] = 0.08
        d[29] = 1.25
        let e = EventDetector().run(count: 60, distance: { d[$0] }, drift: { _, _ in 0.5 }, brightnessRise: { _, _ in 0 })
        #expect(e.dissolves == [19..<28 + 0])
        #expect(e.hardCuts == [29])
    }

    @Test("Unconfirmed five-distance run followed by a cut is not a dissolve")
    func unconfirmed() {
        var d = [Double](repeating: 0, count: 40)
        for t in 10...14 { d[t] = 0.1 }
        d[15] = 0.9
        let e = EventDetector().run(count: 40, distance: { d[$0] }, drift: { _, _ in 0.5 }, brightnessRise: { _, _ in 0 })
        #expect(e.dissolves.isEmpty && e.hardCuts == [15])
    }

    func feature(_ level: Float, ramp: Bool = true) -> FrameFeature {
        let px = (0..<(64 * 36)).map { i -> SIMD3<Float> in
            let u = (Float(i % 64) + 0.5) / 64
            let di = SIMD3<Double>(repeating: Double(level + (ramp ? 0.12 * u : 0)))
            return PrimaryGrade.decodeDI(di).float
        }
        return FrameFeature.make(linear64x36: px)
    }

    @Test("Hard cuts, flash and threshold on image features")
    func imageFeatures() {
        let a = feature(0.2), b = feature(0.6), flash = feature(0.95, ramp: false)
        var frames = [FrameFeature](repeating: a, count: 30) + [FrameFeature](repeating: b, count: 30)
        frames[10] = flash
        frames[11] = flash
        let e = EventDetector().detect(features: frames)
        #expect(e.hardCuts == [30])
        #expect(e.flashes == [10..<12])
        #expect(abs(FrameFeature.distance(a, a)) < 1e-12)
        #expect(EventDetector.threshold([0.1, 0.1]) == 0.45)
        #expect(EventDetector.threshold([0.1, 0.1, 0.1, 0.1, 0.5]) > 0.45)
        let layout = ShotLayout.build(frameCount: 60, events: e)
        #expect(layout.shots == [0..<30, 30..<60])
        #expect(EventDetector().detect(features: [a]).hardCuts.isEmpty)
    }

    @Test("Shot layout with dissolve")
    func layoutDissolve() {
        var ev = DetectedEvents()
        ev.hardCuts = [10]
        ev.dissolves = [20..<30]
        let l = ShotLayout.build(frameCount: 50, events: ev)
        #expect(l.shots == [0..<10, 10..<20, 30..<50])
        #expect(l.dissolves.first?.outgoing == 1 && l.dissolves.first?.incoming == 2)
        // Back-to-back dissolves merge; a dissolve at frame 0 has no outgoing shot and folds into shot 0.
        var b2b = DetectedEvents()
        b2b.dissolves = [10..<20, 20..<30]
        let m = ShotLayout.build(frameCount: 40, events: b2b)
        #expect(m.shots == [0..<10, 30..<40])
        #expect(m.dissolves.count == 1 && m.dissolves[0].range == 10..<30 && m.dissolves[0].outgoing == 0 && m.dissolves[0].incoming == 1)
        var atZero = DetectedEvents()
        atZero.dissolves = [0..<8]
        let z = ShotLayout.build(frameCount: 20, events: atZero)
        #expect(z.shots == [0..<20] && z.dissolves.isEmpty)
    }

    @Test("Proxy reduction is an exact 4×4 average")
    func reduce() {
        let proxy = (0..<(256 * 144)).map { SIMD3<Float>(repeating: Float($0 % 256 / 4)) }
        let r = FrameFeature.reduceProxy(proxy)
        #expect(r.count == 64 * 36 && r[5].x == 5)
    }
}

@Suite("G.4 keyframe selection")
struct KeyframeTests {
    @Test("Two-second midpoints with edge trimming and cap of eight")
    func selection() {
        let pts = (0..<600).map { Double($0) / 24 }
        let dur = [Double](repeating: 1.0 / 24, count: 600)
        let picks = KeyframeSelector.select(shot: 0..<600, pts: pts, durations: dur, flashes: [], ramps: [])
        #expect(picks.count == 8)
        #expect(picks.first! >= 2 && picks.last! < 598)
        let short = KeyframeSelector.select(shot: 0..<6, pts: pts, durations: dur, flashes: [], ramps: [])
        #expect(short.count == 1)
        #expect(KeyframeSelector.select(shot: 0..<2, pts: pts, durations: dur, flashes: [0, 1], ramps: [7]) == [7])
    }

    @Test("Exposure ramp inserts interior keyframes after 15 frames")
    func ramps() {
        let mu = (0..<60).map { $0 < 20 ? 0.3 : 0.3 + Double($0 - 20) * 0.01 }
        let r = KeyframeSelector.rampKeyframes(shot: 0..<60, meanDI: mu, excluded: [])
        #expect(!r.isEmpty && r.allSatisfy { $0 >= 15 })
    }
}

@Suite("D.3/G.5 statistics")
struct StatisticsTests {
    let output = try! OutputTransform(OutputConfiguration.recommended(input: .rec2020HLG, output: .rec709SDR))

    @Test("Chart statistics, evidence and samples")
    func chart() {
        let img = Fixtures.chart()
        let proxy = Fixtures.proxy(from: img, width: 320, height: 180)
        let full = img.map { SIMD4<Float>($0, 1) }
        let s = StatisticsCalculator.compute(shotID: 0, timestamp: MediaTimestamp(value: 0, timescale: 24), proxy: proxy, full: full,
                                             width: 320, height: 180, output: output)
        #expect(s.proxyPixelCount == 256 * 144)
        #expect(s.eligibleMidtonePixelCount > 0)
        #expect(s.priors.exposureEvidenceConfidence > 0 && s.priors.exposureEvidenceConfidence <= 0.5)
        #expect(abs(s.shadesOfGray.sum() - 3) < 1e-9)
        #expect(abs(s.rgbSamples.reduce(0) { $0 + $1.weight } - 1) < 1e-9)
        #expect(s.rgbSamples.count <= 8192)
        #expect(s.oklabCovariance.count == 9)
        #expect(s.fullResLumaDI.values.count == 10 && s.proxyLumaDI.p50 > 0.2)
        #expect(s.identityClipFraction == 0)
    }

    @Test("Noise estimator recovers DI Gaussian sigma")
    func noise() {
        var rng = SplitMix64(seed: Fixtures.seed)
        let w = 256, h = 256
        let y = (0..<(w * h)).map { _ in Float(0.14 + 0.025 * rng.nextNormalPair().0) }
        let n = StatisticsCalculator.noiseProfile(lumaDI: y, width: w, height: h)
        #expect(n.sampleCount.x > 0)
        #expect(abs(n.sigmaDI.x - 0.025) < 0.006, "sigma \(n.sigmaDI.x)")
        let flat = StatisticsCalculator.noiseProfile(lumaDI: [Float](repeating: 0.5, count: 64), width: 8, height: 8)
        #expect(flat.sampleCount.x == 0 && flat.sampleCount.y > 0)
    }

    @Test("Summaries and shades of gray edge cases")
    func edges() {
        #expect(StatisticsCalculator.summary(sorted: []) == .empty)
        #expect(StatisticsCalculator.histogramSummary([]) == .empty)
        let h = StatisticsCalculator.histogramSummary([0, 0.5, 1, 2])
        #expect(h.minimum == 0 && h.maximum == 2 && h.values.last == 2)
        #expect(StatisticsCalculator.shadesOfGray([SIMD3(1, 1, 1)]) == SIMD3(1, 1, 1))
    }
}

@Suite("D.2 stores")
struct StoreTests {
    @Test("Proxy store spills, reloads exact bytes and cleans up")
    func spill() async throws {
        let store = ProxyStore(maxInRAM: 2)
        var refs = [ProxyReference]()
        for i in 0..<5 {
            let px = [Float16](repeating: Float16(Float(i)), count: 256 * 144 * 4)
            refs.append(try await store.store(pixels: px, timestamp: MediaTimestamp(value: Int64(i), timescale: 24), shotID: 0))
        }
        #expect(await store.spilledCount == 3)
        let dir = await store.spillDirectory
        #expect(dir != nil)
        for (i, r) in refs.enumerated() {
            let px = try await store.load(r)
            #expect(px.first == Float16(Float(i)) && px.count == 256 * 144 * 4)
        }
        await #expect(throws: AutoColorError.self) { try await store.store(pixels: [1], timestamp: MediaTimestamp(value: 0, timescale: 1), shotID: 0) }
        try await store.close()
        #expect(!FileManager.default.fileExists(atPath: dir!.path))
        await #expect(throws: AutoColorError.self) { try await store.load(refs[0]) }
    }

    @Test("Record store pages")
    func records() async throws {
        let rs = AnalysisRecordStore()
        let s = KeyframeStatistics(shotID: 1, timestamp: MediaTimestamp(value: 0, timescale: 1), meanDI: 0, oklabMean: .zero, oklabCovariance: [],
                                   noise: NoiseProfile(sigmaDI: .zero, sampleCount: .zero), rgbSamples: [], identityClipFraction: 0,
                                   priors: SceneSemanticPriors(), skinMaskConfidence: 0, proxyLumaDI: .empty, fullResLumaDI: .empty,
                                   proxyPixelCount: 0, eligibleMidtonePixelCount: 0, chromaVariance: 0, shadesOfGray: SIMD3(1, 1, 1))
        // 3 shots × 150 records: disk-backed from the first append, paged by 64, at most two pages in RAM.
        for shot in 0..<3 {
            for k in 0..<150 {
                var r = s
                r.shotID = shot
                r.timestamp = MediaTimestamp(value: Int64(k), timescale: 24)
                r.meanDI = Double(shot * 1000 + k)
                try await rs.append(r, proxy: ProxyReference(index: shot * 150 + k, timestamp: r.timestamp, shotID: shot))
            }
        }
        let dir = try #require(await rs.backingDirectory)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("records.jsonl").path))
        let idxSize = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("records.idx").path)[.size] as? Int
        #expect(idxSize == 450 * 8, "fixed-width UInt64 offsets")
        let p0 = try await rs.statistics(shotID: 1, page: 0), p2 = try await rs.statistics(shotID: 1, page: 2)
        #expect(p0.count == 64 && p2.count == 150 - 128 && p0[0].meanDI == 1000 && p2.last?.meanDI == 1149)
        _ = try await rs.statistics(shotID: 2, page: 1)
        #expect(await rs.cachedPageCount == 2)
        #expect(try await rs.statistics(shotID: 1, page: 3).isEmpty)
        #expect(try await rs.proxies(shotID: 2, page: 0).first?.index == 300)
        #expect(try await rs.allStatistics(shotID: 0).count == 150)
        await #expect(throws: AutoColorError.self) { try await rs.statistics(shotID: 1, page: -1) }
        // Out-of-order shots are rejected.
        await #expect(throws: AutoColorError.self) { try await rs.append(s, proxy: ProxyReference(index: 0, timestamp: s.timestamp, shotID: 1)) }
        try await rs.close()
        try await rs.close() // idempotent
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        await #expect(throws: AutoColorError.self) { try await rs.proxies(shotID: 1, page: 0) }
    }
}

@Suite("Video analyzer", .serialized)
struct VideoAnalyzerTests {
    @Test("Detects a hard cut in a synthetic SDR clip and gathers keyframes")
    func analyze() async throws {
        let url = Fixtures.temporaryURL("cut.mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Fixtures.writeSDRVideo(to: url, frames: 72) { i, x, _ in
            let u = Float(x) / 128
            return i < 36 ? SIMD3(0.2 + 0.1 * u, 0.25, 0.3) : SIMD3(0.8, 0.6 + 0.1 * u, 0.4)
        }
        let analyzer = VideoAnalyzer(processor: try MetalColorProcessor())
        let config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR),
                                                strategy: StrategyConfiguration(deviceBudget: .forTier(.constrained)))
        let scene = try await analyzer.analyze(assetURL: url, config: config, mode: .fastStrided)
        #expect(scene.shots.count == 2)
        #expect(scene.boundaries.first?.kind == .hardCut)
        #expect(abs((scene.boundaries.first?.startSeconds ?? 0) - 1.5) < 1.0 / 24 + 1e-9)
        #expect(!(try await scene.recordStore.statistics(shotID: 0, page: 0)).isEmpty)
        #expect(scene.diagnostics.contains { $0.code == "fastStridedMode" })
        #expect(scene.sourceSHA256.count == 64)
        try await scene.proxyStore.close()
    }
}

@Suite("G.4 streaming detector")
struct StreamingDetectorTests {
    /// Synthetic feature stream with cuts, a flash, a dissolve and noise.
    static func stream() -> [FrameFeature] {
        var rng = SplitMix64(seed: 0x57E4_0001)
        func feature(_ level: Double) -> FrameFeature {
            var h = [Float](repeating: 0, count: 96)
            for c in 0..<3 {
                let jitter = rng.nextUniform() * 0.02
                let bin = min(31, Int((level + jitter) * 32))
                h[c * 32 + bin] = 1
            }
            return FrameFeature(histogram: h, meanDI: level)
        }
        var out = [FrameFeature]()
        for i in 0..<400 {
            let level: Double
            switch i {
            case 0..<100: level = 0.2
            case 100..<103: level = 0.9          // flash
            case 103..<200: level = 0.2
            case 200..<260: level = 0.2 + 0.5 * Double(i - 200) / 60 // dissolve-like ramp
            case 260..<330: level = 0.7
            default: level = 0.4                 // cut
            }
            out.append(feature(level))
        }
        return out
    }

    @Test("Bounded streaming detection equals the offline state machine and never buffers more than 64 features")
    func equivalence() {
        let features = Self.stream()
        let offline = EventDetector().detect(features: features)
        var streaming = StreamingEventDetector()
        for f in features { streaming.push(f) }
        let peak = streaming.peakBuffered
        let online = streaming.finish()
        #expect(online == offline)
        #expect(peak <= StreamingEventDetector.capacity)
        #expect(!offline.hardCuts.isEmpty || !offline.dissolves.isEmpty || !offline.flashes.isEmpty)
    }

    @Test("Exact box filter preserves the mean and uses area weights")
    func boxFilter() {
        let w = 13, h = 7
        let src = (0..<(w * h)).map { SIMD4<Float>(Float($0 % w), Float($0 / w), 1, 1) }
        let out = ExactBoxFilter.downsample(src, width: w, height: h, toWidth: 4, toHeight: 3)
        let meanIn = src.reduce(SIMD3<Double>.zero) { $0 + SIMD3(Double($1.x), Double($1.y), Double($1.z)) } / Double(src.count)
        let meanOut = out.reduce(SIMD3<Double>.zero, +) / Double(out.count)
        #expect(simd_length(meanIn - meanOut) < 1e-12)
        for s in ExactBoxFilter.spans(source: 13, destination: 4) { #expect(abs(s.reduce(0) { $0 + $1.weight } - 1) < 1e-12) }
    }
}
