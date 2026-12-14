@testable import AutoColorCore
import Foundation
import simd
import AutoColorTestSupport
import Testing

@Suite("L1 ColorSpace and conversions")
struct ColorSpaceTests {
    @Test("SDR↔HDR and scene↔display conversions require an explicit tone mapping operator")
    func toneMappingRequired() throws {
        #expect(throws: LookError.self) { try ColorSpace.conversion(from: .rec2100PQ, to: .rec709) }
        #expect(throws: LookError.self) { try ColorSpace.conversion(from: .acesCG, to: .sRGB) }
        #expect(throws: LookError.self) { try ColorSpace.conversion(from: .rec709, to: .rec2100HLG) }
        let ok = try ColorSpace.conversion(from: .rec2100PQ, to: .rec709, options: ConversionOptions(toneMapping: .filmicRolloff(referenceWhiteNits: 100, peakNits: 100)))
        #expect(ok.contains { if case .toneMap = $0 { return true }; return false })
        // Same dynamic range: no tone mapping needed.
        #expect(try ColorSpace.conversion(from: .acesCG, to: .dwgDI).count == 2)
        #expect(try ColorSpace.conversion(from: .sRGB, to: .displayP3).count == 3)
    }

    @Test("Named-primaries gamut ops match the pipeline DWG hub matrices exactly")
    func gamutParity() {
        for p in ColorPrimaries.allCases {
            let m = ColorMatrices.conversion(from: .named(p), to: .dwg, adaptation: .bradford)
            let ref = ColorMatrices.toDWG(p)
            for i in 0..<3 { for j in 0..<3 { #expect(abs(m[i][j] - ref[i][j]) < 1e-12) } }
        }
    }

    @Test("Custom chromaticities reproduce published matrices and adaptation maps whites")
    func chromaticities() {
        let m = ColorMatrices.npm(Chromaticities.of(.rec709))
        let ref = ColorMatrices.rgbToXYZ(.rec709)
        for i in 0..<3 { for j in 0..<3 { #expect(abs(m[i][j] - ref[i][j]) < 1e-4) } }
        for method in [ChromaticAdaptation.bradford, .cat02, .vonKries] {
            let cat = ColorMatrices.adaptation(from: ColorMatrices.d60XYZ, to: ColorMatrices.d65XYZ, method: method)
            #expect(simd_length(cat * ColorMatrices.d60XYZ - ColorMatrices.d65XYZ) < 1e-9)
        }
        // AP0 white → DWG white.
        let w = ColorMatrices.toDWG(.acesAP0) * SIMD3(1, 1, 1)
        #expect(simd_length(w - SIMD3(1, 1, 1)) < 2e-3)
        let custom = Primaries.custom(Chromaticities.of(.displayP3))
        let a = ColorMatrices.conversion(from: custom, to: .rec709, adaptation: .bradford) * SIMD3(0.2, 0.5, 0.7)
        let b = ColorMatrices.conversion(from: .displayP3, to: .rec709, adaptation: .bradford) * SIMD3(0.2, 0.5, 0.7)
        #expect(simd_length(a - b) < 2e-4)
    }

    @Test("ACEScc / ACEScct published anchors and round trips")
    func acesLog() {
        #expect(abs(Transfer.encodeACEScct(0.18) - 0.4135884) < 1e-6)
        #expect(abs(Transfer.encodeACEScc(0.18) - 0.4135884) < 1e-6)
        #expect(abs(Transfer.encodeACEScct(0) - 0.0729055341958355) < 1e-12)
        for l in [0.0, 0.001, 0.0078125, 0.18, 1, 16, 100] {
            #expect(abs(Transfer.decodeACEScct(Transfer.encodeACEScct(l)) - l) < 1e-9 * max(1, l))
            if l > 0 { #expect(abs(Transfer.decodeACEScc(Transfer.encodeACEScc(l)) - l) < 1e-9 * max(1, l)) }
        }
    }

    @Test("Range conversion: 10-bit video black/white map to 0/1")
    func rangeConversion() {
        #expect(abs(Transfer.videoToFull(64.0 / 1023, bitDepth: 10)) < 1e-12)
        #expect(abs(Transfer.videoToFull(940.0 / 1023, bitDepth: 10) - 1) < 1e-12)
        #expect(abs(Transfer.videoToFull(16.0 / 255, bitDepth: 8)) < 1e-12)
        #expect(abs(Transfer.fullToVideo(1, bitDepth: 12) - 3760.0 / 4095) < 1e-12)
        let l = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.range(.videoToFull(bitDepth: 10)), .range(.fullToVideo(bitDepth: 10))])
        #expect(simd_length(l.evaluateDouble(SIMD3(0.3, 0.6, 0.9)) - SIMD3(0.3, 0.6, 0.9)) < 1e-6)
    }

    @Test("ColorSpaceProfile, CGColorSpace and CVImageBuffer bridges")
    func bridges() throws {
        #expect(ColorSpace(profile: .dwgDI) == .dwgDI)
        #expect(ColorSpace.dwgDI.profile == .dwgDI)
        #expect(ColorSpace(profile: .rec2020PQ).matchesEncoding(.rec2100PQ))
        for s in [ColorSpace.sRGB, .displayP3, .rec2100PQ, .rec2100HLG, .linearRec2020, .acesCG] {
            let cg = try #require(s.cgColorSpace)
            #expect(ColorSpace(cgColorSpace: cg)?.matchesEncoding(s) == true)
        }
        for s in [ColorSpace.rec709, .sRGB, .rec2100PQ, .rec2100HLG] {
            let a = try #require(s.imageBufferAttachments)
            #expect(ColorSpace(imageBufferAttachments: a)?.matchesEncoding(s) == true)
        }
        #expect(ColorSpace(imageBufferAttachments: [:]) == nil)
    }
}

@Suite("L1 Look model")
struct LookModelTests {
    @Test(".look.json round trip is exact and canonical bytes are stable for every operation")
    func codableRoundTrip() throws {
        for op in LookProbes.everyOperation {
            let look = Look(id: "x", name: op.tag, inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [op])
            let data = try CanonicalJSONEncoder().encode(look)
            let back = try StrictJSONDecoding.decode(Look.self, from: data, supportedSchemaVersions: Look.supportedSchemaVersions)
            #expect(back == look, "round trip \(op.tag)")
            #expect(try CanonicalJSONEncoder().encode(back) == data)
            #expect(String(data: data, encoding: .utf8)!.contains("\"op\":\"\(op.tag)\""))
        }
    }

    @Test("Strict decoding rejects unknown keys, unknown ops and future schema versions")
    func strictDecoding() throws {
        let look = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.exposure(stops: 1)])
        let json = try CanonicalJSONEncoder().encodeToString(look)
        let extraKey = json.replacingOccurrences(of: "\"stops\":1", with: "\"stops\":1,\"bogus\":2")
        #expect(throws: (any Error).self) { try StrictJSONDecoding.decode(Look.self, from: Data(extraKey.utf8)) }
        let badOp = json.replacingOccurrences(of: "\"op\":\"exposure\"", with: "\"op\":\"wat\"")
        #expect(throws: (any Error).self) { try StrictJSONDecoding.decode(Look.self, from: Data(badOp.utf8)) }
        let v2 = json.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2")
        #expect(throws: (any Error).self) { try StrictJSONDecoding.decode(Look.self, from: Data(v2.utf8)) }
        #expect(try StrictJSONDecoding.decode(Look.self, from: Data(json.utf8)) == look)
    }

    @Test("Identical looks serialize to identical bytes")
    func canonicalBytes() throws {
        let a = CinematicLook.tealOrange.toLook()
        let b = CinematicLook.tealOrange.toLook()
        #expect(try CanonicalJSONEncoder().encode(a) == CanonicalJSONEncoder().encode(b))
    }

    @Test("then inserts conversions; simplified preserves evaluation")
    func composition() throws {
        let a = Look(inputSpace: .acesCG, outputSpace: .acesCG, operations: [.exposure(stops: 0.5)])
        let b = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.saturation(1.1)])
        let ab = try a.then(b)
        #expect(ab.operations.count == 1 + 2 + 1)
        #expect(throws: LookError.self) { try a.then(Look.identity(.rec709)) }
        let messy = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [
            .exposure(stops: 0), .transfer(.standard(.davinciIntermediate), .decode), .exposure(stops: 0.25), .exposure(stops: 0.25),
            .transfer(.standard(.davinciIntermediate), .encode), .saturation(1), .blend(Blend(a: [], b: [.saturation(2)], amount: 0)),
            .gamut(from: .dwg, to: .rec709, adaptation: .bradford), .gamut(from: .rec709, to: .dwg, adaptation: .bradford),
        ])
        let s = messy.simplified()
        #expect(s.operations.count == 3)
        for v in LookProbes.unit { #expect(simd_length(s.evaluateDouble(v) - messy.evaluateDouble(v)) < 1e-6) }
    }

    @Test("validate reports space misuse and passes clean looks")
    func validation() {
        #expect(CinematicLook.tealOrange.toLook().validate().isEmpty)
        #expect(GradeParameters.identity.toLook().validate().isEmpty)
        let bad = Look(inputSpace: .rec709, outputSpace: .rec709, operations: [.primaryGrade(.identity)])
        #expect(bad.validate().contains { $0.code == "requiresDWGDI" })
        let wrongEnd = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.transfer(.standard(.davinciIntermediate), .decode)])
        #expect(wrongEnd.validate().contains { $0.code == "outputSpaceMismatch" })
    }

    @Test("Baking reports small error for smooth looks and uses shapers for HDR input")
    func baking() throws {
        let look = CinematicLook.tealOrange.toLook()
        let b = try look.baked(size: 33)
        // The reported error is honest: no independent probe exceeds it (saturated DWG corners are steep in Oklab).
        #expect(b.maxError.isFinite && b.meanError <= b.maxError)
        for v in LookProbes.unit {
            #expect(simd_reduce_max(simd_abs(b.lut.sample(v) - look.evaluateDouble(v))) <= Double(b.maxError) * 1.5)
        }
        // Near-neutral, real-image colors are reproduced accurately.
        for v in LookProbes.unit.map({ SIMD3<Double>(repeating: 0.35) + ($0 - 0.5) * 0.12 }) {
            #expect(simd_reduce_max(simd_abs(b.lut.sample(v) - look.evaluateDouble(v))) < 0.01)
        }
        let hdr = Look(inputSpace: .dwgLinear, outputSpace: .dwgLinear, operations: [.toneMap(.filmicRolloff(referenceWhiteNits: 100, peakNits: 100))])
        let shaped = try hdr.baked(size: 33, shaper: try Look.logShaper(maxValue: 64))
        #expect(shaped.maxError.isFinite && shaped.meanError <= shaped.maxError)
        for y in [0.01, 0.18, 1.0, 4.0, 16.0] {
            let g = SIMD3<Double>(repeating: y)
            #expect(simd_length(shaped.lut.sample(g) - hdr.evaluateDouble(g)) < 0.01)
        }
        let x = SIMD3<Double>(8, 4, 2)
        #expect(simd_length(shaped.lut.sample(x) - hdr.evaluateDouble(x)) < 0.02)
    }

    @Test("Curves: interpolation modes pass through control points; monotone stays monotone")
    func curves() throws {
        let pts: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(0.25, 0.4), SIMD2(0.5, 0.45), SIMD2(1, 1)]
        for mode in [CurveInterpolation.monotoneCubicHermite, .naturalCubicSpline, .linear] {
            let s = try #require(CurveSpline(points: pts, interpolation: mode))
            for p in pts { #expect(abs(s.evaluate(Double(p.x)) - Double(p.y)) < 1e-12) }
        }
        let mono = try #require(CurveSpline(points: pts, interpolation: .monotoneCubicHermite))
        var prev = -1.0
        for i in 0...200 {
            let y = mono.evaluate(Double(i) / 200)
            #expect(y >= prev - 1e-12)
            prev = y
        }
        #expect(throws: LookError.self) { try ColorOperation.curves(Curves(master: [SIMD2(0.5, 0), SIMD2(0.2, 1)])).validate() }
    }

    @Test("CDL ASC semantics")
    func cdl() {
        let c = CDL(slope: SIMD3(2, 1, 1), offset: SIMD3(0, 0.1, 0), power: SIMD3(1, 1, 2), saturation: 1, style: .clamping)
        let v = LookMath.cdl(SIMD3(0.6, 0.5, 0.5), c)
        #expect(abs(v.x - 1) < 1e-6 && abs(v.y - 0.6) < 1e-6 && abs(v.z - 0.25) < 1e-6)
        let nc = CDL(power: SIMD3(repeating: 2), style: .noClamp)
        #expect(LookMath.cdl(SIMD3(-0.5, 0.5, 2), nc) == SIMD3(-0.5, 0.25, 4))
    }

    @Test("CinematicLook evolves onto creative ops and keeps its presets")
    func cinematic() throws {
        let look = CinematicLook.tealOrange
        let l = look.toLook()
        #expect(l.operations.map(\.tag) == ["filmFade", "hueShaping", "splitTone"])
        var half = look
        half.strength = 0.5
        #expect(half.toLook().operations.first?.tag == "blend")
        let cube = try look.exportCubeString(size: 17, id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        #expect(cube.hasPrefix("TITLE"))
        let composed = try CinematicLook.compose([.warmFilm, .coolNoir], size: 17)
        let v = SIMD3<Double>(0.4, 0.35, 0.3)
        let expect = CinematicLook.coolNoir.apply(di: CinematicLook.warmFilm.apply(di: v))
        #expect(simd_length(composed.lut.sample(v) - expect) < 0.01)
        var g = GradeParameters.identity
        g.exposure = 0.5
        let fg = try CinematicLook.fromGrade(g, look: look, size: 17)
        let pg = PrimaryGrade(g).applyToDI(PrimaryGrade.decodeDI(v))
        #expect(simd_length(fg.lut.sample(v) - look.apply(di: pg)) < 0.01)
    }

    @Test("Every operation is deterministic and finite on probes")
    func everyOpFinite() {
        for op in LookProbes.everyOperation {
            let chain = PreparedChain([op])
            for v in LookProbes.unit {
                let a = chain.apply(v), b = chain.apply(v)
                #expect(a == b && a.isFinite, "\(op.tag)")
            }
        }
    }
}

