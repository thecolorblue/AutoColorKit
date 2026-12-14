@preconcurrency import AVFoundation
@testable import AutoColorCore
@testable import AutoColorRender
import AutoColorTestSupport
import CoreVideo
import Foundation
import simd
import Testing

/// F.1 CPU (Double) vs GPU (Float) parity and C.2 code-value transport.
@Suite("Metal parity", .serialized)
struct MetalParityTests {
    let processor = try! MetalColorProcessor()

    func cpuRender(_ e: SIMD3<Float>, input: ColorSpaceProfile, grade: GradeParameters, output: OutputConfiguration, look: LoadedLUT? = nil) throws -> SIMD3<Double> {
        let it = try InputTransform(profile: input, normalization: InputNormalization())
        let pipe = CPURenderPipeline(parameters: grade, output: try OutputTransform(output), userLook: look)
        return pipe.render(it.toLinearDWG(SIMD3<Double>(e))).encoded
    }

    @Test("Full pipeline RGB half → RGB half matches CPU within 2e-3", arguments: [ColorSpaceProfile.rec709SDR, .rec2020HLG, .rec2020PQ])
    func parity(input: ColorSpaceProfile) throws {
        let w = 16, h = 8
        let src = Fixtures.pixelBuffer(width: w, height: h, format: kCVPixelFormatType_64RGBAHalf)
        let dst = Fixtures.pixelBuffer(width: w, height: h, format: kCVPixelFormatType_64RGBAHalf)
        let color: (Int, Int) -> SIMD3<Float> = { x, y in SIMD3(Float(x) / 15, Float(y) / 7, 0.5 * Float(x + y) / 22) }
        Fixtures.fillHalf(src, color)
        var g = GradeParameters.identity
        g.exposure = 0.3; g.temperature = 0.2; g.tint = -0.1; g.contrast = 1.2; g.shadows = 0.2; g.highlights = -0.2
        g.saturation = 1.1; g.vibrance = 0.2; g.liftMaster = 0.01; g.gammaMaster = 0.05; g.gainRGB = SIMD3(1, 1.02, 0.98)
        let out = OutputConfiguration.recommended(input: input, output: .rec709SDR)
        let look = try CinematicLook.tealOrange.makeLUT(size: 17)
        let cfg = try GPUStaticConfiguration(inputProfile: input, normalization: InputNormalization(), output: out)
        var ls = GPULookState()
        ls.lookEnabled = true
        ls.lookSize = 17
        let params = GPUParameterBlock.make(config: cfg, layout: try SourcePixelLayout.from(pixelFormat: kCVPixelFormatType_64RGBAHalf),
                                            grade: g, look: ls)
        try processor.render(source: src, destination: dst, parameters: params, look: try processor.upload(look.lut),
                             residualLeft: nil, residualRight: nil)
        var maxErr = 0.0
        for y in 0..<h {
            for x in 0..<w {
                let e = SIMD3<Float>(Float(Float16(color(x, y).x)), Float(Float16(color(x, y).y)), Float(Float16(color(x, y).z)))
                let cpu = try cpuRender(e, input: input, grade: g, output: out, look: look)
                let gpu = SIMD3<Double>(Fixtures.readHalf(dst, x: x, y: y))
                maxErr = max(maxErr, simd_reduce_max(simd_abs(cpu - gpu)))
            }
        }
        #expect(maxErr < 2e-3, "max error \(maxErr)")
    }

