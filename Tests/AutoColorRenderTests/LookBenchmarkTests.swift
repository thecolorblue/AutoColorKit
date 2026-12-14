@testable import AutoColorCore
@testable import AutoColorRender
import AutoColorTestSupport
import Foundation
import Metal
import Testing

/// Update Plan §7.4 / Appendix B benchmarks. Timings are printed as `PERF …` lines and recorded in
/// Docs/phase-5-report.md; the targets are asserted on this host with headroom for CI variance.
@Suite("P5 Look benchmarks", .serialized)
struct LookBenchmarkTests {
    func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

    @Test("LookCompiler.compile < 50 ms, CompiledLook.updating < 1 ms, 4K RGBA16F apply time")
    func benchmarks() throws {
        let gpu = try GPUHarness()
        let look = try CinematicLook.tealOrange.toLook().then(Look.outputTransform(from: .dwgDI, to: .recommended(input: .rec2020HLG, output: .rec709SDR)))
        let clock = ContinuousClock()
        _ = try LookCompiler.compile(look, library: gpu.library) // warm the Metal compiler cache
        var compile = Duration.seconds(100)
        var compiled: CompiledLook?
        for _ in 0..<5 { compile = min(compile, clock.measure { compiled = try? LookCompiler.compile(look, library: gpu.library) }) }
        var edited = CinematicLook.tealOrange
        edited.contrast = 1.3
        let editedLook = try edited.toLook().then(Look.outputTransform(from: .dwgDI, to: .recommended(input: .rec2020HLG, output: .rec709SDR)))
        var update = Duration.seconds(100)
        for _ in 0..<20 { update = min(update, clock.measure { _ = compiled?.updating(look: editedLook) }) }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 3840, height: 2160, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        let src = gpu.device.makeTexture(descriptor: d)!, dst = gpu.device.makeTexture(descriptor: d)!
        var apply = Double.infinity
        for _ in 0..<10 {
            let cb = gpu.queue.makeCommandBuffer()!
            try LookRenderer.encode(compiled!, source: src, destination: dst, commandBuffer: cb)
            cb.commit()
            cb.waitUntilCompleted()
            apply = min(apply, (cb.gpuEndTime - cb.gpuStartTime) * 1000)
        }
        print("PERF compile ms=\(ms(compile)) updating ms=\(ms(update)) apply4K_RGBA16F gpu ms=\(apply)")
        #expect(ms(compile) < 50)
        #expect(ms(update) < 1)
        #expect(apply < 33, "4K frame within a 30 fps budget")
    }
}
