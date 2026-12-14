import AutoColorCore
@testable import AutoColorRender
import AutoColorTestSupport
import CoreVideo
import Foundation
import Testing

@Suite("C.4 capacity controller and G.2 frame sources")
struct InfrastructureTests {
    @Test("Permits never exceed the limit; duplicate releases are ignored and recorded")
    func capacityLimits() async throws {
        let c = CapacityController(limit: 2)
        let a = try await c.acquire(), b = try await c.acquire()
        #expect(await c.available == 0)
        let waiter = Task { try await c.acquire() }
        try await Task.sleep(nanoseconds: 20_000_000)
        a.release()
        let third = try await waiter.value
        #expect(await c.available == 0)
        a.release() // duplicate callback defense
        try await Task.sleep(nanoseconds: 20_000_000)
        let dups = await c.duplicateReleases, avail = await c.available
        #expect(dups == 1 && avail == 0)
        b.release()
        third.release()
        await c.drain()
        #expect(await c.available == 2)
    }

    @Test("Cancelled acquisition throws and never takes capacity")
    func cancellation() async throws {
        let c = CapacityController(limit: 1)
        let p = try await c.acquire()
        let t = Task { try await c.acquire() }
        try await Task.sleep(nanoseconds: 20_000_000)
        t.cancel()
        await #expect(throws: AutoColorError.self) { try await t.value }
        p.release()
        await c.drain()
        #expect(await c.available == 1)
    }

    @Test("Pre-submit failure releases the permit; GPU completion releases a submitted permit")
    func processorOwnership() async throws {
        let processor = try MetalColorProcessor()
        let c = CapacityController(limit: 1)
        let src = Fixtures.pixelBuffer(width: 8, height: 4, format: kCVPixelFormatType_64RGBAHalf)
        let bad = Fixtures.pixelBuffer(width: 4, height: 4, format: kCVPixelFormatType_64RGBAHalf)
        let cfg = try GPUStaticConfiguration(inputProfile: .rec709SDR, normalization: InputNormalization(),
                                             output: .recommended(input: .rec709SDR, output: .rec709SDR))
        let params = GPUParameterBlock.make(config: cfg, layout: try SourcePixelLayout.from(pixelFormat: kCVPixelFormatType_64RGBAHalf),
                                            grade: .identity, look: GPULookState())
        let p1 = try await c.acquire()
        #expect(throws: AutoColorError.self) {
            try processor.render(source: src, destination: bad, parameters: params, look: nil, residualLeft: nil, residualRight: nil, permit: p1)
        }
        #expect(p1.isReleased)
        let p2 = try await c.acquire()
        let dst = Fixtures.pixelBuffer(width: 8, height: 4, format: kCVPixelFormatType_64RGBAHalf)
        try processor.render(source: src, destination: dst, parameters: params, look: nil, residualLeft: nil, residualRight: nil, permit: p2)
        await c.drain()
        let avail2 = await c.available, dups2 = await c.duplicateReleases
        #expect(p2.isReleased && avail2 == 1 && dups2 == 0)
    }

    @Test("Frame sources reject repeated and regressing PTS; exact-PTS lookup; content hash is deterministic")
    func frameSources() async throws {
        let ts = [0, 1, 2, 3].map { MediaTimestamp(value: $0, timescale: 24) }
        let s = SyntheticFrameSource(width: 4, height: 2, timestamps: ts) { i, x, _ in SIMD3(Float(i) / 4, Float(x) / 4, 0.5) }
        let r = try await s.makeSequentialReader()
        var n = 0
        while try await r.next() != nil { n += 1 }
        #expect(n == 4)
        let exact = try await s.frame(at: MediaTimestamp(value: 4, timescale: 48))
        #expect(!(exact.pts < ts[2]) && !(ts[2] < exact.pts), "4/48 s is the same instant as 2/24 s")
        await #expect(throws: AutoColorError.self) { try await s.frame(at: MediaTimestamp(value: 7, timescale: 24)) }
        let h1 = try await s.contentSHA256(), h2 = try await s.contentSHA256()
        #expect(h1 == h2 && h1.count == 64)
        let dup = SyntheticFrameSource(width: 4, height: 2, timestamps: [ts[0], ts[1], ts[1]]) { _, _, _ in .zero }
        let rd = try await dup.makeSequentialReader()
        _ = try await rd.next()
        _ = try await rd.next()
        await #expect(throws: AutoColorError.self) { try await rd.next() }
        var g = PTSMonotonicityGuard()
        try g.check(ts[2])
        #expect(throws: AutoColorError.self) { try g.check(ts[1]) }
    }
}
