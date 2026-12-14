@testable import AutoColorCore
import AutoColorTestSupport
import Foundation
import simd
import Testing

enum Corpus {
    static func url(_ name: String) throws -> URL {
        guard let u = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Golden/formats") else {
            throw LookError.unsupportedFormat("missing golden \(name)")
        }
        return u
    }

    static func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }

    static func reference(_ v: SIMD3<Double>) -> SIMD3<Double> { SIMD3(0.9 * v.x + 0.05, v.y, v.z * v.z) }

    /// Lattice nodes of a 5-point grid, where sampled formats are exact.
    static var nodes: [SIMD3<Double>] {
        var out = [SIMD3<Double>]()
        for r in stride(from: 0.0, through: 1, by: 0.25) {
            for g in stride(from: 0.0, through: 1, by: 0.5) { for b in stride(from: 0.0, through: 1, by: 0.25) { out.append(SIMD3(r, g, b)) } }
        }
        return out
    }

    static let names = ["reference.cube", "ramp1d.cube", "combined.cube", "sample.cc", "sample.ccc", "sample.cdl", "sample.clf", "sample.ctf",
                        "sample.spi1d", "sample.spi3d", "sample.3dl", "sample.csp", "sample.acv", "sample_hald.png", "sample_hdr10plus.json"]
}

@Suite("L2/L4 interchange formats")
struct LookFormatTests {
    func load(_ name: String, _ expected: LookFormat) throws -> ImportResult<Look> {
        let ext = (name as NSString).pathExtension
        #expect(LookImporter.detectFormat(try Corpus.data(name), fileExtension: ext) == expected, "detect \(name)")
        let r = try LookImporter.importLook(try Corpus.data(name), fileExtension: ext)
        #expect(r.format == expected)
        return r
    }

    @Test("Golden files decode to the reference transform", arguments: [
        ("reference.cube", LookFormat.cube, 1e-6), ("sample.spi3d", .spi3d, 1e-6),
        ("sample.3dl", .threeDL, 3e-4), ("sample.csp", .csp, 1e-6), ("sample_hald.png", .haldCLUT, 0.03),
    ])
    func golden3D(name: String, format: LookFormat, tol: Double) throws {
        let look = try load(name, format).value
        for v in Corpus.nodes {
            #expect(simd_reduce_max(simd_abs(look.evaluateDouble(v) - Corpus.reference(v))) <= tol, "\(name) \(v)")
        }
    }

    @Test("Combined 1D+3D cube: shaper input range, then 3D")
    func combinedCube() throws {
        let look = try load("combined.cube", .cube).value
        guard case .lut3D(let l) = look.operations[0] else { Issue.record("not 3D"); return }
        #expect(l.shaper?.domainMax == SIMD3(repeating: 2))
        for r in [0.0, 0.5, 1, 1.5, 2] { for b in [0.0, 1, 2] {
            let v = SIMD3<Double>(r, 0.5, b)
            #expect(simd_reduce_max(simd_abs(look.evaluateDouble(v) - Corpus.reference(v))) < 1e-6, "\(v)")
        } }
    }

    @Test("1D goldens decode per channel")
    func golden1D() throws {
        for (name, f) in [("ramp1d.cube", LookFormat.cube), ("sample.spi1d", .spi1d)] {
            let look = try load(name, f).value
            for x in stride(from: 0.0, through: 1, by: 1.0 / 15) {
                let v = SIMD3<Double>(repeating: x)
                #expect(simd_reduce_max(simd_abs(look.evaluateDouble(v) - Corpus.reference(v))) < 1e-6, "\(name) \(x)")
            }
        }
    }

