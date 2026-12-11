@_exported import AutoColorAnalysis
@_exported import AutoColorCore
@_exported import AutoColorStrategies
import AutoColorRender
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
        if let ref = config.userLookLUT { _ = try LUTAssetStore(root: lutAssetRoot).load(ref) }
        let analyzer = VideoAnalyzer(processor: try processor())
        let scene = try await analyzer.analyze(assetURL: assetURL, config: config, mode: mode, progress: progress)
        var reference: AnalyzedScene?
        if let referenceURL {
            var refConfig = config
            let interp = referenceInterpretation ?? ReferenceInterpretation()
            refConfig.inputProfile = interp.inputProfile
            refConfig.inputNormalization = interp.inputNormalization
            reference = try await analyzer.analyze(assetURL: referenceURL, config: refConfig, mode: .accurate)
        }
        let result = try await HybridColorStrategy(selection: strategy).solve(scene: scene, config: config, reference: reference)
        var events = scene.diagnostics + result.diagnostics
        if advisor != nil {
            events.append(.make("advisorUnavailable", "advisor integration is not wired in this build; offline result used"))
        }
        let diags = AnalysisDiagnostics(events: events, effectiveConfiguration: config, mode: mode,
                                        sourceSHA256: scene.sourceSHA256, evaluationsByShot: result.evaluationsByShot)
        return (scene, result.timeline, diags)
    }

    /// Exports the graded asset to a `.mov` file.
    public func export(assetURL: URL, outputURL: URL, timeline: GradeTimeline, config: ColorPipelineConfiguration,
                       codec: ExportCodec = .hevcMain10, progress: (@Sendable (Double) -> Void)? = nil) async throws -> ExportDiagnostics {
        guard assetURL.isFileURL, outputURL.isFileURL else { throw AutoColorError.invalidConfiguration("URLs must be file URLs") }
        guard outputURL.pathExtension.lowercased() == "mov" else { throw AutoColorError.invalidConfiguration("output container must be .mov (G.9)") }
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
        let store = LUTAssetStore(root: lutAssetRoot)
        let look = try config.userLookLUT.map { try store.load($0) }
        if look?.descriptor.placement == .completeOutputTransform {
            throw AutoColorError.invalidConfiguration("complete-output user LUT rendering is not implemented on the GPU path in this build")
        }
        if let look, look.descriptor.inputProfile != .dwgDI {
            throw AutoColorError.unsupportedProfile("GPU look LUTs must be DWG/DI in this build")
        }
        var residuals = [UUID: LUT3D]()
        for (id, ref) in timeline.residualLUTs { residuals[id] = try store.load(ref).lut }
        let job = ExportJob(assetURL: assetURL, outputURL: outputURL, timeline: timeline, configuration: config,
                            inputProfile: timeline.provenance.inputProfile, userLook: look, residuals: residuals, codec: codec)
        let exporter = VideoGradeExporter(processor: try processor())
        let (frames, events) = try await exporter.export(job, progress: progress)
        let tlHash = Hashing.sha256Hex(try CanonicalJSONEncoder().encode(timeline))
        return ExportDiagnostics(events: events, frameCount: frames, maxCLL: nil, maxFALL: nil, timelineSHA256: tlHash,
                                 effectiveConfiguration: config)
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
}
