@testable import AutoColorCore
import AutoColorTestSupport
import Foundation
import simd
import Testing

/// Cross-tool corpus: exported `.cube`, `.clf`, `.cc` plus `expected.json` (Look.evaluate on probes). OpenColorIO
/// applies the files in `Tools/crosscheck/ocio_crosscheck.py`. Regenerate with `AUTOCOLOR_WRITE_GOLDEN=1`.
@Suite("Cross-tool export corpus", .enabled(if: HostSourceTree.available, "reads committed fixtures from the host source tree"))
struct CrossToolFixtureTests {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Golden/crosscheck")

    static var looks: [(String, LookFormat, Look)] {
        let lut = try! LUT3D.generate(size: 9) { v in SIMD3(0.9 * v.x + 0.05 * v.y, v.y * v.y, 0.8 * v.z + 0.1) }
        let clfLook = Look(id: "crosscheck", name: "crosscheck", inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [
            .matrix(Matrix3x4(values: [0.9, 0.05, 0.02, 0.01, 0.03, 0.92, 0.04, 0, 0.01, 0.02, 0.95, 0.02])),
            .cdl(CDL(slope: SIMD3(1.1, 1.0, 0.9), offset: SIMD3(0.01, 0, -0.01), power: SIMD3(1.0, 1.1, 0.95), saturation: 0.9, style: .noClamp)),
            .range(RangeOp(minIn: 0, maxIn: 1.2, minOut: 0, maxOut: 1, clamp: true)),
            .transfer(.gamma(2.2), .decode),
            .log(LogParameters(base: 2, logSideSlope: 0.08, logSideOffset: 0.6, linSideSlope: 1, linSideOffset: 0.02)),
            .lut1D(try! LUT1D.generate(size: 64) { SIMD3($0.x.squareRoot(), $0.y, $0.z * 0.9) }),
            .lut3D(try! LookLUT3D(lut: lut)),
        ])
        let cdlLook = Look(id: "shot_010", inputSpace: .dwgDI, outputSpace: .dwgDI,
                           operations: [.cdl(CDL(slope: SIMD3(1.2, 1.0, 0.85), offset: SIMD3(0.02, 0, -0.02), power: SIMD3(0.9, 1.0, 1.1), saturation: 1.15, style: .clamping))])
        return [("look.cube", .cube, CinematicLook.tealOrange.toLook()), ("look.clf", .clf, clfLook), ("look.cc", .cc, cdlLook)]
    }

    static var probes: [SIMD3<Double>] {
        var rng = SplitMix64(seed: 0xC2055_7001)
        return (0..<64).map { _ in SIMD3(rng.nextUniform(), rng.nextUniform(), rng.nextUniform()) * 0.9 + SIMD3(repeating: 0.05) }
    }

    @Test("Corpus is reproducible and internally consistent")
    func corpus() throws {
        let write = ProcessInfo.processInfo.environment["AUTOCOLOR_WRITE_GOLDEN"] == "1"
        var expected = [String: [[Double]]]()
        expected["probes"] = Self.probes.map { [$0.x, $0.y, $0.z] }
        for (name, format, look) in Self.looks {
            let out = try LookExporter.export(look, as: format, options: LookExportOptions(lutSize: 33))
            let url = Self.folder.appendingPathComponent(name)
            if write {
                try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
                try out.data.write(to: url)
            }
            #expect(try Data(contentsOf: url) == out.data, "\(name) bytes")
            // Expected values: what the file represents (the re-imported look), so OCIO is compared with the file's semantics.
            let back = try LookImporter.importLook(out.data, format: format).value
            expected[name] = Self.probes.map { let v = back.evaluateDouble($0); return [v.x, v.y, v.z] }
        }
        let data = try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys])
        let eurl = Self.folder.appendingPathComponent("expected.json")
        if write { try data.write(to: eurl) }
        let committed = try JSONSerialization.jsonObject(with: Data(contentsOf: eurl)) as? [String: [[Double]]]
        for (k, v) in expected {
            for (a, b) in zip(v, committed?[k] ?? []) { #expect(zip(a, b).allSatisfy { abs($0 - $1) < 1e-12 }, "\(k)") }
        }
    }
}