    @Test("x420 → x420 SDR bypass identity preserves code values within 1")
    func codeValues() throws {
        let w = 8, h = 4
        let src = Fixtures.pixelBuffer(width: w, height: h, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        let dst = Fixtures.pixelBuffer(width: w, height: h, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        CVPixelBufferLockBaseAddress(src, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(src, plane)!
            let row = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
            let pw = CVPixelBufferGetWidthOfPlane(src, plane), ph = CVPixelBufferGetHeightOfPlane(src, plane)
            for y in 0..<ph {
                let p = (base + y * row).assumingMemoryBound(to: UInt16.self)
                for x in 0..<(plane == 0 ? pw : pw * 2) { p[x] = UInt16(plane == 0 ? 500 : (x % 2 == 0 ? 540 : 480)) << 6 }
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])
        let cfg = try GPUStaticConfiguration(inputProfile: .rec709SDR, normalization: InputNormalization(),
                                             output: .recommended(input: .rec709SDR, output: .rec709SDR), siting: .topLeft)
        let params = GPUParameterBlock.make(config: cfg, layout: try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(src)),
                                            grade: .identity, look: GPULookState())
        try processor.render(source: src, destination: dst, parameters: params, look: nil, residualLeft: nil, residualRight: nil)
        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let y0 = CVPixelBufferGetBaseAddressOfPlane(dst, 0)!.assumingMemoryBound(to: UInt16.self)[5] >> 6
        let c = CVPixelBufferGetBaseAddressOfPlane(dst, 1)!.assumingMemoryBound(to: UInt16.self)
        #expect(abs(Int(y0) - 500) <= 1)
        #expect(abs(Int(c[2] >> 6) - 540) <= 1 && abs(Int(c[3] >> 6) - 480) <= 1)
    }

    @Test("Analysis kernels: linear conversion and exact box proxy")
    func analysisKernels() throws {
        let w = 64, h = 36
        let src = Fixtures.pixelBuffer(width: w, height: h, format: kCVPixelFormatType_64RGBAHalf)
        Fixtures.fillHalf(src) { x, _ in SIMD3(repeating: x < 32 ? 0.25 : 0.75) }
        let cfg = try GPUStaticConfiguration(inputProfile: .rec709SDR, normalization: InputNormalization(),
                                             output: .recommended(input: .rec709SDR, output: .rec709SDR))
        let params = GPUParameterBlock.make(config: cfg, layout: try SourcePixelLayout.from(pixelFormat: kCVPixelFormatType_64RGBAHalf),
                                            grade: nil, look: GPULookState())
        let r = try processor.analyze(source: src, parameters: params, proxyWidth: 16, proxyHeight: 9, includeFullResolution: true)
        #expect(r.full?.count == w * h && r.proxy.count == 144)
        let expectLeft = pow(0.25, 2.4)
        #expect(abs(Double(r.proxy[0].x) - expectLeft) < 1e-4)
        #expect(abs(Double(r.full![0].y) - expectLeft) < 1e-4)
    }

    @Test("Pixel layouts and parameter block")
    func layouts() throws {
        #expect(throws: AutoColorError.self) { try SourcePixelLayout.from(pixelFormat: 0x1234) }
        for f in [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                  kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, kCVPixelFormatType_32BGRA] {
            #expect(try SourcePixelLayout.from(pixelFormat: f).pixelFormat == f)
        }
        let cfg = try GPUStaticConfiguration(inputProfile: .rec2020HLG, normalization: InputNormalization(),
                                             output: .recommended(input: .rec2020HLG, output: .rec2020PQ), siting: .center)
        let p = GPUParameterBlock.make(config: cfg, layout: try SourcePixelLayout.from(pixelFormat: kCVPixelFormatType_32BGRA), grade: nil, look: GPULookState())
        #expect(p.count == GPUIndex.count && p[GPUIndex.gradeOn] == 0 && p[GPUIndex.inSiting] == 1)
        #expect(p[GPUIndex.outTF] == GPUParameterBlock.transferCode(.pq))
    }

    @Test("BGRA destination and mismatched sizes")
    func bgra() throws {
        let src = Fixtures.pixelBuffer(width: 8, height: 8, format: kCVPixelFormatType_32BGRA)
        let dst = Fixtures.pixelBuffer(width: 8, height: 8, format: kCVPixelFormatType_32BGRA)
        let cfg = try GPUStaticConfiguration(inputProfile: .rec709SDR, normalization: InputNormalization(),
                                             output: .recommended(input: .rec709SDR, output: .rec709SDR))
        let p = GPUParameterBlock.make(config: cfg, layout: try SourcePixelLayout.from(pixelFormat: kCVPixelFormatType_32BGRA), grade: .identity, look: GPULookState())
        try processor.render(source: src, destination: dst, parameters: p, look: nil, residualLeft: nil, residualRight: nil)
        let other = Fixtures.pixelBuffer(width: 4, height: 4, format: kCVPixelFormatType_32BGRA)
        #expect(throws: AutoColorError.self) { try processor.render(source: src, destination: other, parameters: p, look: nil, residualLeft: nil, residualRight: nil) }
        let odd = Fixtures.pixelBuffer(width: 8, height: 8, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(throws: AutoColorError.self) { try processor.render(source: src, destination: odd, parameters: p, look: nil, residualLeft: nil, residualRight: nil) }
    }
}

@Suite("Export path", .serialized)
struct ExportTests {
    @Test("Streams a synthetic SDR asset with correct tags, timing, and frame count", arguments: [ExportCodec.hevcMain10, .hevc8Bit, .proRes422])
    func export(codec: ExportCodec) async throws {
        // Devices without an encoder (e.g. ProRes on the iOS Simulator / non-Pro iPhones) must report it, not fail later.
        do { try VideoGradeExporter.checkEncoderAvailable(codec) } catch AutoColorError.encoderUnavailable {
            return
        }
        let src = Fixtures.temporaryURL("src.mov")
        let out = Fixtures.temporaryURL("out.mov")
        defer { try? FileManager.default.removeItem(at: src); try? FileManager.default.removeItem(at: out) }
        try await Fixtures.writeSDRVideo(to: src, frames: 12) { i, x, _ in SIMD3(repeating: Float(x) / 128 * 0.8 + Float(i) * 0.01) }
        let asset = AVURLAsset(url: src)
        let (_, info) = try await AssetInspector.videoTrack(of: asset)
        let detected = try AssetInspector.detectProfile(info.formatDescription, override: nil, allowSDRFallback: false)
        #expect(detected.profile.primaries == .rec709)
        let config = ColorPipelineConfiguration(output: .recommended(input: .rec709SDR, output: .rec709SDR))
        let prov = TimelineProvenance(sourceSHA256: "x", durationSeconds: info.durationSeconds, inputProfile: detected.profile,
                                      inputNormalization: InputNormalization())
        let job = ExportJob(assetURL: src, outputURL: out, timeline: .constant(.identity, provenance: prov), configuration: config,
                            inputProfile: detected.profile, userLook: nil, residuals: [:], codec: codec)
        let exporter = VideoGradeExporter(processor: try MetalColorProcessor())
        let (frames, events) = try await exporter.export(job, progress: nil)
        #expect(frames == 12)
        #expect(events.contains { $0.code == "encoderSettings" })
        let (_, outInfo) = try await AssetInspector.videoTrack(of: AVURLAsset(url: out))
        let ext = CMFormatDescriptionGetExtensions(outInfo.formatDescription) as? [String: Any] ?? [:]
        #expect(ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String == String(kCMFormatDescriptionColorPrimaries_ITU_R_709_2))
        #expect(abs(outInfo.durationSeconds - info.durationSeconds) < 1e-3)
    }

    @Test("Writer settings reject HDR on 8-bit HEVC and metadata detection rules")
    func settings() throws {
        let hdr = OutputConfiguration.recommended(input: .rec2020HLG, output: .rec2020HLG)
        #expect(throws: AutoColorError.self) { try VideoGradeExporter.videoSettings(codec: .hevc8Bit, output: hdr, width: 64, height: 64, fps: 30) }
        let s = try VideoGradeExporter.videoSettings(codec: .hevcMain10, output: hdr, width: 64, height: 64, fps: .nan)
        #expect(s.pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(VideoGradeExporter.colorProperties(OutputConfiguration.recommended(input: .rec2020PQ, output: .rec2020PQ))[AVVideoTransferFunctionKey] == AVVideoTransferFunction_SMPTE_ST_2084_PQ)
        #expect(VideoGradeExporter.colorProperties(OutputConfiguration.recommended(input: .displayP3SDR, output: .displayP3SDR))[AVVideoColorPrimariesKey] == AVVideoColorPrimaries_P3_D65)
        #expect(AssetInspector.decodePixelFormat(bitDepth: 10, range: .full) == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        #expect(AssetInspector.decodePixelFormat(bitDepth: 8, range: .full) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)

        func fd(_ ext: [String: Any]) -> CMFormatDescription {
            var f: CMFormatDescription?
            CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_HEVC, width: 16, height: 16, extensions: ext as CFDictionary, formatDescriptionOut: &f)
            return f!
        }
        let hlg = fd([kCMFormatDescriptionExtension_ColorPrimaries as String: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
                      kCMFormatDescriptionExtension_TransferFunction as String: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG,
                      kCMFormatDescriptionExtension_YCbCrMatrix as String: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020])
        let d = try AssetInspector.detectProfile(hlg, override: nil, allowSDRFallback: false)
        #expect(d.profile == .rec2020HLG && d.bitDepth == 10)
        let contradictory = fd([kCMFormatDescriptionExtension_ColorPrimaries as String: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
                                kCMFormatDescriptionExtension_TransferFunction as String: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG,
                                kCMFormatDescriptionExtension_YCbCrMatrix as String: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2])
        #expect(throws: AutoColorError.self) { try AssetInspector.detectProfile(contradictory, override: nil, allowSDRFallback: false) }
        let over = try AssetInspector.detectProfile(contradictory, override: .rec709SDR, allowSDRFallback: false)
        #expect(over.diagnostics.contains { $0.code == "inputProfileOverridden" })
        let empty = fd([:])
        #expect(throws: AutoColorError.self) { try AssetInspector.detectProfile(empty, override: nil, allowSDRFallback: false) }
        #expect(try AssetInspector.detectProfile(empty, override: nil, allowSDRFallback: true).confidence == 0.5)
        let pq = fd([kCMFormatDescriptionExtension_ColorPrimaries as String: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
                     kCMFormatDescriptionExtension_TransferFunction as String: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ])
        #expect(try AssetInspector.detectProfile(pq, override: nil, allowSDRFallback: false).profile.transferFunction == .pq)
        let p3 = fd([kCMFormatDescriptionExtension_ColorPrimaries as String: kCMFormatDescriptionColorPrimaries_P3_D65,
                     kCMFormatDescriptionExtension_TransferFunction as String: kCMFormatDescriptionTransferFunction_ITU_R_709_2])
        #expect(try AssetInspector.detectProfile(p3, override: nil, allowSDRFallback: false).profile.primaries == .displayP3)
        let p3Untagged = fd([kCMFormatDescriptionExtension_ColorPrimaries as String: kCMFormatDescriptionColorPrimaries_P3_D65])
        #expect(throws: AutoColorError.self) { try AssetInspector.detectProfile(p3Untagged, override: nil, allowSDRFallback: false) }
        let appleLog = try AssetInspector.detectProfile(empty, override: nil, allowSDRFallback: false, hints: .init(appleLog: true))
        #expect(appleLog.profile.transferFunction == .appleLog && appleLog.profile.primaries == .rec2020 && appleLog.confidence == 0.95)
        let dv = try AssetInspector.detectProfile(hlg, override: nil, allowSDRFallback: false, hints: .init(dolbyVision: true))
        #expect(dv.confidence == 0.95 && dv.diagnostics.contains { $0.code == "dolbyVisionBaseLayerUsed" })
        // Untagged HEVC Main 10 (hvcC profile_idc 2, bitDepthLumaMinus8 = 2) is 10-bit and must not use the 8-bit SDR fallback.
        var hvcC = [UInt8](repeating: 0, count: 23)
        hvcC[0] = 1
        hvcC[1] = 0x02
        hvcC[17] = 2
        hvcC[18] = 2
        let main10 = fd([kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: ["hvcC": Data(hvcC)]])
        #expect(throws: AutoColorError.self) { try AssetInspector.detectProfile(main10, override: nil, allowSDRFallback: true) }
        #expect(try AssetInspector.detectProfile(main10, override: .rec2020HLG, allowSDRFallback: true).bitDepth == 10)
        let dvAtoms = fd([kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: ["dvvC": Data([1, 0])]])
        #expect(AssetInspector.dolbyVisionAtoms(dvAtoms))
        let sited = fd([kCMFormatDescriptionExtension_ChromaLocationTopField as String: kCMFormatDescriptionChromaLocation_Center])
        #expect(AssetInspector.chromaSiting(sited, override: nil) == .center)
        #expect(AssetInspector.chromaSitingDiagnostic(sited, override: .left)?.code == "chromaSitingOverride")
        #expect(AssetInspector.chromaSitingDiagnostic(sited, override: .center) == nil)
        #expect(AssetInspector.chromaSiting(empty, override: .topLeft) == .topLeft)
        #expect(AssetInspector.chromaSiting(empty, override: nil) == .left)
    }
}
