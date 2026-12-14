@testable import AutoColorCore
import Foundation
import simd
import Testing

@Suite("C.1 LUTs")
struct LUTTests {
    @Test("Identity LUT interpolates exactly, including domain max")
    func identityLUT() throws {
        let lut = try LUT3D.generate(size: 17) { $0 }
        for v in [SIMD3<Double>(0, 0, 0), SIMD3(1, 1, 1), SIMD3(0.3, 0.7, 0.1), SIMD3(0.5, 0.5, 0.5), SIMD3(0.99, 0.01, 0.5)] {
            #expect(simd_length(lut.sample(v) - v) < 1e-6)
        }
        #expect(simd_length(lut.sample(SIMD3(2, -1, 0.5)) - SIMD3(1, 0, 0.5)) < 1e-6, "clamped to domain")
        #expect(lut.inDomain(SIMD3(0.5, 0.5, 0.5)) && !lut.inDomain(SIMD3(1.1, 0, 0)))
    }

    @Test("Tetrahedral reproduces linear functions on a custom domain")
    func linearFunction() throws {
        let lut = try LUT3D.generate(size: 33, domainMin: SIMD3(-0.25, -0.25, -0.25), domainMax: SIMD3(1.25, 1.25, 1.25)) {
            SIMD3($0.x * 0.5 + $0.y * 0.2, $0.y - $0.z, 0.1 + $0.z)
        }
        let v = SIMD3<Double>(0.123, 0.987, -0.1)
        let e = SIMD3(v.x * 0.5 + v.y * 0.2, v.y - v.z, 0.1 + v.z)
        #expect(simd_length(lut.sample(v) - e) < 1e-6)
    }

    @Test(".cube round trip and canonical format")
    func cubeRoundTrip() throws {
        let lut = try LUT3D.generate(size: 17, title: "AutoColorKit test") { SIMD3($0.z, $0.x, $0.y) }
        let text = CubeFile.write(lut)
        #expect(text.hasPrefix("TITLE \"AutoColorKit test\"\nLUT_3D_SIZE 17\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n"))
        let parsed = try CubeFile.parse(text)
        #expect(parsed == lut)
        #expect(CubeFile.write(parsed) == text)
        let withComments = "# comment\nLUT_3D_SIZE 17\n" + text.split(separator: "\n").dropFirst(4).joined(separator: "\n") + "\n"
        #expect(try CubeFile.parse(withComments).table == lut.table)
    }

    @Test("Unsupported .cube forms throw", arguments: [
        "LUT_1D_SIZE 17\n", "LUT_3D_SIZE 20\n", "LUT_3D_SIZE 17\n0 0 0\n", "LUT_3D_SIZE 17\nLUT_3D_SIZE 17\n",
        "LUT_3D_SIZE 17\nFOO 1 2 3 4\n", "LUT_3D_SIZE 17\nDOMAIN_MIN 1 1 1\nDOMAIN_MAX 0 0 0\n", "0 0 0\n",
        "LUT_3D_SIZE 17\nDOMAIN_MIN 0 0 nan\n", "LUT_3D_INPUT_RANGE 0 1\n",
    ])
    func unsupported(text: String) {
        #expect(throws: AutoColorError.self) { try CubeFile.parse(text) }
    }

    @Test("Descriptor validation")
    func descriptors() throws {
        let ok = LUTDescriptor(id: UUID(), size: 33, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero, domainMax: .one,
                               shaper: .none, placement: .postPrimaryLook, outOfDomainBehavior: .preserveInput, intensity: 1)
        try ok.validate()
        var bad = ok
        bad.size = 20
        #expect(throws: AutoColorError.self) { try bad.validate() }
        bad = ok
        bad.inputProfile = .rec709SDR
        bad.outputProfile = .rec709SDR
        #expect(throws: AutoColorError.self) { try bad.validate() }
        bad = ok
        bad.placement = .completeOutputTransform
        bad.outputProfile = .rec709SDR
        bad.outOfDomainBehavior = .reject
        bad.intensity = 0.5
        #expect(throws: AutoColorError.duplicateOutputTransform) { try bad.validate() }
        #expect(throws: AutoColorError.self) { try LUT3D(size: 17, table: []) }
    }

