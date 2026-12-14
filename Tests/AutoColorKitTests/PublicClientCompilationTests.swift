@preconcurrency import AVFoundation
import AutoColorAnalysis
import AutoColorCore
import AutoColorKit
import AutoColorRender
import AutoColorStrategies
import CoreImage
import Foundation
import Metal
import Testing

/// H.5: a client using only ordinary (non-`@testable`) imports can name and construct every public type, enum case,
/// initializer and facade entry point. This file must compile; the test also exercises cheap paths.
@Suite("H.5 public client compilation")
struct PublicClientCompilationTests {
    @Test("Public value models, enums and initializers")
    func valueModels() throws {
        let profiles: [ColorSpaceProfile] = [.rec709SDR, .displayP3SDR, .rec2020HLG, .rec2020PQ, .dwgDI, .dwgLinear]
        _ = ColorSpaceProfile(primaries: .acesCG, transferFunction: .acesCCT, isSceneReferred: true, ycbcrMatrix: nil, range: .full)
        _ = ColorPrimaries.allCases + [.acesAP0, .dciP3]
        _ = TransferFunction.allCases
        let norm = InputNormalization(referenceWhiteNits: 203, hlgPeakNits: 1000, hlgSystemGamma: nil, inverseRenderingMode: .directDisplayLinear)
        let out = OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 100, toneMappingMode: .filmicRolloff)
        _ = OutputConfiguration.recommended(input: .rec2020HLG, output: .rec709SDR)
        let budget = DeviceBudget.forTier(.constrained)
        _ = DeviceBudget.detect()
        let strategy = StrategyConfiguration(evaluationBudget: 80, enableVision: false, enableAdvisorCritique: false, shotGroups: [[0, 1]],
                                             priorOverrides: [0: SceneSemanticPriors()], optimizeUserLUTIntensity: false,
                                             enableResidualLUT: true, deviceBudget: budget)
        let config = ColorPipelineConfiguration(inputProfile: nil, inputNormalization: norm, output: out, userLookLUT: nil, maxCLLPolicy: .omit,
                                                audioPolicy: .passthroughOrAAC, allowSDRFallback: true, strategy: strategy, inputChromaSiting: .left)
        _ = (config, profiles, AnalysisMode.fastStrided, StrategySelection.hybrid, ExportCodec.proRes4444, MaxCLLPolicy.twoPass)
        var g = GradeParameters.identity
        g.exposure = 0.5
        _ = g.clamped().interpolated(to: .identity, t: 0.5)
        let desc = LUTDescriptor(id: UUID(), size: 17, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero, domainMax: .one, shaper: .none,
                                 placement: .postPrimaryLook, outOfDomainBehavior: .clampWithDiagnostic, intensity: 1)
        let ref = LUTAssetReference(id: desc.id, relativePath: "luts/a.cube", sha256: String(repeating: "a", count: 64), descriptor: desc)
        _ = ReferenceInterpretation(inputProfile: nil, inputNormalization: norm, inputChromaSiting: nil, allowSDRFallback: false)
        let prov = TimelineProvenance(sourceSHA256: ref.sha256, firstPTS: MediaTimestamp(value: 0, timescale: 600), durationSeconds: 1,
                                      inputProfile: .rec709SDR, inputNormalization: norm, inputChromaSiting: .left, referenceSHA256: nil,
                                      referenceInterpretation: nil,
                                      evidence: [ValidationEvidence(shotID: 0, timeSeconds: 0, sourcePTS: MediaTimestamp(value: 0, timescale: 600),
                                                                    priors: SceneSemanticPriors(), exposureConfidence: 0.5, whiteBalanceConfidence: 0.5)])
        let tl = GradeTimeline.constant(.identity, provenance: prov)
        _ = try tl.renderState(at: 0.5)
        _ = ResidualProvenance(referenceSHA256: ref.sha256, lutSize: 17)
        _ = ResidualFingerprint.residualID(fingerprint: ref.sha256)
        _ = ProxyReference(index: 0, timestamp: MediaTimestamp(value: 0, timescale: 1), shotID: 0)
        _ = Diagnostic.make("validationCoverage", "x")
        _ = try CanonicalJSONEncoder().encode(tl)
        _ = try StrictJSONDecoding.decode(GradeTimeline.self, from: try CanonicalJSONEncoder().encode(tl))
        _ = AdvisorRequest(requestKind: "initial", shotId: 0,
                           telemetry: AdvisorTelemetry(p10DI: 0, p50DI: 0.4, p90DI: 0.8, castOklab: [0, 0], shadowNoise: 0, clipFraction: 0,
                                                       visionPriors: SceneSemanticPriors()), baselineGrade: .identity)
        _ = AdvisorResponse(sceneType: "day", darknessIntent: 0, coloredLightIntent: 0, highKeyIntent: 0, exposureEvidenceConfidence: 0,
                            illuminantEvidenceConfidence: 0, confidence: 0, suggestedDeltas: AdvisorDeltas(exposure: 0.1))
        _ = AdvisorCapabilities(supportsImages: true)
        _ = try RESTColorAdvisor(endpoint: URL(string: "https://example.invalid/advise")!)
        _ = CinematicLook.preset(named: "teal-orange")?.toLook()
    }

    @Test("Look interchange layer public surface")
    func lookSurface() throws {
        let spaces: [ColorSpace] = [.rec709, .sRGB, .displayP3, .rec2100PQ, .rec2100HLG, .acesCCT, .acesCC, .acesCG, .aces2065, .linearRec2020,
                                    .appleLog, .dwgDI, .dwgLinear]
        _ = spaces.map(\.cgColorSpace)
        let custom = ColorSpace(primaries: .custom(Chromaticities(redX: 0.64, redY: 0.33, greenX: 0.3, greenY: 0.6, blueX: 0.15, blueY: 0.06,
                                                                  whiteX: 0.3127, whiteY: 0.329)),
                                transfer: .gamma(2.2), range: .full, referred: .display, peakLuminance: nil)
        _ = try ColorSpace.conversion(from: .acesCG, to: .dwgDI, options: ConversionOptions(toneMapping: nil, adaptation: .cat02, gamutMapping: nil))
        let ops: [ColorOperation] = [.cdl(CDL()), .matrix(.identity), .curves(Curves()), .exposure(stops: 0), .whiteBalance(WhiteBalanceOp(temperature: 0, tint: 0)),
                                     .saturation(1), .contrast(ContrastOp(amount: 1)), .range(.videoToFull(bitDepth: 10)), .clamp(ClampOp(lower: 0, upper: 1)),
                                     .filmFade(FilmFade(amount: 0)), .splitTone(SplitTone()), .hueShaping([]), .primaryGrade(.identity),
                                     .transfer(.pq(referenceWhiteNits: 203), .decode), .gamut(from: .rec709, to: .rec2020, adaptation: .bradford),
                                     .gamutMap(.softCompression(threshold: 0.8, limit: 1.2, power: 1.2)), .blend(Blend(a: [], b: [], amount: 0)),
                                     .toneMap(.bt2390EETF(targetPeakNits: 100)), .toneMap(.bt2446MethodA(targetPeakNits: 1000)), .log(LogParameters())]
        let look = Look(id: "a", name: "b", inputSpace: .dwgDI, outputSpace: .dwgDI, operations: ops, metadata: LookMetadata())
        _ = look.validate()
        _ = look.evaluate(SIMD3<Float>(0.5, 0.5, 0.5))
        _ = try look.then(.identity(.dwgDI)).simplified()
        _ = try look.intensity(0.5)
        _ = try Look.mix(look, .identity(.dwgDI), amount: 0.5)
        _ = try Look(inputSpace: .dwgLinear, outputSpace: .dwgLinear, operations: [.exposure(stops: 1)]).inverted(options: InversionOptions(allowNumerical: false))
        _ = try Look.difference(look, .identity(.dwgDI), samples: 8)
        _ = try GradeParameters.identity.toLook().pipelineUserLUT(placement: .postPrimaryLook, size: 17, id: UUID())
        _ = LookSet(looks: [look])["a"]
        let exported = try LookExporter.export(look, as: .lookJSON)
        _ = try LookImporter.importLook(exported.data, format: .lookJSON, options: LookImportOptions(inputSpace: .dwgDI))
        _ = LookImporter.detectFormat(exported.data)
        _ = LookExporter.fidelity(of: look, as: .cube)
        _ = custom
    }

    @Test("GPU, Core Image and AVFoundation public entry points")
    func gpuSurface() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let library = try LookShaderLibrary(device: device)
        let compiled = try LookCompiler.compile(.identity(.sRGB), library: library,
                                                options: LookCompileOptions(strategy: .analytic, lutSize: 33, videoSurfaces: false))
        _ = compiled.updating(look: .identity(.sRGB))
        _ = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4)).applying(compiled)
        _ = LookRenderOptions(strictColorSpace: true, defaultChromaSiting: .left)
        _ = HDRStatistics.merge(.empty, FrameStats(maxRGBNits: 1, averageMaxRGBNits: 1, pixelCount: 1, histogram: Array(repeating: 0, count: HDRStatistics.histogramBins)))
        let grading: (AVAsset, MTLDevice, @escaping @Sendable (CMTime) -> CompiledLook?) async throws -> AVVideoComposition = AVVideoComposition.grading
        _ = grading
        let pipeline = AutoColorPipeline(lutAssetRoot: FileManager.default.temporaryDirectory)
        let make: (AVAsset, GradeTimeline, ColorPipelineConfiguration) async throws -> AVVideoComposition = pipeline.makeVideoComposition
        _ = make
        _ = MetalVideoCompositor()
    }
}
