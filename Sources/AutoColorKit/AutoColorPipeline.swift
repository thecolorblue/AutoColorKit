import AutoColorAnalysis
import AutoColorCore
import AutoColorRender
import AutoColorStrategies
@preconcurrency import AVFoundation
import Foundation
import simd

/// Public facade (B.2): analyze → editable timeline → export / exportLUT.
public actor AutoColorPipeline {
    public let lutAssetRoot: URL
    private var processorCache: MetalColorProcessor?

    public init(lutAssetRoot: URL) {
        self.lutAssetRoot = lutAssetRoot
    }

    private func processor() throws -> MetalColorProcessor {
        if let p = processorCache { return p }
        let p = try MetalColorProcessor()
        processorCache = p
        return p
    }

    /// Analyzes an asset and solves a conservative per-shot grade timeline.
    public func analyze(assetURL: URL, config: ColorPipelineConfiguration, mode: AnalysisMode = .accurate,
                        strategy: StrategySelection = .refined, referenceURL: URL? = nil,
                        referenceInterpretation: ReferenceInterpretation? = nil,
                        advisor: (any ColorAdvisorProvider)? = nil,
                        progress: (@Sendable (Double) -> Void)? = nil) async throws -> (AnalyzedScene, GradeTimeline, AnalysisDiagnostics) {
        guard assetURL.isFileURL else { throw AutoColorError.invalidConfiguration("asset must be a local file URL") }
        if referenceInterpretation != nil && referenceURL == nil {
            throw AutoColorError.invalidConfiguration("referenceInterpretation requires referenceURL")
        }
        if advisor != nil && strategy != .hybrid {
            throw AutoColorError.invalidConfiguration("advisor is only accepted for .hybrid strategy")
        }
        if config.userLookLUT?.descriptor.placement == .completeOutputTransform {
            throw AutoColorError.invalidConfiguration("analysis with a complete-output user LUT is not supported (H.3)")
        }
        try config.validate()
        let store = LUTAssetStore(root: lutAssetRoot)
        let userLook = try config.userLookLUT.map { try store.load($0) }
        let analyzer = VideoAnalyzer(processor: try processor())
        let scene = try await analyzer.analyze(assetURL: assetURL, config: config, mode: mode, progress: progress)
        var reference: AnalyzedScene?
        if let referenceURL {
            var refConfig = config
            let interp = referenceInterpretation ?? ReferenceInterpretation()
            refConfig.inputProfile = interp.inputProfile
            refConfig.inputNormalization = interp.inputNormalization
            refConfig.inputChromaSiting = interp.inputChromaSiting
            refConfig.allowSDRFallback = interp.allowSDRFallback
            reference = try await analyzer.analyze(assetURL: referenceURL, config: refConfig, mode: .accurate)
        }
        defer {
            if let reference {
                Task {
                    try? await reference.proxyStore.close()
                    try? await reference.recordStore.close()
                }
            }
        }
        let result = try await HybridColorStrategy(selection: strategy).solve(scene: scene, config: config, reference: reference,
                                                                              context: StrategyContext(userLook: userLook, advisor: advisor))
        var timeline = result.timeline
        for r in result.residuals {
            let ref = try store.save(r.loaded)
            timeline.residualLUTs[ref.id] = ref
            timeline.shotResidualLUTMap[r.shotID] = ref.id
            timeline.residualGradeFingerprints[r.shotID] = r.fingerprint
            timeline.residualProvenance[r.shotID] = r.provenance
        }
        try timeline.validate()
        var events = scene.diagnostics + result.diagnostics
        timeline = try await fullResolutionFallback(timeline, assetURL: assetURL, config: config, look: userLook,
                                                    baselines: result.fallbackBaselines, diagnostics: &events)
        events.append(.make("validationCoverage", "analysis-time full-resolution validation of \(timeline.provenance.evidence.count) keyframes + transitions"))
        let diags = AnalysisDiagnostics(events: events, effectiveConfiguration: config, mode: mode,
                                        sourceSHA256: scene.sourceSHA256, evaluationsByShot: result.evaluationsByShot,
                                        visionRevision: scene.visionRevision, advisorResponses: result.advisorResponses)
        return (scene, timeline, diags)
    }

    /// Exports the graded asset to a `.mov` file.
    public func export(assetURL: URL, outputURL: URL, timeline: GradeTimeline, config: ColorPipelineConfiguration,
                       codec: ExportCodec = .hevcMain10, progress: (@Sendable (Double) -> Void)? = nil) async throws -> ExportDiagnostics {
        guard assetURL.isFileURL, outputURL.isFileURL else { throw AutoColorError.invalidConfiguration("URLs must be file URLs") }
        guard outputURL.pathExtension.lowercased() == "mov" else { throw AutoColorError.invalidConfiguration("output container must be .mov (G.9)") }
        let (look, residuals) = try prepareRender(assetURL: assetURL, timeline: timeline, config: config)
        let validation = try await validateFullResolution(assetURL: assetURL, timeline: timeline, config: config, look: look, residuals: residuals)
        guard try Hashing.sha256Hex(fileURL: assetURL) == timeline.provenance.sourceSHA256 else {
            throw AutoColorError.invalidConfiguration("source changed during validation")
        }
        let job = ExportJob(assetURL: assetURL, outputURL: outputURL, timeline: timeline, configuration: config,
                            inputProfile: timeline.provenance.inputProfile, userLook: look, residuals: residuals, codec: codec)
        let exporter = VideoGradeExporter(processor: try processor())
        let (frames, events) = try await exporter.export(job, progress: progress)
        let tlHash = Hashing.sha256Hex(try CanonicalJSONEncoder().encode(timeline))
        return ExportDiagnostics(events: validation + events, frameCount: frames, maxCLL: nil, maxFALL: nil, timelineSHA256: tlHash,
                                 effectiveConfiguration: config)
    }

    /// H.2 / H.3 validation shared by export and playback preparation: configuration, timeline structure, source
    /// content hash, frozen input interpretation, LUT assets, residual fingerprints and output-transform placement.
    private func prepareRender(assetURL: URL, timeline: GradeTimeline, config: ColorPipelineConfiguration) throws
        -> (look: LoadedLUT?, residuals: [UUID: LUT3D]) {
        try config.validate()
        try timeline.validate()
        let sha = try Hashing.sha256Hex(fileURL: assetURL)
        guard sha == timeline.provenance.sourceSHA256 else {
            throw AutoColorError.invalidConfiguration("source content does not match timeline provenance")
        }
        if let ip = config.inputProfile, ip != timeline.provenance.inputProfile {
            throw AutoColorError.invalidConfiguration("input profile differs from timeline provenance")
        }
        guard config.inputNormalization == timeline.provenance.inputNormalization else {
            throw AutoColorError.invalidConfiguration("input normalization differs from timeline provenance")
        }
        if let siting = timeline.provenance.inputChromaSiting, let requested = config.inputChromaSiting, siting != requested {
            throw AutoColorError.invalidConfiguration("input chroma siting differs from timeline provenance")
        }
        let store = LUTAssetStore(root: lutAssetRoot)
        let look = try config.userLookLUT.map { try store.load($0) }
        if let look, look.descriptor.placement == .completeOutputTransform {
            // H.3: a complete-output LUT already contains the output transform and must target the delivery profile.
            guard look.descriptor.outputProfile == config.output.profile else { throw AutoColorError.duplicateOutputTransform }
            guard timeline.shotResidualLUTMap.isEmpty else {
                throw AutoColorError.invalidConfiguration("remove residual LUTs before attaching a complete-output LUT (H.3)")
            }
        }
        // Residual fingerprints are recomputed from persisted provenance; a mismatch is stale (H.2).
        for (shot, stored) in timeline.residualGradeFingerprints {
            let current = try ResidualFingerprint.compute(timeline: timeline, shotID: shot, userLookLUT: config.userLookLUT)
            guard current == stored else { throw AutoColorError.staleResidualLUT }
        }
        var residuals = [UUID: LUT3D]()
        for (id, ref) in timeline.residualLUTs { residuals[id] = try store.load(ref).lut }
        return (look, residuals)
    }

    /// Decodes the frame nearest to a timeline time at full resolution as linear DWG (identity interpretation).
    private func fullResolutionFrames(assetURL: URL, timeline: GradeTimeline, config: ColorPipelineConfiguration) async throws
        -> @Sendable (Double) async throws -> FullResFrame {
        let asset = AVURLAsset(url: assetURL)
        let (track, info) = try await AssetInspector.videoTrack(of: asset)
        let hints = await AssetInspector.inputHints(asset: asset, formatDescription: info.formatDescription)
        let detected = try AssetInspector.detectProfile(info.formatDescription, override: timeline.provenance.inputProfile,
                                                        allowSDRFallback: true, hints: hints)
        let siting = AssetInspector.chromaSiting(info.formatDescription, override: config.inputChromaSiting ?? timeline.provenance.inputChromaSiting)
        let gpu = try GPUStaticConfiguration(inputProfile: timeline.provenance.inputProfile, normalization: config.inputNormalization,
                                             output: config.output, siting: siting)
        let format = AssetInspector.decodePixelFormat(bitDepth: detected.bitDepth, range: timeline.provenance.inputProfile.range)
        let frameDuration = 1 / Double(max(info.nominalFrameRate, 1))
        let processor = try processor()
        let firstPTS = timeline.provenance.firstPTS
        let box = UncheckedTrack(asset: asset, track: track)
        let trackRange = info.timeRange
        return { t in
            // Each sample opens its own reader; drain its autoreleased AVFoundation/CoreVideo objects per sample so memory
            // does not grow with the number of validation samples (P5 footprint plateau).
            try autoreleasepool {
                let f = try AssetInspector.nearestFrame(asset: box.asset, track: box.track, pixelFormat: format, firstPTS: firstPTS, seconds: t,
                                                        frameDuration: frameDuration, trackRange: trackRange)
                let layout = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(f.pixelBuffer))
                let params = GPUParameterBlock.make(config: gpu, layout: layout, grade: nil, look: GPULookState())
                let r = try processor.analyze(source: f.pixelBuffer, parameters: params, proxyWidth: 256, proxyHeight: 144, includeFullResolution: true)
                return FullResFrame(pixels: r.full ?? [], width: r.width, height: r.height)
            }
        }
    }

    /// G.8 / H.2 validation-only re-decode of every evidence keyframe and transition sample at full resolution.
    private func validateFullResolution(assetURL: URL, timeline: GradeTimeline, config: ColorPipelineConfiguration, look: LoadedLUT?,
                                        residuals: [UUID: LUT3D]) async throws -> [Diagnostic] {
        if look?.descriptor.placement == .completeOutputTransform { return [] }
        let frames = try await fullResolutionFrames(assetURL: assetURL, timeline: timeline, config: config)
        let validator = FullResValidator(timeline: timeline, output: try OutputTransform(config.output), userLook: look, residuals: residuals)
        return try await validator.validate(frame: frames)
    }

    /// Keyframes that determine a validation sample: the keyframe at that time or, for a dissolve sample (start/mid/end),
    /// the outgoing shot's last and the incoming shot's first keyframe, which the transition blends.
    static func keyframesDetermining(_ shot: Int, _ t: Double, in timeline: GradeTimeline) -> [Int] {
        if let k = timeline.keyframes.firstIndex(where: { $0.shotID == shot && abs($0.timeSeconds - t) < 1e-9 }) { return [k] }
        var out = [Int]()
        for b in timeline.shotBoundaries where b.kind == .dissolve && t >= b.startSeconds - 1e-9 && t <= b.endSeconds + 1e-9 {
            if let k = timeline.keyframes.lastIndex(where: { $0.shotID == b.outgoingShotID }) { out.append(k) }
            if let k = timeline.keyframes.firstIndex(where: { $0.shotID == b.incomingShotID }) { out.append(k) }
        }
        return out
    }

    static func shotsDetermining(_ shot: Int, _ t: Double, in timeline: GradeTimeline) -> Set<Int> {
        Set(keyframesDetermining(shot, t, in: timeline).map { timeline.keyframes[$0].shotID } + [shot])
    }

    /// G.8 analysis-time full-resolution validation with the finite fallback sequence: remove the shot residual →
    /// smoothed baseline → identity (identity failing with a user look → `.validationFailed`); exposure-slope failures
    /// reset the shot to identity; then one final validation. No LUT refit occurs during fallback.
    private func fullResolutionFallback(_ input: GradeTimeline, assetURL: URL, config: ColorPipelineConfiguration, look: LoadedLUT?,
                                        baselines: [GradeParameters], diagnostics: inout [Diagnostic]) async throws -> GradeTimeline {
        let store = LUTAssetStore(root: lutAssetRoot)
        let frames = try await fullResolutionFrames(assetURL: assetURL, timeline: input, config: config)
        let output = try OutputTransform(config.output)
        var timeline = input
        func residuals() throws -> [UUID: LUT3D] {
            try timeline.residualLUTs.mapValues { try store.load($0).lut }
        }
        func failing() async throws -> [(shotID: Int, metrics: FullResMetrics)] {
            let v = FullResValidator(timeline: timeline, output: output, userLook: look, residuals: try residuals())
            return try await v.measureAll(frame: frames).filter { !$0.metrics.passes }
        }
        func removeResidual(_ shot: Int) {
            guard let id = timeline.shotResidualLUTMap.removeValue(forKey: shot) else { return }
            timeline.residualGradeFingerprints[shot] = nil
            timeline.residualProvenance[shot] = nil
            if !timeline.shotResidualLUTMap.values.contains(id) { timeline.residualLUTs[id] = nil }
            diagnostics.append(.make("residualLUTRemoved", shotID: shot, "full-resolution validation failed; residual LUT removed"))
        }
        var fails = try await failing()
        if !fails.isEmpty {
            for shot in Set(fails.flatMap { Self.shotsDetermining($0.shotID, $0.metrics.timeSeconds, in: timeline) }).sorted() { removeResidual(shot) }
            fails = try await failing()
            for f in fails.sorted(by: { $0.metrics.timeSeconds < $1.metrics.timeSeconds }) {
                for k in Self.keyframesDetermining(f.shotID, f.metrics.timeSeconds, in: timeline) where k < baselines.count {
                    timeline.keyframes[k].parameters = baselines[k]
                    diagnostics.append(.make("fallbackToBaseline", shotID: timeline.keyframes[k].shotID, time: timeline.keyframes[k].timeSeconds,
                                             "full-resolution validation failed at t=\(f.metrics.timeSeconds)s"))
                }
            }
            fails = try await failing()
            for f in fails {
                for k in Self.keyframesDetermining(f.shotID, f.metrics.timeSeconds, in: timeline) {
                    timeline.keyframes[k].parameters = .identity
                    diagnostics.append(.make("fallbackToIdentity", shotID: timeline.keyframes[k].shotID, time: timeline.keyframes[k].timeSeconds,
                                             "baseline failed full-resolution validation at t=\(f.metrics.timeSeconds)s"))
                }
            }
        }
        let slope = FullResValidator(timeline: timeline, output: output, userLook: look, residuals: try residuals()).slopeFailures()
        for shot in slope.sorted() {
            removeResidual(shot)
            for k in timeline.keyframes.indices where timeline.keyframes[k].shotID == shot { timeline.keyframes[k].parameters = .identity }
            diagnostics.append(.make("fallbackToIdentity", shotID: shot, "exposure slope exceeded 0.6 EV/s; shot reset to identity"))
        }
        let remaining = try await failing()
        if !remaining.isEmpty {
            let lookNote = look.map { " (user look \($0.descriptor.id.uuidString.lowercased()) fails even at identity primaries)" } ?? ""
            let first = remaining[0].metrics
            throw AutoColorError.validationFailed(String(format: "full-resolution validation failed at identity for %d sample(s), first t=%.3fs clip %.4f/%.4f noise %.3f/%.3f Δluma %.3f Δchroma %.4f",
                                                         remaining.count, first.timeSeconds, first.clipGraded, first.clipSource + 0.01, first.noiseGain,
                                                         first.noiseGainCap * 1.15, first.deltaLuma, first.deltaChroma) + lookNote)
        }
        // Residual fingerprints include keyframes: recompute for residuals that survived (their shots' keyframes are unchanged).
        try timeline.validate()
        return timeline
    }

    /// A playback composition rendering the timeline through `MetalVideoCompositor` — the same render path and
    /// validation as `export` (B.5). Requires a file-backed `AVURLAsset`.
    public func makeVideoComposition(asset: AVAsset, timeline: GradeTimeline, config: ColorPipelineConfiguration) async throws -> AVVideoComposition {
        guard let urlAsset = asset as? AVURLAsset, urlAsset.url.isFileURL else {
            throw AutoColorError.unsupportedComposition("makeVideoComposition requires a file-backed AVURLAsset")
        }
        let (look, residuals) = try prepareRender(assetURL: urlAsset.url, timeline: timeline, config: config)
        _ = try await validateFullResolution(assetURL: urlAsset.url, timeline: timeline, config: config, look: look, residuals: residuals)
        let (_, info) = try await AssetInspector.videoTrack(of: urlAsset)
        let siting = AssetInspector.chromaSiting(info.formatDescription, override: config.inputChromaSiting ?? timeline.provenance.inputChromaSiting)
        let staticConfig = try GPUStaticConfiguration(inputProfile: timeline.provenance.inputProfile, normalization: config.inputNormalization,
                                                      output: config.output, siting: siting)
        let plan = try PipelineRenderPlan(processor: try processor(), timeline: timeline, staticConfig: staticConfig, userLook: look,
                                          residuals: residuals, firstPTSSeconds: timeline.provenance.firstPTS.seconds)
        return try await MetalVideoCompositor.makeComposition(asset: urlAsset, kind: .pipeline(plan), colorSpace: ColorSpace(output: config.output))
    }

    /// Exports a static `.cube` + manifest for the grade at `timeSeconds` (B.4).
    public func exportLUT(timeline: GradeTimeline, at timeSeconds: Double?, config: ColorPipelineConfiguration,
                          descriptor: LUTDescriptor, outputCubeURL: URL, manifestURL: URL) throws {
        guard outputCubeURL.isFileURL, manifestURL.isFileURL,
              outputCubeURL.deletingLastPathComponent().standardizedFileURL == manifestURL.deletingLastPathComponent().standardizedFileURL else {
            throw AutoColorError.invalidConfiguration("cube and manifest must be file URLs in the same directory")
        }
        if timeSeconds == nil && !timeline.isStatic { throw AutoColorError.nonStaticTimelineForLUTExport }
        let state = try timeline.renderState(at: timeSeconds ?? 0)
        let store = LUTAssetStore(root: lutAssetRoot)
        let look = try config.userLookLUT.map { try store.load($0) }
        let left = try state.leftResidualLUT.flatMap { timeline.residualLUTs[$0] }.map { try store.load($0).lut }
        let right = try state.rightResidualLUT.flatMap { timeline.residualLUTs[$0] }.map { try store.load($0).lut }
        let output = try OutputTransform(config.output)
        let pipe = CPURenderPipeline(parameters: state.parameters, output: output, userLook: look, residualLeft: left,
                                     residualRight: right, residualMix: Double(state.residualMix))
        let lut: LUT3D
        let title = "AutoColorKit \(descriptor.id.uuidString.lowercased())"
        switch descriptor.placement {
        case .postPrimaryLook:
            guard descriptor.inputProfile == .dwgDI, descriptor.outputProfile == .dwgDI else {
                throw AutoColorError.invalidConfiguration("look-only LUT export requires DWG/DI input and output")
            }
            lut = try LUT3D.generate(size: descriptor.size, domainMin: descriptor.domainMin, domainMax: descriptor.domainMax, title: title) {
                pipe.gradedDI(PrimaryGrade.decodeDI($0))
            }
        case .completeOutputTransform:
            guard descriptor.outputProfile == config.output.profile else {
                throw AutoColorError.invalidConfiguration("complete-transform LUT output must equal the output profile")
            }
            let input = try InputTransform(profile: descriptor.inputProfile, normalization: config.inputNormalization)
            lut = try LUT3D.generate(size: descriptor.size, domainMin: descriptor.domainMin, domainMax: descriptor.domainMax, title: title) {
                pipe.render(input.toLinearDWG($0)).encoded
            }
        }
        let cube = Data(CubeFile.write(lut).utf8)
        try cube.write(to: outputCubeURL, options: .atomic)
        let manifest = LUTManifest(schemaVersion: 1, cubeFile: outputCubeURL.lastPathComponent, sha256: Hashing.sha256Hex(cube),
                                   sourceTimeSeconds: timeSeconds, descriptor: descriptor, pipelineConfig: config)
        try CanonicalJSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
    }
}

/// LUT manifest (B.4).
public struct LUTManifest: Sendable, Codable, Hashable {
    public var schemaVersion: Int
    public var cubeFile: String
    public var sha256: String
    public var sourceTimeSeconds: Double?
    public var descriptor: LUTDescriptor
    public var pipelineConfig: ColorPipelineConfiguration

    public init(schemaVersion: Int = 1, cubeFile: String, sha256: String, sourceTimeSeconds: Double?, descriptor: LUTDescriptor,
                pipelineConfig: ColorPipelineConfiguration) {
        self.schemaVersion = schemaVersion
        self.cubeFile = cubeFile
        self.sha256 = sha256
        self.sourceTimeSeconds = sourceTimeSeconds
        self.descriptor = descriptor
        self.pipelineConfig = pipelineConfig
    }
}

/// AVFoundation objects used only inside the frame-provider closure on one task at a time.
private struct UncheckedTrack: @unchecked Sendable {
    let asset: AVURLAsset
    let track: AVAssetTrack
}