    @Test("LUT asset store verifies hashes and paths")
    func assetStore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LUTAssetStore(root: root)
        let look = try CinematicLook.warmFilm.makeLUT(size: 17)
        let ref = try store.save(look)
        #expect(ref.sha256.count == 64 && ref.relativePath.hasPrefix("luts/"))
        #expect(try store.load(ref).lut == look.lut)
        var tampered = ref
        tampered.sha256 = String(repeating: "0", count: 64)
        #expect(throws: AutoColorError.self) { try store.load(tampered) }
        tampered = ref
        tampered.relativePath = "../evil.cube"
        #expect(throws: AutoColorError.self) { try store.load(tampered) }
        tampered.relativePath = "luts/missing.cube"
        tampered.sha256 = ref.sha256
        #expect(throws: AutoColorError.self) { try store.load(tampered) }
    }

    @Test("Cinematic look presets")
    func cinematicLook() throws {
        #expect(CinematicLook.preset(named: "teal-orange") == .tealOrange)
        #expect(CinematicLook.preset(named: "noir") == .coolNoir)
        #expect(CinematicLook.preset(named: "film") == .warmFilm)
        #expect(CinematicLook.preset(named: "nope") == nil)
        var off = CinematicLook.tealOrange
        off.strength = 0
        let v = SIMD3<Double>(0.4, 0.3, 0.2)
        #expect(simd_length(off.apply(di: v) - v) < 1e-12)
        let look = CinematicLook.tealOrange
        // Shadows move toward teal (blue > red), highlights toward warm (red > blue).
        let shadow = PrimaryGrade.decodeDI(look.apply(di: SIMD3(repeating: 0.2)))
        #expect(shadow.z > shadow.x)
        let high = PrimaryGrade.decodeDI(look.apply(di: SIMD3(repeating: 0.5)))
        #expect(high.x > high.z)
        #expect(look.toneDI(0.5) > 0.5 - 1e-9 && look.toneDI(0.0) > 0)
        var bad = look
        bad.contrast = 5
        #expect(throws: AutoColorError.self) { try bad.makeLUT() }
        #expect(look.apply(di: .zero) == .zero)
    }

    /// Oklab (L, a, b) of a look applied to a DI value.
    private func lab(_ look: CinematicLook, _ di: SIMD3<Double>) -> SIMD3<Double> {
        Oklab.fromDWG(PrimaryGrade.decodeDI(look.apply(di: di)))
    }

    @Test("Cinematic look presets have distinct color characters")
    func presetsAreDistinct() {
        let greys = [0.2, 0.35, 0.5].map { SIMD3<Double>(repeating: $0) }
        // Warm film: neutrals are warm (b > 0) in shadows and highlights, unlike teal-orange's teal shadows.
        for g in greys {
            #expect(lab(.warmFilm, g).z > 0.008, "warm-film neutral \(g.x) should be warm")
            #expect(lab(.warmFilm, g).z > lab(.tealOrange, g).z + 0.008)
        }
        // Cool noir: neutrals lean blue and colorful input loses most of its chroma.
        for g in greys { #expect(lab(.coolNoir, g).z < -0.004, "cool-noir neutral \(g.x) should be cool") }
        let colorful = SIMD3<Double>(0.55, 0.35, 0.25)
        func chroma(_ l: SIMD3<Double>) -> Double { (l.y * l.y + l.z * l.z).squareRoot() }
        #expect(chroma(lab(.coolNoir, colorful)) < 0.7 * chroma(lab(.tealOrange, colorful)))
        // Every pair differs by a clearly visible amount on average (Oklab ΔE > 0.02).
        let probes = greys + [colorful, SIMD3(0.3, 0.45, 0.3), SIMD3(0.3, 0.35, 0.5)]
        let presets: [CinematicLook] = [.tealOrange, .warmFilm, .coolNoir]
        for i in 0..<presets.count {
            for j in (i + 1)..<presets.count {
                let mean = probes.map { simd_length(lab(presets[i], $0) - lab(presets[j], $0)) }.reduce(0, +) / Double(probes.count)
                #expect(mean > 0.02, "presets \(i) and \(j) differ by only \(mean)")
            }
        }
    }

    @Test("Cinematic look rejects out-of-range tints")
    func lookTintValidation() {
        var look = CinematicLook.warmFilm
        look.globalTint = SIMD2(0.5, 0)
        #expect(throws: AutoColorError.self) { try look.validate() }
        look = .coolNoir
        look.globalSaturation = 3
        #expect(throws: AutoColorError.self) { try look.validate() }
    }
}

@Suite("G.3 Timeline")
struct TimelineTests {
    static let prov = TimelineProvenance(sourceSHA256: String(repeating: "a", count: 64), durationSeconds: 10,
                                         inputProfile: .rec709SDR, inputNormalization: InputNormalization())
    static let refHash = String(repeating: "c", count: 64)
    static let refProv = TimelineProvenance(sourceSHA256: String(repeating: "a", count: 64), durationSeconds: 10,
                                            inputProfile: .rec709SDR, inputNormalization: InputNormalization(),
                                            referenceSHA256: refHash, referenceInterpretation: ReferenceInterpretation())

    static func p(_ e: Float) -> GradeParameters {
        var g = GradeParameters.identity
        g.exposure = e
        return g
    }