/// Bridge parity (UPDATES §0.2 item 5): timeline looks match `CPURenderPipeline` at keyframes, mid-dissolve and
/// shot boundaries within F.1 Core tolerance.
@Suite("L1 bridge parity")
struct BridgeParityTests {
    static let refHash = String(repeating: "c", count: 64)

    static func grade(_ e: Float, _ t: Float, _ c: Float) -> GradeParameters {
        var g = GradeParameters.identity
        g.exposure = e
        g.temperature = t
        g.contrast = c
        g.saturation = 1.1
        g.shadows = 0.1
        return g
    }

    static func residual(_ k: Double) throws -> LUT3D {
        try LUT3D.generate(size: 17) { v in v + SIMD3(0.02 * k, -0.01 * k, 0.015 * k) * (v * (SIMD3(repeating: 1) - v)) * 4 }
    }

    static let provenance = TimelineProvenance(sourceSHA256: String(repeating: "a", count: 64), durationSeconds: 10,
                                               inputProfile: .rec709SDR, inputNormalization: InputNormalization(),
                                               referenceSHA256: refHash, referenceInterpretation: ReferenceInterpretation())

    /// identity, two-shot and dissolve fixtures (P1 canonical set).
    static func fixtures() throws -> [(String, GradeTimeline, [UUID: LUT3D])] {
        let identity = GradeTimeline.constant(.identity, provenance: provenance)
        let twoShot = GradeTimeline(
            keyframes: [GradeKeyframe(shotID: 0, timeSeconds: 1, parameters: grade(0.3, 0.1, 1.1)),
                        GradeKeyframe(shotID: 0, timeSeconds: 4, parameters: grade(-0.2, 0.2, 1.0)),
                        GradeKeyframe(shotID: 1, timeSeconds: 7, parameters: grade(0.5, -0.3, 1.2))],
            shotBoundaries: [ShotBoundary(kind: .hardCut, startSeconds: 5, endSeconds: 5, outgoingShotID: 0, incomingShotID: 1)],
            shots: [ShotRange(id: 0, startSeconds: 0, endSeconds: 5), ShotRange(id: 1, startSeconds: 5, endSeconds: 10)],
            provenance: provenance)
        let a = UUID(uuidString: "00000000-0000-0000-0000-0000000000a1")!, b = UUID(uuidString: "00000000-0000-0000-0000-0000000000b2")!
        let desc = LUTDescriptor(id: a, size: 17, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero, domainMax: .one,
                                 shaper: .none, placement: .postPrimaryLook, outOfDomainBehavior: .preserveInput, intensity: 1)
        var descB = desc
        descB.id = b
        let refA = LUTAssetReference(id: a, relativePath: "luts/a.cube", sha256: String(repeating: "b", count: 64), descriptor: desc)
        let refB = LUTAssetReference(id: b, relativePath: "luts/b.cube", sha256: String(repeating: "b", count: 64), descriptor: descB)
        let dissolve = GradeTimeline(
            keyframes: [GradeKeyframe(shotID: 0, timeSeconds: 1, parameters: grade(0.2, 0, 1.05)),
                        GradeKeyframe(shotID: 1, timeSeconds: 8, parameters: grade(-0.4, 0.3, 1.15))],
            shotBoundaries: [ShotBoundary(kind: .dissolve, startSeconds: 4, endSeconds: 6, outgoingShotID: 0, incomingShotID: 1)],
            shots: [ShotRange(id: 0, startSeconds: 0, endSeconds: 4), ShotRange(id: 1, startSeconds: 6, endSeconds: 10)],
            residualLUTs: [a: refA, b: refB], shotResidualLUTMap: [0: a, 1: b],
            residualGradeFingerprints: [0: String(repeating: "d", count: 64), 1: String(repeating: "e", count: 64)],
            provenance: provenance,
            residualProvenance: [0: ResidualProvenance(referenceSHA256: refHash, lutSize: 17), 1: ResidualProvenance(referenceSHA256: refHash, lutSize: 17)])
        return [("identity", identity, [:]), ("two-shot", twoShot, [:]), ("dissolve", dissolve, [a: try residual(1), b: try residual(-1)])]
    }