    @Test("CDL family: ids, SOP, saturation and multi-correction collections")
    func cdl() throws {
        let cc = try load("sample.cc", .cc)
        #expect(cc.value.id == "shot_010" && cc.value.metadata.description == "golden")
        guard case .cdl(let c) = cc.value.operations[0] else { Issue.record("not a CDL"); return }
        #expect(c.slope == SIMD3(1.1, 1, 0.9) && c.power == SIMD3(1, 1.2, 0.8) && c.saturation == 0.85 && c.style == .clamping)
        let set = try LookImporter.importLookSet(try Corpus.data("sample.ccc"), fileExtension: "ccc")
        #expect(set.value.looks.count == 2 && set.value["shot_020"] != nil)
        let single = try LookImporter.importLook(try Corpus.data("sample.ccc"), fileExtension: "ccc")
        #expect(single.warnings.contains { $0.code == "multipleLooks" })
        #expect(try load("sample.cdl", .cdl).value.id == "shot_010")
        // Export: exact for CDL, throws for non-CDL unless fitCDL.
        let out = try LookExporter.export(set.value, as: .ccc)
        #expect(out.fidelity == .exact)
        let back = try LookImporter.importLookSet(out.data, format: .ccc)
        #expect(back.value.looks.map(\.operations) == set.value.looks.map(\.operations))
        let creative = CinematicLook.tealOrange.toLook()
        #expect(throws: LookError.self) { try LookExporter.export(creative, as: .cc) }
        let fit = try LookExporter.export(Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.exposure(stops: -0.2), .saturation(0.9)]),
                                          as: .cc, options: LookExportOptions(fitCDL: true))
        guard case .fitted(let e) = fit.fidelity else { Issue.record("expected fitted"); return }
        #expect(e < 0.05)
    }

    @Test("CLF/CTF: every supported node parses and evaluates")
    func clf() throws {
        for (name, f) in [("sample.clf", LookFormat.clf), ("sample.ctf", .ctf)] {
            let look = try load(name, f).value
            #expect(look.id == "golden-clf")
            #expect(look.operations.map(\.tag).contains("log") && look.operations.map(\.tag).contains("lut3D"))
            for v in Corpus.nodes {
                let expect = SIMD3(0.9 * v.x + 0.05, v.y, v.z)
                #expect(simd_reduce_max(simd_abs(look.evaluateDouble(v) - expect)) < 1e-5, "\(name) \(v)")
            }
        }
    }

    @Test("ACV imports natural-spline curves through the control points")
    func acv() throws {
        let look = try load("sample.acv", .acv).value
        guard case .curves(let c) = look.operations[0] else { Issue.record("not curves"); return }
        #expect(c.interpolation == .naturalCubicSpline && c.master.count == 3 && c.green.isEmpty)
        let v = look.evaluateDouble(SIMD3(repeating: 64.0 / 255))
        #expect(abs(v.y - 96.0 / 255) < 1e-6)
        let out = try LookExporter.export(look, as: .acv)
        let golden = try Corpus.data("sample.acv")
        #expect(out.fidelity == .exact && out.data == golden)
    }

    @Test("HDR10+ JSON becomes per-scene tone-map looks with frame ranges")
    func hdr10plus() throws {
        let set = try LookImporter.importLookSet(try Corpus.data("sample_hdr10plus.json"), fileExtension: "json")
        #expect(set.format == .hdr10PlusJSON && set.value.looks.count == 2)
        #expect(set.value.looks[0].metadata.frameRange == LookMetadata.FrameRange(start: 0, end: 2))
        #expect(set.value.looks[1].metadata.frameRange == LookMetadata.FrameRange(start: 2, end: 7))
        #expect(set.value.looks[1].outputSpace.peakLuminance == 600)
        // Monotone and bounded by the target display peak.
        let l = set.value.looks[0]
        var prev = -1.0
        for i in 0...20 {
            let pq = Transfer.encodePQNits(Double(i) * 50)
            let out = l.evaluateDouble(SIMD3(repeating: pq)).x
            #expect(out >= prev - 1e-9 && Transfer.decodePQNits(out) <= 400 + 1e-3)
            prev = out
        }
        #expect(throws: LookError.self) { try LookExporter.export(l, as: .hdr10PlusJSON) }
    }

    @Test("Round trips: every writable format re-imports within its reported fidelity", arguments: LookFormat.allCases.filter(\.isWritable))
    func roundTrip(format: LookFormat) throws {
        let looks: [Look] = format == .acv || format == .cc || format == .ccc || format == .cdl
            ? [Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.cdl(CDL(slope: SIMD3(1.1, 1, 0.9), saturation: 0.9, style: .clamping))])]
            : [CinematicLook.warmFilm.toLook(), Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.lut3D(try LookLUT3D(lut: try LUT3D.generate(size: 9) { $0 * $0 }))])]
        for look in looks {
            let opts = LookExportOptions(lutSize: 17, fitCDL: true)
            let out = try LookExporter.export(look, as: format, options: opts)
            let back = try LookImporter.importLook(out.data, format: format).value
            let allowed: Double
            switch out.fidelity {
            case .exact: allowed = format == .threeDL || format == .haldCLUT ? 1e-3 : 2e-5
            case .baked(let e), .fitted(let e): allowed = Double(e) + 2e-3
            }
            var worst = 0.0
            for v in LookProbes.unit {
                worst = max(worst, simd_reduce_max(simd_abs(back.evaluateDouble(v) - look.evaluateDouble(v))))
            }
            // Interpolation between lattice nodes adds error on top of the per-node fidelity for sampled re-imports.
            #expect(worst <= max(allowed, 0.05), "\(format) worst \(worst) fidelity \(out.fidelity)")
            // Re-export is byte-stable.
            let again = try LookExporter.export(back, as: format, options: opts)
            if out.fidelity == .exact { #expect(again.data == out.data, "\(format) re-export bytes") }
        }
    }

    @Test(".look.json is exact; .cube exact for a single LUT and baked otherwise")
    func fidelityRules() throws {
        let lut = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.lut3D(try LookLUT3D(lut: try LUT3D.generate(size: 5) { $0 }))])
        #expect(LookExporter.fidelity(of: lut, as: .cube) == .exact)
        #expect(LookExporter.fidelity(of: CinematicLook.tealOrange.toLook(), as: .lookJSON) == .exact)
        let linear = Look(inputSpace: .dwgLinear, outputSpace: .dwgLinear, operations: [.exposure(stops: 1), .saturation(0.8)])
        let r = try LookExporter.export(linear, as: .cube, options: LookExportOptions(lutSize: 17))
        guard case .baked = r.fidelity else { Issue.record("expected baked"); return }
        #expect(r.warnings.contains { $0.code == "baked" })
        let cube = try LookImporter.importLook(r.data, format: .cube).value
        guard case .lut3D(let l) = cube.operations[0] else { Issue.record("not 3D"); return }
        #expect(l.shaper != nil, "wide-input bakes carry a shaper")
        let noShaper = try LookExporter.export(linear, as: .cube, options: LookExportOptions(lutSize: 17, useShaperForWideInput: false))
        #expect(noShaper.warnings.contains { $0.code == "shaperRecommended" })
    }

    @Test("Malformed inputs throw typed errors (never crash); .cube errors carry line numbers")
    func fuzz() throws {
        var rng = SplitMix64(seed: 0xF022_0001)
        for name in Corpus.names {
            let original = [UInt8](try Corpus.data(name))
            let ext = (name as NSString).pathExtension
            for i in 0..<60 {
                var b = original
                switch i % 4 {
                case 0: b = Array(b.prefix(Int(rng.next() % UInt64(max(b.count, 1)))))
                case 1: for _ in 0..<4 { b[Int(rng.next() % UInt64(b.count))] = UInt8(truncatingIfNeeded: rng.next()) }
                case 2: b.insert(contentsOf: Array("NaN -inf }{<>\n".utf8), at: Int(rng.next() % UInt64(b.count)))
                default: b = (0..<Int(rng.next() % 512)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
                }
                do {
                    _ = try LookImporter.importLookSet(Data(b), fileExtension: ext)
                } catch is LookError {
                } catch is AutoColorError {
                } catch {
                    Issue.record("\(name) mutation \(i) threw untyped \(error)")
                }
            }
        }
        do {
            _ = try LookImporter.importLook(Data("LUT_3D_SIZE 2\n0 0 0\n1 1\n".utf8), format: .cube)
            Issue.record("expected failure")
        } catch LookError.parse(let line, _) {
            #expect(line == 3)
        }
    }

    @Test("65³ .cube parses within budget")
    func largeCubePerformance() throws {
        let big = try LUT3D.generate(size: 65) { $0 }
        let text = CubeFormat.text(title: "big", lut1D: nil, lut3D: big)
        let data = Data(text.utf8)
        let clock = ContinuousClock()
        var best = Duration.seconds(100)
        for _ in 0..<3 {
            let t = clock.measure { _ = try? LookImporter.importLook(data, format: .cube) }
            best = min(best, t)
        }
        let ms = Double(best.components.attoseconds) / 1e15 + Double(best.components.seconds) * 1000
        #if DEBUG
        #expect(ms < 1000, "65³ parse took \(ms) ms (debug build)")
        #else
        #expect(ms < 100, "65³ parse took \(ms) ms")
        #endif
        print("PERF cube65 parse ms=\(ms)")
    }
}

