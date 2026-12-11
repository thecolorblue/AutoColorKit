@preconcurrency import AVFoundation
import AutoColorCore
import AutoColorRender
import Foundation

/// Two-pass analyzer: continuous cut detection, then re-decode of selected keyframes (D.1–D.3, G.4).
package actor VideoAnalyzer {
    private let processor: MetalColorProcessor

    package init(processor: MetalColorProcessor) { self.processor = processor }

    package struct FrameRecord: Sendable {
        var pts: MediaTimestamp
        var duration: Double
        var feature: FrameFeature
    }

    package func analyze(assetURL: URL, config: ColorPipelineConfiguration, mode: AnalysisMode,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws -> AnalyzedScene {
        try config.validate()
        let asset = AVURLAsset(url: assetURL)
        let (track, info) = try await AssetInspector.videoTrack(of: asset)
        let detected = try AssetInspector.detectProfile(info.formatDescription, override: config.inputProfile,
                                                        allowSDRFallback: config.allowSDRFallback)
        var diags = detected.diagnostics
        if mode == .fastStrided { diags.append(.make("fastStridedMode", "fast strided mode is analyzed as accurate in this build")) }
        let siting = AssetInspector.chromaSiting(info.formatDescription, override: config.inputChromaSiting)
        let gpuConfig = try GPUStaticConfiguration(inputProfile: detected.profile, normalization: config.inputNormalization,
                                                   output: config.output, siting: siting)
        let output = try OutputTransform(config.output)
        let pixelFormat = AssetInspector.decodePixelFormat(bitDepth: detected.bitDepth, range: detected.profile.range)
        let sha = try Hashing.sha256Hex(fileURL: assetURL)
        let budget = config.strategy.deviceBudget ?? DeviceBudget.detect()

        // Pass 1: every frame → 64×36 feature.
        let records = try await pass1(asset: asset, track: track, pixelFormat: pixelFormat, gpuConfig: gpuConfig,
                                      duration: info.durationSeconds, progress: progress)
        guard let first = records.first else { throw AutoColorError.invalidConfiguration("asset has no video frames") }
        let t0 = first.pts.seconds
        let pts = records.map { $0.pts.seconds - t0 }
        let durations = records.map { $0.duration > 0 ? $0.duration : 1.0 / Double(max(info.nominalFrameRate, 1)) }
        let total = pts.last! + durations.last!

        let events = EventDetector().detect(features: records.map(\.feature))
        let layout = ShotLayout.build(frameCount: records.count, events: events)
        let flashFrames = Set(events.flashes.flatMap { Array($0) })
        var shots = [ShotRange]()
        var boundaries = [ShotBoundary]()
        var selections = [Int: Int]() // frame → shot
        for (id, r) in layout.shots.enumerated() {
            let start = pts[r.lowerBound]
            let end = r.upperBound < records.count ? pts[r.upperBound] : total
            shots.append(ShotRange(id: id, startSeconds: start, endSeconds: end))
            let ramps = KeyframeSelector.rampKeyframes(shot: r, meanDI: records.map(\.feature.meanDI), excluded: flashFrames)
            let picks = KeyframeSelector.select(shot: r, pts: pts, durations: durations, flashes: flashFrames, ramps: ramps)
            if picks.isEmpty { diags.append(.make("noUsableAnalysisFrames", shotID: id, "shot has no eligible frame")) }
            for f in picks { selections[f] = id }
        }
        for c in events.hardCuts {
            guard let inc = layout.shots.firstIndex(where: { $0.lowerBound == c }), inc > 0 else { continue }
            boundaries.append(ShotBoundary(kind: .hardCut, startSeconds: pts[c], endSeconds: pts[c], outgoingShotID: inc - 1, incomingShotID: inc))
        }
        for d in layout.dissolves where d.incoming < shots.count {
            boundaries.append(ShotBoundary(kind: .dissolve, startSeconds: pts[d.range.lowerBound],
                                           endSeconds: pts[d.range.upperBound], outgoingShotID: d.outgoing, incomingShotID: d.incoming))
        }
        boundaries.sort { $0.startSeconds < $1.startSeconds }

        // Pass 2: re-decode and analyze selected keyframes.
        let proxyStore = ProxyStore(maxInRAM: budget.maxProxyCountInRAM)
        let recordStore = AnalysisRecordStore()
        if !selections.isEmpty {
            let reader = try SequentialVideoReader(asset: asset, track: track, pixelFormat: pixelFormat)
            var index = 0
            while let frame = try reader.next() {
                defer { index += 1 }
                if Task.isCancelled { reader.cancel(); try await proxyStore.close(); throw AutoColorError.cancelled }
                guard let shotID = selections[index] else { continue }
                let layoutP = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(frame.pixelBuffer))
                let params = GPUParameterBlock.make(config: gpuConfig, layout: layoutP, grade: nil, look: GPULookState())
                let r = try processor.analyze(source: frame.pixelBuffer, parameters: params, proxyWidth: 256, proxyHeight: 144,
                                              includeFullResolution: true)
                let half: [Float16] = r.proxy.flatMap { p -> [Float16] in [Float16(p.x), Float16(p.y), Float16(p.z), Float16(1)] }
                let proxyRGB = AnalyzedScene.rgb(fromProxy: half)
                let ts = MediaTimestamp(value: frame.pts.value - first.pts.value * Int64(frame.pts.timescale) / Int64(first.pts.timescale),
                                        timescale: frame.pts.timescale)
                let stats = StatisticsCalculator.compute(shotID: shotID, timestamp: ts, proxy: proxyRGB, full: r.full ?? [],
                                                         width: r.width, height: r.height, output: output)
                if !stats.noise.hasShadowEvidence {
                    diags.append(.make("missingNoiseEvidence", shotID: shotID, time: ts.seconds, "no flat shadow pixels"))
                }
                let ref = try await proxyStore.store(pixels: half, timestamp: ts, shotID: shotID)
                await recordStore.append(stats, proxy: ref)
                progress?(0.5 + 0.5 * min(ts.seconds / max(total, 1e-6), 1))
            }
        }
        return AnalyzedScene(assetURL: assetURL, sourceSHA256: sha, shots: shots, boundaries: boundaries,
                             recordStore: recordStore, proxyStore: proxyStore, inputProfile: detected.profile,
                             inputNormalization: config.inputNormalization, durationSeconds: total,
                             flashRanges: events.flashes.map { pts[$0.lowerBound]...pts[max($0.upperBound - 1, $0.lowerBound)] },
                             diagnostics: diags)
    }

    private func pass1(asset: AVAsset, track: AVAssetTrack, pixelFormat: OSType, gpuConfig: GPUStaticConfiguration,
                       duration: Double, progress: (@Sendable (Double) -> Void)?) async throws -> [FrameRecord] {
        let reader = try SequentialVideoReader(asset: asset, track: track, pixelFormat: pixelFormat)
        var records = [FrameRecord]()
        var t0: Double?
        while let frame = try reader.next() {
            if Task.isCancelled { reader.cancel(); throw AutoColorError.cancelled }
            let layout = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(frame.pixelBuffer))
            let params = GPUParameterBlock.make(config: gpuConfig, layout: layout, grade: nil, look: GPULookState())
            let r = try processor.analyze(source: frame.pixelBuffer, parameters: params, proxyWidth: 256, proxyHeight: 144,
                                          includeFullResolution: false)
            // Float16 quantization of the proxy, then exact 4×4 reduction (G.4 step 1).
            let proxy = r.proxy.map { SIMD3<Float>(Float(Float16($0.x)), Float(Float16($0.y)), Float(Float16($0.z))) }
            let feature = FrameFeature.make(linear64x36: FrameFeature.reduceProxy(proxy))
            records.append(FrameRecord(pts: frame.pts, duration: frame.duration.timescale > 0 ? frame.duration.seconds : 0, feature: feature))
            if t0 == nil { t0 = frame.pts.seconds }
            progress?(0.5 * min((frame.pts.seconds - (t0 ?? 0)) / max(duration, 1e-6), 1))
        }
        return records
    }
}