    static let times = [0.0, 1, 2.5, 4, 4.5, 4.999, 5, 5.5, 6, 7, 9.9]

    @Test("timeline.look(at:).evaluate matches CPURenderPipeline (graded DI and full SDR/HDR output)")
    func parity() throws {
        let outputs = [OutputConfiguration.recommended(input: .rec2020HLG, output: .rec709SDR),
                       OutputConfiguration.recommended(input: .rec2020HLG, output: .rec2020HLG),
                       OutputConfiguration(profile: .rec2020PQ, referenceWhiteNits: 203, peakNits: 1000, toneMappingMode: .filmicRolloff),
                       OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 100, toneMappingMode: .bypass)]
        let look = try CinematicLook.warmFilm.makeLUT(size: 17)
        for (name, tl, residuals) in try Self.fixtures() {
            let lookLUTs = try residuals.mapValues { try LookLUT3D(pipelineLUT: $0, behavior: .preserveInput) }
            for t in Self.times {
                let state = try tl.renderState(at: t)
                for withUser in [false, true] {
                    let user = withUser ? (look.descriptor, try LookLUT3D(pipelineLUT: look.lut, behavior: .clampWithDiagnostic)) : nil
                    for out in outputs {
                        let ot = try OutputTransform(out)
                        let pipe = CPURenderPipeline(parameters: state.parameters, output: ot, userLook: withUser ? look : nil,
                                                     residualLeft: state.leftResidualLUT.flatMap { residuals[$0] },
                                                     residualRight: state.rightResidualLUT.flatMap { residuals[$0] },
                                                     residualMix: Double(state.residualMix))
                        let ts = MediaTimestamp(value: Int64(t * 1000), timescale: 1000)
                        let gradedLook = try tl.look(at: ts, residualLUTs: lookLUTs, userLUT: user)
                        let fullLook = try tl.look(at: ts, residualLUTs: lookLUTs, userLUT: user, output: out)
                        let gChain = gradedLook.prepared, fChain = fullLook.prepared
                        for lin in LookProbes.linear {
                            let di = PrimaryGrade.encodeDI(lin)
                            let e1 = simd_reduce_max(simd_abs(gChain.apply(di) - pipe.gradedDI(lin)))
                            #expect(e1 < 1e-6, "\(name) t=\(t) graded \(lin)")
                            let e2 = simd_reduce_max(simd_abs(fChain.apply(di) - pipe.render(lin).encoded))
                            #expect(e2 < 1e-6, "\(name) t=\(t) \(out.profile.transferFunction) \(out.toneMappingMode) \(lin)")
                        }
                    }
                }
            }
        }
    }

    @Test("Missing residual payload throws missingLUTAsset")
    func missingResidual() throws {
        let (_, tl, _) = try Self.fixtures()[2]
        #expect(throws: LookError.self) { try tl.look(at: MediaTimestamp(value: 1, timescale: 1), residualLUTs: [:]) }
    }

    @Test("pipelineUserLUT enforces placement and size rules")
    func pipelineUserLUT() throws {
        let look = CinematicLook.tealOrange.toLook()
        let id = UUID()
        let r = try look.pipelineUserLUT(placement: .postPrimaryLook, size: 33, id: id)
        #expect(r.descriptor.size == 33 && r.descriptor.placement == .postPrimaryLook && r.bake.maxError.isFinite)
        #expect(throws: AutoColorError.self) { try look.pipelineUserLUT(placement: .postPrimaryLook, size: 65, id: id) }
        #expect(throws: AutoColorError.self) { try look.pipelineUserLUT(placement: .completeOutputTransform, size: 33, id: id) }
        let sdr = OutputConfiguration.recommended(input: .rec2020HLG, output: .rec709SDR)
        let display = try look.then(Look.outputTransform(from: .dwgDI, to: sdr))
        #expect(display.containsOutputTransform)
        #expect(throws: AutoColorError.duplicateOutputTransform) { try display.pipelineUserLUT(placement: .postPrimaryLook, size: 17, id: id) }
        let complete = try display.pipelineUserLUT(placement: .completeOutputTransform, size: 33, id: id, output: sdr)
        #expect(complete.descriptor.outputProfile == .rec709SDR)
        let hdr = OutputConfiguration.recommended(input: .rec2020HLG, output: .rec2020HLG)
        #expect(throws: AutoColorError.self) { try display.pipelineUserLUT(placement: .completeOutputTransform, size: 33, id: id, output: hdr) }
        // A 65³ source LUT is resampled with a reported error.
        let big = try LUT3D.generate(size: 65) { $0 * $0 }
        let bigLook = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.lut3D(try LookLUT3D(lut: big))])
        let resampled = try bigLook.pipelineUserLUT(placement: .postPrimaryLook, size: 17, id: id)
        #expect(resampled.bake.maxError > 0 && resampled.bake.maxError < 0.01)
    }

    @Test("Bridges: GradeParameters.toLook matches PrimaryGrade")
    func gradeBridge() {
        let g = Self.grade(0.4, -0.2, 1.3)
        let l = g.toLook()
        for lin in LookProbes.linear {
            #expect(simd_length(l.evaluateDouble(PrimaryGrade.encodeDI(lin)) - PrimaryGrade(g).applyToDI(lin)) < 1e-12)
        }
    }
}
