import AutoColorCore
import AutoColorKit
import AutoColorTestSupport
import Foundation
import Testing

/// G.2 canonical-byte fixtures. Regenerate with `AUTOCOLOR_WRITE_GOLDEN=1 swift test --filter CanonicalFixtureTests`, then
/// run `Tools/golden/generate_golden.py`, which independently re-checks key order and number formatting.
@Suite("G.2 canonical JSON fixtures", .enabled(if: HostSourceTree.available, "reads committed fixtures from the host source tree"))
struct CanonicalFixtureTests {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("AutoColorCoreTests/Golden/canonical")
    static let lookFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("AutoColorCoreTests/Golden/look")

    static func grade(_ e: Float, _ t: Float) -> GradeParameters {
        var g = GradeParameters.identity
        g.exposure = e
        g.temperature = t
        return g
    }

    static var fixtures: [(URL, Data)] {
        get throws {
            let a = UUID(uuidString: "00000000-0000-8000-8000-0000000000a1")!, b = UUID(uuidString: "00000000-0000-8000-8000-0000000000b2")!
            let refHash = String(repeating: "c", count: 64)
            let prov = TimelineProvenance(sourceSHA256: String(repeating: "a", count: 64), firstPTS: MediaTimestamp(value: 0, timescale: 600),
                                          durationSeconds: 10, inputProfile: .rec709SDR, inputNormalization: InputNormalization())
            let identity = GradeTimeline.constant(.identity, provenance: prov)
            let twoShot = GradeTimeline(
                keyframes: [GradeKeyframe(shotID: 0, timeSeconds: 1, parameters: grade(0.25, 0.1)), GradeKeyframe(shotID: 1, timeSeconds: 7, parameters: grade(-0.5, -0.2))],
                shotBoundaries: [ShotBoundary(kind: .hardCut, startSeconds: 5, endSeconds: 5, outgoingShotID: 0, incomingShotID: 1)],
                shots: [ShotRange(id: 0, startSeconds: 0, endSeconds: 5), ShotRange(id: 1, startSeconds: 5, endSeconds: 10)], provenance: prov)
            var refProv = prov
            refProv.referenceSHA256 = refHash
            refProv.referenceInterpretation = ReferenceInterpretation()
            let desc = LUTDescriptor(id: a, size: 17, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero, domainMax: .one, shaper: .none,
                                     placement: .postPrimaryLook, outOfDomainBehavior: .preserveInput, intensity: 1)
            var descB = desc
            descB.id = b
            let dissolve = GradeTimeline(
                keyframes: [GradeKeyframe(shotID: 0, timeSeconds: 1, parameters: grade(0.1, 0)), GradeKeyframe(shotID: 1, timeSeconds: 8, parameters: grade(0.3, 0.05))],
                shotBoundaries: [ShotBoundary(kind: .dissolve, startSeconds: 4, endSeconds: 6, outgoingShotID: 0, incomingShotID: 1)],
                shots: [ShotRange(id: 0, startSeconds: 0, endSeconds: 4), ShotRange(id: 1, startSeconds: 6, endSeconds: 10)],
                residualLUTs: [a: LUTAssetReference(id: a, relativePath: "luts/\(a.uuidString.lowercased()).cube", sha256: String(repeating: "1", count: 64), descriptor: desc),
                               b: LUTAssetReference(id: b, relativePath: "luts/\(b.uuidString.lowercased()).cube", sha256: String(repeating: "2", count: 64), descriptor: descB)],
                shotResidualLUTMap: [0: a, 1: b], residualGradeFingerprints: [0: String(repeating: "d", count: 64), 1: String(repeating: "e", count: 64)],
                provenance: refProv, residualProvenance: [0: ResidualProvenance(referenceSHA256: refHash, lutSize: 17), 1: ResidualProvenance(referenceSHA256: refHash, lutSize: 17)])
            let manifest = LUTManifest(schemaVersion: 1, cubeFile: "look.cube", sha256: String(repeating: "f", count: 64), sourceTimeSeconds: 1.5,
                                       descriptor: desc, pipelineConfig: ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR)))
            let enc = CanonicalJSONEncoder()
            return [(folder.appendingPathComponent("identity.json"), try enc.encode(identity)),
                    (folder.appendingPathComponent("two-shot.json"), try enc.encode(twoShot)),
                    (folder.appendingPathComponent("dissolve.json"), try enc.encode(dissolve)),
                    (folder.appendingPathComponent("manifest.json"), try enc.encode(manifest)),
                    (lookFolder.appendingPathComponent("teal-orange.look.json"), try enc.encode(CinematicLook.tealOrange.toLook())),
                    (lookFolder.appendingPathComponent("output-transform.look.json"),
                     try enc.encode(try Look.outputTransform(from: .dwgDI, to: .recommended(input: .rec2020HLG, output: .rec709SDR))))]
        }
    }

    @Test("Committed canonical bytes are reproduced exactly; fixtures decode strictly")
    func canonicalBytes() throws {
        let write = ProcessInfo.processInfo.environment["AUTOCOLOR_WRITE_GOLDEN"] == "1"
        for (url, data) in try Self.fixtures {
            if write {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            }
            let committed = try Data(contentsOf: url)
            #expect(committed == data, "\(url.lastPathComponent) canonical bytes changed")
        }
        for name in ["identity", "two-shot", "dissolve"] {
            let d = try Data(contentsOf: Self.folder.appendingPathComponent("\(name).json"))
            let t = try StrictJSONDecoding.decode(GradeTimeline.self, from: d, supportedSchemaVersions: [1])
            #expect(try CanonicalJSONEncoder().encode(t) == d)
        }
        let look = try StrictJSONDecoding.decode(Look.self, from: Data(contentsOf: Self.lookFolder.appendingPathComponent("teal-orange.look.json")))
        #expect(look == CinematicLook.tealOrange.toLook())
    }
}