    static var twoShot: GradeTimeline {
        GradeTimeline(keyframes: [GradeKeyframe(shotID: 0, timeSeconds: 1, parameters: p(0)),
                                  GradeKeyframe(shotID: 0, timeSeconds: 3, parameters: p(1)),
                                  GradeKeyframe(shotID: 1, timeSeconds: 7, parameters: p(-1))],
                      shotBoundaries: [ShotBoundary(kind: .hardCut, startSeconds: 5, endSeconds: 5, outgoingShotID: 0, incomingShotID: 1)],
                      shots: [ShotRange(id: 0, startSeconds: 0, endSeconds: 5), ShotRange(id: 1, startSeconds: 5, endSeconds: 10)],
                      provenance: prov)
    }

    @Test("Interpolation within shots, hold at ends, hard reset at cut")
    func evaluate() throws {
        let t = Self.twoShot
        #expect(try t.evaluate(at: 0).exposure == 0)
        #expect(try t.evaluate(at: 2).exposure == 0.5)
        #expect(try t.evaluate(at: 4.999).exposure == 1)
        #expect(try t.evaluate(at: 5).exposure == -1, "cut timestamp selects incoming shot")
        #expect(try t.evaluate(at: 10).exposure == -1)
        #expect(throws: AutoColorError.self) { try t.evaluate(at: 10.5) }
        #expect(throws: AutoColorError.self) { try t.evaluate(at: -1) }
        #expect(!t.isStatic)
        #expect(GradeTimeline.constant(.identity, provenance: Self.prov).isStatic)
    }

    @Test("Baked dissolve blends parameters and residual IDs")
    func dissolve() throws {
        let a = UUID(), b = UUID()
        let desc = LUTDescriptor(id: a, size: 17, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero, domainMax: .one,
                                 shaper: .none, placement: .postPrimaryLook, outOfDomainBehavior: .preserveInput, intensity: 1)
        let ref = LUTAssetReference(id: a, relativePath: "luts/a.cube", sha256: String(repeating: "b", count: 64), descriptor: desc)
        var ref2 = ref
        ref2.id = b
        let t = GradeTimeline(keyframes: [GradeKeyframe(shotID: 0, timeSeconds: 1, parameters: Self.p(0)),
                                          GradeKeyframe(shotID: 1, timeSeconds: 8, parameters: Self.p(2))],
                              shotBoundaries: [ShotBoundary(kind: .dissolve, startSeconds: 4, endSeconds: 6, outgoingShotID: 0, incomingShotID: 1)],
                              shots: [ShotRange(id: 0, startSeconds: 0, endSeconds: 4), ShotRange(id: 1, startSeconds: 6, endSeconds: 10)],
                              residualLUTs: [a: ref, b: ref2], shotResidualLUTMap: [0: a, 1: b],
                              residualGradeFingerprints: [0: String(repeating: "d", count: 64), 1: String(repeating: "e", count: 64)],
                              provenance: Self.refProv,
                              residualProvenance: [0: ResidualProvenance(referenceSHA256: Self.refHash, lutSize: 17),
                                                   1: ResidualProvenance(referenceSHA256: Self.refHash, lutSize: 17)])
        let s = try t.renderState(at: 5)
        #expect(s.parameters.exposure == 1 && s.residualMix == 0.5 && s.leftResidualLUT == a && s.rightResidualLUT == b)
        let data = try CanonicalJSONEncoder().encode(t)
        let back = try JSONDecoder().decode(GradeTimeline.self, from: data)
        #expect(back == t)
        #expect(try CanonicalJSONEncoder().encode(back) == data)
    }

    @Test("Schema and structural validation")
    func validation() throws {
        var json = String(data: try CanonicalJSONEncoder().encode(Self.twoShot), encoding: .utf8)!
        json = json.replacingOccurrences(of: "\"schemaVersion\":1,\"shotBoundaries\"", with: "\"schemaVersion\":2,\"shotBoundaries\"")
        #expect(throws: (any Error).self) { try JSONDecoder().decode(GradeTimeline.self, from: Data(json.utf8)) }
        var t = Self.twoShot
        t.keyframes.removeLast()
        #expect(throws: AutoColorError.self) { try t.validate() }
        t = Self.twoShot
        t.keyframes.append(GradeKeyframe(shotID: 0, timeSeconds: 1, parameters: .identity))
        #expect(throws: AutoColorError.self) { try t.validate() }
        t = Self.twoShot
        t.shotResidualLUTMap = [0: UUID()]
        #expect(throws: AutoColorError.self) { try t.validate() }
    }
}

