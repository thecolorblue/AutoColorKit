@testable import AutoColorCore
@testable import AutoColorKit
import AutoColorTestSupport
import Foundation
import Testing

@Suite("Analysis-time fallback sample mapping", .enabled(if: HostSourceTree.available, "reads a committed fixture from the host source tree"))
struct FallbackMappingTests {
    @Test("Keyframe samples map to their keyframe; dissolve samples map to both blended keyframes")
    func mapping() throws {
        let d = try Data(contentsOf: CanonicalFixtureTests.folder.appendingPathComponent("dissolve.json"))
        let t = try StrictJSONDecoding.decode(GradeTimeline.self, from: d, supportedSchemaVersions: [1])
        // Keyframes: shot 0 @ 1 s, shot 1 @ 8 s; dissolve 4 s → 6 s.
        #expect(AutoColorPipeline.keyframesDetermining(0, 1, in: t) == [0])
        #expect(AutoColorPipeline.keyframesDetermining(1, 8, in: t) == [1])
        for s in [4.0, 5.0, 6.0] {
            #expect(AutoColorPipeline.keyframesDetermining(0, s, in: t) == [0, 1], "t=\(s)")
            #expect(AutoColorPipeline.shotsDetermining(0, s, in: t) == [0, 1])
        }
        #expect(AutoColorPipeline.keyframesDetermining(0, 2.5, in: t).isEmpty)
    }
}
