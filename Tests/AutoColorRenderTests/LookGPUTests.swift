@testable import AutoColorCore
@testable import AutoColorRender
import AutoColorTestSupport
import CoreImage
import CoreVideo
import Foundation
import Metal
import simd
import Testing

/// Shared GPU helpers. Every test owns its objects (no shared mutable state).
struct GPUHarness {
    let device: MTLDevice
    let library: LookShaderLibrary
    let queue: MTLCommandQueue

    init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw AutoColorError.invalidConfiguration("no Metal device") }
        device = d
        queue = q
        library = try LookShaderLibrary(device: d)
    }

    func texture(_ values: [SIMD3<Float>]) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: values.count, height: 1, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .shared
        let t = device.makeTexture(descriptor: d)!
        let px = values.map { SIMD4<Float>($0, 1) }
        t.replace(region: MTLRegionMake2D(0, 0, values.count, 1), mipmapLevel: 0, withBytes: px, bytesPerRow: values.count * 16)
        return t
    }

    func read(_ t: MTLTexture) -> [SIMD3<Float>] {
        var px = [SIMD4<Float>](repeating: .zero, count: t.width * t.height)
        t.getBytes(&px, bytesPerRow: t.width * 16, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
        return px.map { SIMD3($0.x, $0.y, $0.z) }
    }

    /// Renders probe values through a compiled look on the GPU.
    func run(_ compiled: CompiledLook, _ values: [SIMD3<Float>]) throws -> [SIMD3<Float>] {
        let src = texture(values), dst = texture(values)
        let cb = queue.makeCommandBuffer()!
        try LookRenderer.encode(compiled, source: src, destination: dst, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        return read(dst)
    }
}

/// F.1 GPU tolerance, relative for values outside [-1, 1] (log/linear decodes and HDR outputs).
func gpuClose(_ gpu: SIMD3<Float>, _ cpu: SIMD3<Double>, tol: Double = 2e-3) -> Bool {
    let g = SIMD3<Double>(gpu)
    return (0..<3).allSatisfy { abs(g[$0] - cpu[$0]) <= tol * max(1, abs(cpu[$0])) || (!cpu[$0].isFinite) }
}

@Suite("L3 GPU look application", .serialized)
struct LookGPUTests {
    let gpu = try! GPUHarness()

    static var probes: [SIMD3<Float>] {
        LookProbes.unit.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }
            + [SIMD3(0, 0, 0), SIMD3(1, 1, 1), SIMD3(0.18, 0.18, 0.18), SIMD3(0.5, 0.2, 0.1)]
    }

    @Test("Every operation: analytic GPU matches Look.evaluate (F.1 GPU tolerance)",
          arguments: LookProbes.everyOperation + LookProbes.extendedOperations)
    func analyticParity(op: ColorOperation) throws {
        let look = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [op])
        let compiled = try LookCompiler.compile(look, library: gpu.library, options: LookCompileOptions(strategy: .analytic))
        #expect(compiled.strategy == .analytic)
        let out = try gpu.run(compiled, Self.probes)
        for (x, g) in zip(Self.probes, out) {
            let c = look.evaluateDouble(SIMD3<Double>(x))
            #expect(gpuClose(g, c), "\(op.tag) at \(x): gpu \(g) cpu \(c)")
        }
    }

    /// B.1 path 1: the precompiled `default.metallib` produced by `xcodebuild` (skipped when that build is absent).
    @Test("Precompiled metallib path (B.1 path 1) meets F.1 GPU parity")
    func precompiledLibrary() throws {
        guard HostSourceTree.available else { return }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(".build/macos/Build/Products/Debug/AutoColorKit_AutoColorRender.bundle/Contents/Resources/default.metallib")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let metallib = try LookShaderLibrary(device: gpu.device, library: try gpu.device.makeLibrary(URL: url))
        for op in LookProbes.everyOperation + LookProbes.extendedOperations.prefix(8) {
            let look = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [op])
            // Xcode compiles the metallib with its default math mode; both paths must meet F.1 against the CPU.
            let a = try gpu.run(try LookCompiler.compile(look, library: metallib), Self.probes)
            for (x, g) in zip(Self.probes, a) { #expect(gpuClose(g, look.evaluateDouble(SIMD3<Double>(x))), "\(op.tag) metallib at \(x)") }
        }
    }

    @Test("Every operation: baked strategy executes the baked LUT exactly as the CPU does",
          arguments: LookProbes.everyOperation)
    func bakedParity(op: ColorOperation) throws {
        let look = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [op])
        let compiled = try LookCompiler.compile(look, library: gpu.library, options: LookCompileOptions(strategy: .bakedLUT, lutSize: 17))
        #expect(compiled.strategy == .bakedLUT && compiled.bakeError != nil)
        let cpuBaked = try look.baked(size: 17)
        let out = try gpu.run(compiled, Self.probes)
        for (x, g) in zip(Self.probes, out) {
            #expect(gpuClose(g, cpuBaked.lut.sample(SIMD3<Double>(x))), "\(op.tag) baked at \(x)")
        }
    }

    @Test("Multi-op creative and output-transform chains, including blends")
    func chains() throws {
        let sdr = OutputConfiguration.recommended(input: .rec2020HLG, output: .rec709SDR)
        let hdr = OutputConfiguration.recommended(input: .rec2020HLG, output: .rec2020HLG)
        var g = GradeParameters.identity
        g.exposure = 0.4
        g.contrast = 1.2
        g.saturation = 1.1
        let looks = [
            try CinematicLook.tealOrange.toLook().then(Look.outputTransform(from: .dwgDI, to: sdr)),
            try g.toLook().then(Look.outputTransform(from: .dwgDI, to: hdr)),
            Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.blend(Blend(a: [.saturation(0.5)], b: [.exposure(stops: 1), .contrast(ContrastOp(amount: 1.3))], amount: 0.3))]),
            try Self.warmFilmHalf().toLook().intensity(0.7),
        ]
        for look in looks {
            let compiled = try LookCompiler.compile(look, library: gpu.library)
            #expect(compiled.strategy == .analytic, "\(look.name ?? "")")
            let out = try gpu.run(compiled, Self.probes)
            for (x, o) in zip(Self.probes, out) {
                #expect(gpuClose(o, look.evaluateDouble(SIMD3<Double>(x))), "\(look.name ?? "") at \(x)")
            }
        }
    }

    static func warmFilmHalf() -> CinematicLook {
        var c = CinematicLook.warmFilm
        c.strength = 0.6
        return c
    }

    @Test("Strategy selection: >16 slots or >2 sampled ops bake; HDR chains with LUTs use hybrid")
    func strategies() throws {
        let many = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: Array(repeating: .saturation(1.01), count: 17))
        #expect(try LookCompiler.compile(many, library: gpu.library).strategy == .bakedLUT)
        let lut = ColorOperation.lut3D(try LookLUT3D(lut: try LUT3D.generate(size: 5) { $0 * 0.9 }))
        let threeLUTs = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [lut, lut, lut])
        #expect(try LookCompiler.compile(threeLUTs, library: gpu.library).strategy == .bakedLUT)
        let sampledBlend = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.blend(Blend(a: [], b: [lut], amount: 0.5))])
        #expect(try LookCompiler.compile(sampledBlend, library: gpu.library).strategy == .bakedLUT)
        let hdr = OutputConfiguration.recommended(input: .rec2020HLG, output: .rec2020HLG)
        // HLG display signal → linear DWG → DI (explicit ops; a ColorSpace conversion would demand a tone mapper).
        let toDI: [ColorOperation] = [.transfer(.hlg(referenceWhiteNits: 203, peakNits: 1000, systemGamma: nil), .decode),
                                      .gamut(from: .rec2020, to: .dwg, adaptation: .bradford), .transfer(.standard(.davinciIntermediate), .encode)]
        let withLUTs = try Look(inputSpace: .rec2100HLG, outputSpace: .dwgDI, operations: toDI + [lut, lut, lut])
            .then(Look.outputTransform(from: .dwgDI, to: hdr))
        let compiled = try LookCompiler.compile(withLUTs, library: gpu.library)
        #expect(compiled.strategy == .hybrid)
        let out = try gpu.run(compiled, Self.probes)
        for (x, o) in zip(Self.probes, out) {
            #expect(gpuClose(o, withLUTs.evaluateDouble(SIMD3<Double>(x)), tol: Double(compiled.bakeError ?? 0) + 5e-3))
        }
    }

    @Test("updating(look:) reuses the pipeline for parameter edits and detects structure changes")
    func updating() throws {
        let a = CinematicLook.tealOrange.toLook()
        let compiled = try LookCompiler.compile(a, library: gpu.library)
        var edited = CinematicLook.tealOrange
        edited.contrast = 1.4
        let b = edited.toLook()
        let updated = try #require(compiled.updating(look: b))
        #expect(updated.pipelines.rgbaToRGBA === compiled.pipelines.rgbaToRGBA)
        #expect(updated.uniforms !== compiled.uniforms)
        let outA = try gpu.run(compiled, Self.probes), outB = try gpu.run(updated, Self.probes)
        for (x, (oa, ob)) in zip(Self.probes, zip(outA, outB)) {
            #expect(gpuClose(oa, a.evaluateDouble(SIMD3<Double>(x))) && gpuClose(ob, b.evaluateDouble(SIMD3<Double>(x))))
        }
        #expect(compiled.updating(look: Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.saturation(2)])) == nil)
        let lutLook = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.lut3D(try LookLUT3D(lut: try LUT3D.generate(size: 5) { $0 }))])
        let lc = try LookCompiler.compile(lutLook, library: gpu.library)
        let otherLUT = Look(inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.lut3D(try LookLUT3D(lut: try LUT3D.generate(size: 5) { $0 * 0.5 }))])
        #expect(lc.updating(look: otherLUT) == nil, "sampled payload change requires a recompile")
    }

    @Test("Core Image path matches the MTLTexture path")
    func coreImageParity() throws {
        let look = try Look(inputSpace: .sRGB, outputSpace: .sRGB, operations: [.cdl(CDL(slope: SIMD3(1.1, 0.95, 0.9), saturation: 1.2)),
                                                                                .contrast(ContrastOp(amount: 1.15, pivot: 0.45))]).intensity(1)
        let compiled = try LookCompiler.compile(look, library: gpu.library)
        let w = 16, h = 4
        var px = [Float](repeating: 1, count: w * h * 4)
        var values = [SIMD3<Float>]()
        for i in 0..<(w * h) {
            let v = SIMD3<Float>(Float(i % w) / Float(w - 1), Float(i / w) / Float(h - 1), 0.5 * Float(i % 5) / 4)
            values.append(v)
            px[4 * i] = v.x; px[4 * i + 1] = v.y; px[4 * i + 2] = v.z
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let data = Data(bytes: px, count: px.count * 4)
        let img = CIImage(bitmapData: data, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: srgb)
        let ctx = CIContext(mtlDevice: gpu.device, options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                                             .workingFormat: CIFormat.RGBAh])
        var out = [Float](repeating: 0, count: w * h * 4)
        ctx.render(img.applying(compiled), toBitmap: &out, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                   format: .RGBAf, colorSpace: srgb)
        let direct = try gpu.run(compiled, values)
        // Core Image's bitmap origin is bottom-left; compare row-flipped.
        var worst: Float = 0
        for y in 0..<h {
            for x in 0..<w {
                let ci = SIMD3(out[4 * ((h - 1 - y) * w + x)], out[4 * ((h - 1 - y) * w + x) + 1], out[4 * ((h - 1 - y) * w + x) + 2])
                let alt = SIMD3(out[4 * (y * w + x)], out[4 * (y * w + x) + 1], out[4 * (y * w + x) + 2])
                let d = min(simd_reduce_max(simd_abs(ci - direct[y * w + x])), simd_reduce_max(simd_abs(alt - direct[y * w + x])))
                worst = max(worst, d)
            }
        }
        #expect(worst < 4e-3, "Core Image vs Metal max error \(worst)")
    }

    @Test("CVPixelBuffer paths: RGBA half, and 10-bit 4:2:0 / 4:2:2 YCbCr in and out")
    func pixelBuffers() throws {
        let look = Look(inputSpace: .rec709, outputSpace: .rec709, operations: [.saturation(1.2), .exposure(stops: 0.1)])
        let compiled = try LookCompiler.compile(look, library: gpu.library, options: LookCompileOptions(videoSurfaces: true))
        var cacheOut: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, gpu.device, nil, &cacheOut)
        let cache = try #require(cacheOut)
        let w = 16, h = 8
        let color: (Int, Int) -> SIMD3<Float> = { x, y in SIMD3(Float(x) / 15, Float(y) / 7, 0.4) }
        let src = Fixtures.pixelBuffer(width: w, height: h, format: kCVPixelFormatType_64RGBAHalf)
        Fixtures.fillHalf(src, color)
        let dst = Fixtures.pixelBuffer(width: w, height: h, format: kCVPixelFormatType_64RGBAHalf)
        var cb = gpu.queue.makeCommandBuffer()!
        let report = try LookRenderer.encode(compiled, source: src, destination: dst, textureCache: cache, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        #expect(report.untaggedSource)
        for y in 0..<h { for x in 0..<w {
            let e = SIMD3<Float>(Float(Float16(color(x, y).x)), Float(Float16(color(x, y).y)), Float(Float16(color(x, y).z)))
            #expect(gpuClose(Fixtures.readHalf(dst, x: x, y: y), look.evaluateDouble(SIMD3<Double>(e))))
        } }
        // RGBA → YCbCr → RGBA (identity look) round trip stays within a few 10-bit code values.
        let identity = try LookCompiler.compile(Look.identity(.rec709), library: gpu.library, options: LookCompileOptions(videoSurfaces: true))
        for format in [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange] {
            let yuv = Fixtures.pixelBuffer(width: w, height: h, format: format)
            let back = Fixtures.pixelBuffer(width: w, height: h, format: kCVPixelFormatType_64RGBAHalf)
            let flat = Fixtures.pixelBuffer(width: w, height: h, format: kCVPixelFormatType_64RGBAHalf)
            Fixtures.fillHalf(flat) { _, _ in SIMD3(0.3, 0.5, 0.7) }
            cb = gpu.queue.makeCommandBuffer()!
            try LookRenderer.encode(identity, source: flat, destination: yuv, textureCache: cache, commandBuffer: cb)
            try LookRenderer.encode(identity, source: yuv, destination: back, textureCache: cache, commandBuffer: cb)
            cb.commit()
            cb.waitUntilCompleted()
            for y in 0..<h { for x in 0..<w {
                #expect(simd_reduce_max(simd_abs(Fixtures.readHalf(back, x: x, y: y) - SIMD3(0.3, 0.5, 0.7))) < 4e-3)
            } }
        }
        // Strict mode rejects a mismatching tag.
        CVBufferSetAttachment(src, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(src, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        cb = gpu.queue.makeCommandBuffer()!
        #expect(throws: AutoColorError.self) {
            try LookRenderer.encode(compiled, source: src, destination: dst, textureCache: cache, commandBuffer: cb,
                                    options: LookRenderOptions(strictColorSpace: true))
        }
        let lenient = try LookRenderer.encode(compiled, source: src, destination: dst, textureCache: cache, commandBuffer: cb)
        #expect(lenient.colorSpaceMismatch)
        cb.commit()
        cb.waitUntilCompleted()
    }

    @Test("HDR statistics: GPU reduction matches CPU MaxCLL/MaxFALL; merge is pure accumulation")
    func hdrStatistics() throws {
        let nits: [Float] = [0, 1, 50, 100, 203, 400, 1000, 4000]
        var values = [SIMD3<Float>]()
        for (i, n) in nits.enumerated() { values.append(SIMD3(Float(Transfer.encodePQNits(Double(n))), Float(Transfer.encodePQNits(Double(n) * 0.5)), Float(Transfer.encodePQNits(Double(i))))) }
        let tex = gpu.texture(values)
        let cb = gpu.queue.makeCommandBuffer()!
        let handle = try HDRStatistics.measure(tex, space: .rec2100PQ, commandBuffer: cb, library: gpu.library)
        cb.commit()
        cb.waitUntilCompleted()
        let f = handle.result()
        #expect(abs(f.maxRGBNits - 4000) / 4000 < 2e-3)
        let fall = nits.enumerated().map { max($1, Float($0)) }.reduce(0, +) / Float(nits.count)
        #expect(abs(f.averageMaxRGBNits - fall) / fall < 2e-3)
        #expect(f.histogram.reduce(0, +) == UInt32(nits.count))
        let clip = HDRStatistics.merge(HDRStatistics.merge(.empty, f), f)
        #expect(clip.frameCount == 2 && clip.maxCLL == f.maxRGBNits && clip.histogram.reduce(0, +) == UInt64(2 * nits.count))
        #expect(clip.contentLightLevel.maxCLL >= 4000)
    }

    @Test("Randomized-order parallel compiles and renders are deterministic")
    func parallelStatelessness() async throws {
        let looks = [CinematicLook.tealOrange.toLook(), CinematicLook.warmFilm.toLook(), CinematicLook.coolNoir.toLook()]
        let reference = try looks.map { try gpu.run(LookCompiler.compile($0, library: gpu.library), Self.probes) }
        let lib = gpu.library
        let probes = Self.probes
        var order = Array(0..<12)
        var rng = SplitMix64(seed: 0x9A2A_11E1)
        order.sort { _, _ in rng.next() % 2 == 0 }
        let results = try await withThrowingTaskGroup(of: (Int, [SIMD3<Float>]).self) { group in
            for i in order {
                group.addTask {
                    let h = try GPUHarness()
                    let compiled = try LookCompiler.compile(looks[i % 3], library: lib)
                    return (i, try h.run(compiled, probes))
                }
            }
            var out = [(Int, [SIMD3<Float>])]()
            for try await r in group { out.append(r) }
            return out
        }
        for (i, r) in results { #expect(r == reference[i % 3]) }
    }
}