@Suite("Configuration validation (G.1)")
struct ConfigurationTests {
    @Test("Profiles and output configurations")
    func profiles() throws {
        #expect(throws: AutoColorError.self) {
            try ColorSpaceProfile(primaries: .rec709, transferFunction: .pq, isSceneReferred: false, ycbcrMatrix: nil, range: .full).validate(role: .input)
        }
        #expect(throws: AutoColorError.self) {
            try ColorSpaceProfile(primaries: .dwg, transferFunction: .davinciIntermediate, isSceneReferred: false, ycbcrMatrix: nil, range: .full).validate(role: .input)
        }
        #expect(throws: AutoColorError.self) { try ColorSpaceProfile.dwgDI.validate(role: .output) }
        #expect(throws: AutoColorError.self) {
            try ColorSpaceProfile(primaries: .arriWideGamut3, transferFunction: .arriLogC3, isSceneReferred: true, ycbcrMatrix: nil, range: .full).validate(role: .input)
        }
        try ColorSpaceProfile(primaries: .arriWideGamut3, transferFunction: .arriLogC3, isSceneReferred: true, ycbcrMatrix: nil, range: .full,
                              cameraVariant: .arriEI800).validate(role: .input)
        #expect(throws: AutoColorError.self) { try ColorSpaceProfile.rec709SDR.validate(role: .lookLUT) }
        var out = OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 200, toneMappingMode: .filmicRolloff)
        #expect(throws: AutoColorError.self) { try out.validate() }
        out = OutputConfiguration(profile: .rec2020PQ, referenceWhiteNits: 203, peakNits: 20000, toneMappingMode: .filmicRolloff)
        #expect(throws: AutoColorError.self) { try out.validate() }
        out = OutputConfiguration(profile: .rec2020PQ, referenceWhiteNits: 203, peakNits: 100, toneMappingMode: .filmicRolloff)
        #expect(throws: AutoColorError.self) { try out.validate() }
        out = OutputConfiguration(profile: .rec2020HLG, referenceWhiteNits: 203, peakNits: 1000, toneMappingMode: .filmicRolloff, hlgSystemGamma: 2)
        #expect(throws: AutoColorError.self) { try out.validate() }
        #expect(throws: AutoColorError.self) { try InputNormalization(referenceWhiteNits: 0).validate() }
        #expect(throws: AutoColorError.self) { try InputNormalization(hlgSystemGamma: 0.5).validate() }
        #expect(throws: AutoColorError.self) { try InputNormalization(hlgPeakNits: 20000).validate() }
    }

    @Test("Pipeline configuration rules")
    func pipeline() throws {
        let sdr = OutputConfiguration.recommended(input: .rec2020HLG, output: .rec709SDR)
        try ColorPipelineConfiguration(output: sdr).validate()
        #expect(throws: AutoColorError.self) { try ColorPipelineConfiguration(output: sdr, maxCLLPolicy: .twoPass).validate() }
        #expect(throws: AutoColorError.self) {
            try ColorPipelineConfiguration(output: sdr, strategy: StrategyConfiguration(evaluationBudget: 10)).validate()
        }
        let budgets = [DeviceBudget.detect(physicalMemory: 4 << 30), .detect(physicalMemory: 16 << 30), .detect(physicalMemory: 64 << 30)]
        #expect(budgets.map(\.tier) == [.constrained, .standard, .high])
        #expect(budgets[0].maxInFlightFrames == 1 && budgets[0].defaultLUTSize == 17)
    }

    @Test("Value models")
    func values() {
        let a = MediaTimestamp(value: 1, timescale: 24), b = MediaTimestamp(value: 999, timescale: 24000)
        #expect(b < a && !(a < b))
        #expect(abs(a.seconds - 1.0 / 24) < 1e-12)
        let pr = SceneSemanticPriors(darknessIntent: 2, coloredLightIntent: -1, highKeyIntent: .nan).clamped()
        #expect(pr.darknessIntent == 1 && pr.coloredLightIntent == 0 && pr.highKeyIntent == 0)
        let d = Diagnostic.make("fallbackToIdentity", shotID: 1, "x")
        #expect(d.severity == .warning)
        #expect(PercentileSummary.empty.values.count == 10)
        for e in [AutoColorError.cancelled, .staleResidualLUT, .duplicateOutputTransform, .nonStaticTimelineForLUTExport,
                  .unsupportedPixelFormat(1), .lutDomainViolation(min: .zero, max: .one), .validationFailed("v"),
                  .unsupportedComposition("c"), .unsupportedProfile("p"), .ambiguousInputMetadata("a"), .unsupportedLUTFormat("l"),
                  .unsupportedAudioTrack("a"), .encoderUnavailable("e"), .shaderCompilationFailed("s"), .memoryBudgetExceeded("m"),
                  .invalidConfiguration("i")] {
            #expect(e.errorDescription?.isEmpty == false)
        }
    }
}
