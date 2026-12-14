@preconcurrency import AVFoundation
import AutoColorCore
import AutoColorRender
import Foundation

/// Two-pass analyzer: continuous cut detection, then re-decode of selected keyframes (D.1–D.3, G.4).
package actor VideoAnalyzer {
    private let processor: MetalColorProcessor

    package init(processor: MetalColorProcessor) { self.processor = processor }

    /// Per-frame pass-1 record. Features are streamed through the bounded detector and not retained.
    package struct FrameRecord: Sendable {
        var pts: MediaTimestamp
        var duration: Double
        var meanDI: Double
    }

    package func analyze(assetURL: URL, config: ColorPipelineConfiguration, mode: AnalysisMode,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws -> AnalyzedScene {
        try config.validate()
        let asset = AVURLAsset(url: assetURL)
        let (track, info) = try await AssetInspector.videoTrack(of: asset)
        let hints = await AssetInspector.inputHints(asset: asset, formatDescription: info.formatDescription)
        let detected = try AssetInspector.detectProfile(info.formatDescription, override: config.inputProfile,
                                                        allowSDRFallback: config.allowSDRFallback, hints: hints)
        var diags = detected.diagnostics
        if let d = AssetInspector.chromaSitingDiagnostic(info.formatDescription, override: config.inputChromaSiting) { diags.append(d) }
        let siting = AssetInspector.chromaSiting(info.formatDescription, override: config.inputChromaSiting)
        let gpuConfig = try GPUStaticConfiguration(inputProfile: detected.profile, normalization: config.inputNormalization,
                                                   output: config.output, siting: siting)
        let output = try OutputTransform(config.output)
        let pixelFormat = AssetInspector.decodePixelFormat(bitDepth: detected.bitDepth, range: detected.profile.range)
        let sha = try Hashing.sha256Hex(fileURL: assetURL)
        let budget = config.strategy.deviceBudget ?? DeviceBudget.detect()

        let vision = config.strategy.enableVision ? VisionSemanticAnalyzer(maxEdge: budget.visionMaxEdge, output: output) : nil
        diags += vision?.analysisDiagnostics ?? []
        let orientation = Self.orientation(info.preferredTransform)

        // Pass 1: features (every frame, or 0.5 s strides with bracket re-decode) through the bounded streaming detector.
        let pass = try await pass1(asset: asset, track: track, pixelFormat: pixelFormat, gpuConfig: gpuConfig, mode: mode,
                                   duration: info.durationSeconds, progress: progress)
        let records = pass.records
        guard let first = records.first else { throw AutoColorError.invalidConfiguration("asset has no video frames") }
        let t0 = first.pts.seconds
        let pts = records.map { $0.pts.seconds - t0 }
        let durations = records.map { $0.duration > 0 ? $0.duration : 1.0 / Double(max(info.nominalFrameRate, 1)) }
        let total = pts.last! + durations.last!
        let events = pass.events
        if mode == .fastStrided {
            diags.append(.make("fastStridedMode", "0.5 s strided detection with \(pass.bracketCount) frame-by-frame bracket re-decode(s)"))
        }
        let layout = ShotLayout.build(frameCount: records.count, events: events)
        guard layout.shots.count <= GradeTimeline.maxShots else { throw AutoColorError.memoryBudgetExceeded("more than 100k shots") }
        let flashFrames = Set(events.flashes.flatMap { Array($0) })
        var shots = [ShotRange]()
        var boundaries = [ShotBoundary]()
        var selections = [Int: Int]() // frame → shot
        for (id, r) in layout.shots.enumerated() {
            let start = pts[r.lowerBound]
            let end = r.upperBound < records.count ? pts[r.upperBound] : total
            shots.append(ShotRange(id: id, startSeconds: start, endSeconds: end))
            let ramps = KeyframeSelector.rampKeyframes(shot: r, meanDI: records.map(\.meanDI), excluded: flashFrames)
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
        var visionRevision: Int?
        if !selections.isEmpty {
            let reader = try SequentialVideoReader(asset: asset, track: track, pixelFormat: pixelFormat)
            var index = 0
            while let frame = try reader.next() {
                defer { index += 1 }
                if Task.isCancelled { reader.cancel(); try await proxyStore.close(); throw AutoColorError.cancelled }
                guard let shotID = selections[index] else { continue }
                let ts = MediaTimestamp(value: frame.pts.value - first.pts.value * Int64(frame.pts.timescale) / Int64(first.pts.timescale),
                                        timescale: frame.pts.timescale)
                // Synchronous per-frame work inside an autorelease pool (bounded memory in long loops, C.4).
                let (half, stats, v) = try autoreleasepool { () throws -> ([Float16], KeyframeStatistics, VisionAnalysisResult?) in
                    let layoutP = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(frame.pixelBuffer))
                    let params = GPUParameterBlock.make(config: gpuConfig, layout: layoutP, grade: nil, look: GPULookState())
                    let r = try processor.analyze(source: frame.pixelBuffer, parameters: params, proxyWidth: 256, proxyHeight: 144,
                                                  includeFullResolution: true)
                    let full = r.full ?? []
                    // H.4: canonical proxy from the CPU Double exact box filter.
                    let proxyD = ExactBoxFilter.downsample(full, width: r.width, height: r.height, toWidth: 256, toHeight: 144)
                    let half: [Float16] = proxyD.flatMap { p -> [Float16] in [Float16(Float(p.x)), Float16(Float(p.y)), Float16(Float(p.z)), Float16(1)] }
                    let v = vision?.analyze(linearDWG: full, width: r.width, height: r.height, orientation: orientation, shotID: shotID, time: ts.seconds)
                    let stats = StatisticsCalculator.compute(shotID: shotID, timestamp: ts, proxy: AnalyzedScene.rgb(fromProxy: half), full: full,
                                                             width: r.width, height: r.height, output: output, vision: v)
                    return (half, stats, v)
                }
                if let v {
                    diags += v.diagnostics
                    visionRevision = v.visionRevision ?? visionRevision
                }
                if stats.eligibleMidtonePixelCount == 0 {
                    diags.append(.make("emptyStatistic", shotID: shotID, time: ts.seconds, "no eligible midtone pixels; evidence terms disabled"))
                }
                if !stats.noise.hasShadowEvidence {
                    diags.append(.make("missingNoiseEvidence", shotID: shotID, time: ts.seconds, "no flat shadow pixels"))
                }
                let ref = try await proxyStore.store(pixels: half, timestamp: ts, shotID: shotID)
                try await recordStore.append(stats, proxy: ref)
                progress?(0.5 + 0.5 * min(ts.seconds / max(total, 1e-6), 1))
            }
        }
        return AnalyzedScene(assetURL: assetURL, sourceSHA256: sha, shots: shots, boundaries: boundaries,
                             recordStore: recordStore, proxyStore: proxyStore, inputProfile: detected.profile,
                             inputNormalization: config.inputNormalization, durationSeconds: total,
                             flashRanges: events.flashes.map { pts[$0.lowerBound]...pts[max($0.upperBound - 1, $0.lowerBound)] },
                             diagnostics: diags, inputChromaSiting: siting, firstPTS: first.pts, visionRevision: visionRevision)
    }

    /// Clockwise rotation from stored to display orientation, from the track's preferred transform.
    static func orientation(_ t: CGAffineTransform) -> VisionOrientation {
        let deg = (atan2(Double(t.b), Double(t.a)) * 180 / .pi).rounded()
        switch (Int(deg) + 360) % 360 {
        case 90: return .rotated90
        case 180: return .rotated180
        case 270: return .rotated270
        default: return .up
        }
    }

    struct Pass1: Sendable {
        var records: [FrameRecord]
        var events: DetectedEvents
        var bracketCount: Int
    }

    /// One frame's G.4 feature: CPU Double exact 256×144 proxy, Float16 quantization, exact 4×4 reduction.
    private func feature(_ frame: SourceFrame, gpuConfig: GPUStaticConfiguration) throws -> FrameFeature {
        // Drain per-frame Metal/CoreVideo autoreleased objects inside long decode loops (bounded memory, C.4).
        try autoreleasepool { try featureUnpooled(frame, gpuConfig: gpuConfig) }
    }

    private func featureUnpooled(_ frame: SourceFrame, gpuConfig: GPUStaticConfiguration) throws -> FrameFeature {
        let layout = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(frame.pixelBuffer))
        let params = GPUParameterBlock.make(config: gpuConfig, layout: layout, grade: nil, look: GPULookState())
        let r = try processor.analyze(source: frame.pixelBuffer, parameters: params, proxyWidth: 256, proxyHeight: 144,
                                      includeFullResolution: true)
        let proxyD = ExactBoxFilter.downsample(r.full ?? [], width: r.width, height: r.height, toWidth: 256, toHeight: 144)
        let proxy = proxyD.map { SIMD3<Float>(Float(Float16(Float($0.x))), Float(Float16(Float($0.y))), Float(Float16(Float($0.z)))) }
        return FrameFeature.make(linear64x36: FrameFeature.reduceProxy(proxy))
    }

    private func pass1(asset: AVAsset, track: AVAssetTrack, pixelFormat: OSType, gpuConfig: GPUStaticConfiguration, mode: AnalysisMode,
                       duration: Double, progress: (@Sendable (Double) -> Void)?) async throws -> Pass1 {
        let reader = AVAssetFrameReader(reader: try SequentialVideoReader(asset: asset, track: track, pixelFormat: pixelFormat))
        var records = [FrameRecord]()
        var detector = StreamingEventDetector()
        var sampled = [(index: Int, feature: FrameFeature)]()
        var t0: Double?
        var nextSample = 0.0
        while let frame = try await reader.next() {
            if Task.isCancelled { throw AutoColorError.cancelled }
            let start = t0 ?? frame.pts.seconds
            t0 = start
            let rel = frame.pts.seconds - start
            let index = records.count
            var meanDI = sampled.last?.feature.meanDI ?? 0
            if mode == .accurate {
                let f = try feature(frame, gpuConfig: gpuConfig)
                detector.push(f)
                meanDI = f.meanDI
            } else if rel + 1e-9 >= nextSample || index == 0 {
                let f = try feature(frame, gpuConfig: gpuConfig)
                sampled.append((index, f))
                meanDI = f.meanDI
                nextSample = rel + 0.5
            }
            records.append(FrameRecord(pts: frame.pts, duration: frame.duration.timescale > 0 ? frame.duration.seconds : 0, meanDI: meanDI))
            progress?(0.5 * min(rel / max(duration, 1e-6), 1))
        }
        if mode == .accurate { return Pass1(records: records, events: detector.finish(), bracketCount: 0) }
        // D.1 fast strided: brackets whose strided distance d >= 0.35 are re-decoded frame by frame and detected exactly.
        var brackets = [Range<Int>]()
        for (a, b) in zip(sampled, sampled.dropFirst()) where FrameFeature.distance(a.feature, b.feature) >= 0.35 {
            if let last = brackets.last, last.upperBound >= a.index { brackets[brackets.count - 1] = last.lowerBound..<(b.index + 1) }
            else { brackets.append(a.index..<(b.index + 1)) }
        }
        var events = DetectedEvents()
        for bracket in brackets {
            let startPTS = records[bracket.lowerBound].pts
            let br = try SequentialVideoReader(asset: asset, track: track, pixelFormat: pixelFormat,
                                               timeRange: CMTimeRange(start: CMTime(value: startPTS.value, timescale: startPTS.timescale),
                                                                      duration: .positiveInfinity))
            defer { br.cancel() }
            var local = StreamingEventDetector()
            var i = bracket.lowerBound
            while i < bracket.upperBound, let frame = try br.next() {
                if frame.pts < startPTS { continue }
                let f = try feature(frame, gpuConfig: gpuConfig)
                local.push(f)
                records[i].meanDI = f.meanDI
                i += 1
            }
            let e = local.finish()
            events.hardCuts += e.hardCuts.map { $0 + bracket.lowerBound }
            events.flashes += e.flashes.map { ($0.lowerBound + bracket.lowerBound)..<($0.upperBound + bracket.lowerBound) }
            events.dissolves += e.dissolves.map { ($0.lowerBound + bracket.lowerBound)..<($0.upperBound + bracket.lowerBound) }
        }
        return Pass1(records: records, events: events, bracketCount: brackets.count)
    }
}
