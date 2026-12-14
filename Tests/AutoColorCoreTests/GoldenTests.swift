@testable import AutoColorCore
import AutoColorTestSupport
import Foundation
import simd
import Testing

/// G.10: independent golden vectors from Tools/golden/generate_golden.py (colour-science 0.4.6, numpy 1.26.4).
@Suite("G.10 independent golden vectors")
struct GoldenTests {
    struct Doc: Decodable {
        struct Curve: Decodable { var linear: [Double]?; var encoded: [Double]; var nits: [Double]?; var scene: [Double]? }
        struct Matrix: Decodable { var rgbToXYZ: [Double]; var whitepoint: [Double] }
        struct Adapt: Decodable { var source: [Double]; var target: [Double]; var matrix: [Double] }
        struct Ok: Decodable { var xyz: [[Double]]; var oklab: [[Double]] }
        struct DE: Decodable { var a: [Double]; var b: [Double]; var deltaE: Double }
        var transfers: [String: Curve]
        var matrices: [String: Matrix]
        var adaptation: [String: Adapt]
        var oklab: Ok
        var ciede2000: [DE]
    }

    static func load() throws -> Doc {
        let url = try #require(Bundle.module.url(forResource: "colour_g10", withExtension: "json", subdirectory: "Golden"))
        return try JSONDecoder().decode(Doc.self, from: Data(contentsOf: url))
    }

    @Test("Transfer encodes match colour-science (1e-6)", arguments: ["davinciIntermediate", "sRGB", "bt1886", "appleLog", "sLog3", "arriLogC3", "canonLog3", "acesCC", "acesCCT"])
    func transfer(name: String) throws {
        let doc = try Self.load()
        let curve = try #require(doc.transfers[name])
        let tf = try #require(TransferFunction(rawValue: name))
        for (l, e) in zip(curve.linear ?? [], curve.encoded) {
            #expect(abs(Transfer.encode(tf, l) - e) < 1e-6, "\(name) encode(\(l))")
            if tf != .bt1886 || l > 0 { #expect(abs(Transfer.decode(tf, e) - l) < 1e-6 * max(1, l), "\(name) decode(\(e))") }
        }
    }

    @Test("PQ and HLG OETF match colour-science")
    func hdr() throws {
        let doc = try Self.load()
        let pq = try #require(doc.transfers["pqNits"])
        for (n, e) in zip(pq.nits ?? [], pq.encoded) { #expect(abs(Transfer.encodePQNits(n) - e) < 1e-6) }
        let hlg = try #require(doc.transfers["hlgOETF"])
        for (s, e) in zip(hlg.scene ?? [], hlg.encoded) { #expect(abs(Transfer.encodeHLGOETF(s) - e) < 1e-6) }
    }

    @Test("Primary matrices: published A.1 tables and chromaticity-derived matrices match colour-science")
    func matrices() throws {
        let doc = try Self.load()
        for p in ColorPrimaries.allCases {
            let ref = try #require(doc.matrices[p.rawValue], "\(p)")
            let m = ColorMatrices.rgbToXYZ(p).rowMajorValues
            // A.1 tables are published to 8 decimals; colour-science derives them from chromaticities.
            for (a, b) in zip(m, ref.rgbToXYZ) { #expect(abs(a - b) < 2e-6, "\(p)") }
        }
    }

    @Test("Chromatic adaptation matrices match colour-science")
    func adaptation() throws {
        let doc = try Self.load()
        for (name, method) in [("bradford", ChromaticAdaptation.bradford), ("cat02", .cat02), ("vonKries", .vonKries)] {
            let ref = try #require(doc.adaptation[name])
            let m = ColorMatrices.adaptation(from: Vec3(ref.source[0], ref.source[1], ref.source[2]),
                                             to: Vec3(ref.target[0], ref.target[1], ref.target[2]), method: method).rowMajorValues
            for (a, b) in zip(m, ref.matrix) { #expect(abs(a - b) < 1e-6, "\(name)") }
        }
    }

    @Test("Oklab and CIEDE2000 match colour-science")
    func oklabAndDeltaE() throws {
        let doc = try Self.load()
        for (x, o) in zip(doc.oklab.xyz, doc.oklab.oklab) {
            let lab = Oklab.fromXYZ(Vec3(x[0], x[1], x[2]))
            #expect(simd_length(lab - Vec3(o[0], o[1], o[2])) < 1e-6)
        }
        for d in doc.ciede2000 {
            #expect(abs(DeltaE.ciede2000(lab: Vec3(d.a[0], d.a[1], d.a[2]), Vec3(d.b[0], d.b[1], d.b[2])) - d.deltaE) < 1e-6)
        }
    }
}