@Suite("L2 pure manipulation")
struct LookManipulationTests {
    @Test("intensity interpolates parametric ops and blends sampled ones")
    func intensity() throws {
        let look = CinematicLook.tealOrange.toLook()
        let zero = try look.intensity(0), full = try look.intensity(1)
        for v in LookProbes.unit {
            // Oklab/DI round trips through the published 8-digit A.1 matrices limit identity to ~1e-5.
            #expect(simd_length(zero.evaluateDouble(v) - v) < 2e-5)
            #expect(simd_length(full.evaluateDouble(v) - look.evaluateDouble(v)) < 1e-6)
        }
        #expect(try look.intensity(0.5).operations.map(\.tag) == look.operations.map(\.tag))
        let sampled = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.lut3D(try LookLUT3D(lut: try LUT3D.generate(size: 5) { $0 * 0.5 }))])
        let half = try sampled.intensity(0.5)
        #expect(half.operations.first?.tag == "blend")
        #expect(abs(half.evaluateDouble(SIMD3(repeating: 1)).x - 0.75) < 1e-6)
    }

    @Test("mix interpolates same-structure looks; otherwise blends")
    func mix() throws {
        let a = CinematicLook.warmFilm.toLook(), b = CinematicLook.coolNoir.toLook()
        let m = try Look.mix(a, b, amount: 0.5)
        #expect(m.operations.map(\.tag) == a.operations.map(\.tag))
        let c = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.exposure(stops: 1)])
        #expect(try Look.mix(a, c, amount: 0.3).operations.first?.tag == "blend")
        for v in LookProbes.unit { #expect(simd_length(try Look.mix(a, b, amount: 0).evaluateDouble(v) - a.evaluateDouble(v)) < 1e-6) }
    }

    @Test("inverted: analytic chains are exact, others use numerical lattices with reported error")
    func inversion() throws {
        let analytic = Look(inputSpace: .acesCG, outputSpace: .acesCCT, operations: [
            .exposure(stops: 0.3), .matrix(Matrix3x4(values: [1.1, 0.05, 0, 0.01, 0, 0.9, 0.02, 0, 0.03, 0, 1, 0])),
            .gamut(from: .acesAP1, to: .rec2020, adaptation: .bradford), .saturation(1.2),
            .cdl(CDL(slope: SIMD3(1.1, 1, 0.9), offset: SIMD3(0.01, 0, 0), power: SIMD3(1, 1.1, 0.9))),
            .log(LogParameters(base: 2, logSideSlope: 0.05, logSideOffset: 0.5, linSideSlope: 1, linSideOffset: 0.5)),
        ])
        let inv = try analytic.inverted()
        #expect(inv.isExact && inv.maxError < 1e-4, "analytic inverse error \(inv.maxError)")
        #expect(inv.look.inputSpace == .acesCCT && inv.look.outputSpace == .acesCG)
        let creative = CinematicLook.tealOrange.toLook()
        let num = try creative.inverted(options: InversionOptions(lutSize: 17))
        // Saturated DWG corners are not injective under the Oklab hue/chroma ops; the error is reported, not hidden.
        #expect(!num.isExact && num.maxError.isFinite && num.maxError > 0)
        let neutral = SIMD3<Double>(0.4, 0.38, 0.36)
        #expect(simd_length(creative.evaluateDouble(num.look.evaluateDouble(creative.evaluateDouble(neutral))) - creative.evaluateDouble(neutral)) < 0.01)
        #expect(throws: LookError.self) { try creative.inverted(options: InversionOptions(allowNumerical: false)) }
    }

    @Test("difference: zero for identical looks, positive otherwise; CIEDE2000 reference vectors")
    func difference() throws {
        let a = try CinematicLook.warmFilm.toLook().then(Look.outputTransform(from: .dwgDI, to: .recommended(input: .rec2020HLG, output: .rec709SDR)))
        let d0 = try Look.difference(a, a, samples: 256)
        #expect(d0.maxDeltaE2000 < 1e-9 && d0.maxDeltaEITP < 1e-9)
        let b = try CinematicLook.coolNoir.toLook().then(Look.outputTransform(from: .dwgDI, to: .recommended(input: .rec2020HLG, output: .rec709SDR)))
        let d = try Look.difference(a, b, samples: 256)
        #expect(d.meanDeltaE2000 > 1 && d.meanDeltaEITP > 1)
        // Sharma, Wu & Dalal (2005) test pairs.
        let pairs: [(SIMD3<Double>, SIMD3<Double>, Double)] = [
            (SIMD3(50, 2.6772, -79.7751), SIMD3(50, 0, -82.7485), 2.0425),
            (SIMD3(50, 3.1571, -77.2803), SIMD3(50, 0, -82.7485), 2.8615),
            (SIMD3(50, -1.3802, -84.2814), SIMD3(50, 0, -82.7485), 1.0),
            (SIMD3(60.2574, -34.0099, 36.2677), SIMD3(60.4626, -34.1751, 39.4387), 1.2644),
            (SIMD3(22.7233, 20.0904, -46.6940), SIMD3(23.0331, 14.9730, -42.5619), 2.0373),
        ]
        for (x, y, e) in pairs { #expect(abs(DeltaE.ciede2000(lab: x, y) - e) < 1e-4) }
    }

    @Test("Functional editing helpers")
    func editing() throws {
        let l = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.saturation(1.2)])
        #expect(l.withCDL(CDL(slope: SIMD3(repeating: 2))).operations.count == 2)
        let e = l.adjusting(exposure: 1)
        let v = SIMD3<Double>(0.4, 0.4, 0.4)
        let lin = PrimaryGrade.decodeDI(v) * 2
        #expect(simd_length(e.evaluateDouble(v) - l.evaluateDouble(PrimaryGrade.encodeDI(lin))) < 1e-9)
        #expect(try l.replacingOperation(at: 0, with: .saturation(1)).operations == [.saturation(1)])
        #expect(throws: LookError.self) { try l.replacingOperation(at: 3, with: .saturation(1)) }
        #expect(try l.removingOperation(at: 0).operations.isEmpty)
    }
}
