@preconcurrency import AVFoundation
import AutoColorCore
import CoreMedia
import Foundation
import Metal
import VideoToolbox

/// Everything the exporter needs to render a frozen timeline.
package struct ExportJob: Sendable {
    package var assetURL: URL
    package var outputURL: URL
    package var timeline: GradeTimeline
    package var configuration: ColorPipelineConfiguration
    package var inputProfile: ColorSpaceProfile
    package var userLook: LoadedLUT?
    package var residuals: [UUID: LUT3D]
    package var codec: ExportCodec

    package init(assetURL: URL, outputURL: URL, timeline: GradeTimeline, configuration: ColorPipelineConfiguration,
                 inputProfile: ColorSpaceProfile, userLook: LoadedLUT?, residuals: [UUID: LUT3D], codec: ExportCodec) {
        self.assetURL = assetURL
        self.outputURL = outputURL
        self.timeline = timeline
        self.configuration = configuration
        self.inputProfile = inputProfile
        self.userLook = userLook
        self.residuals = residuals
        self.codec = codec
    }
}

/// Streams reader → Metal renderer → writer (Render and Export Path, C.3, G.9).
package actor VideoGradeExporter {
    private let processor: MetalColorProcessor
    /// Measured light levels of the current export (two-pass), attached to every output frame.
    private var lightLevel: ClipStats?
    /// Light levels of the last completed export.
    package private(set) var lastLightLevel: ClipStats?

    package init(processor: MetalColorProcessor) { self.processor = processor }

    package static func colorProperties(_ out: OutputConfiguration) -> [String: String] {
        switch out.profile.transferFunction {
        case .hlg:
            return [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        case .pq:
            return [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        default:
            let prim = out.profile.primaries == .displayP3 ? AVVideoColorPrimaries_P3_D65 : AVVideoColorPrimaries_ITU_R_709_2
            return [AVVideoColorPrimariesKey: prim, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        }
    }

    /// Writer settings and the pixel format fed to the encoder (G.9 verified inputs).
    package static func videoSettings(codec: ExportCodec, output: OutputConfiguration, width: Int, height: Int,
                                      fps: Float) throws -> (settings: [String: Any], pixelFormat: OSType) {
        let nominal = fps.isFinite && fps > 0 ? Double(fps) : 30
        let color = colorProperties(output)
        switch codec {
        case .hevcMain10:
            let bitrate = Int((Double(width * height) * nominal * 0.40).rounded(.up))
            return ([AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
                     AVVideoColorPropertiesKey: color,
                     AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate,
                                                       AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
                                                       AVVideoMaxKeyFrameIntervalDurationKey: 2.0,
                                                       AVVideoAllowFrameReorderingKey: true]],
                    output.profile.range == .full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        case .hevc8Bit:
            guard !output.profile.isHDR else { throw AutoColorError.invalidConfiguration("HEVC 8-bit rejects HDR output") }
            let bitrate = Int((Double(width * height) * nominal * 0.25).rounded(.up))
            return ([AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
                     AVVideoColorPropertiesKey: color,
                     AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate,
                                                       AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                                                       AVVideoMaxKeyFrameIntervalDurationKey: 2.0,
                                                       AVVideoAllowFrameReorderingKey: true]],
                    kCVPixelFormatType_32BGRA)
        case .proRes422, .proRes422HQ, .proRes4444:
            let type: AVVideoCodecType = codec == .proRes422 ? .proRes422 : codec == .proRes422HQ ? .proRes422HQ : .proRes4444
            return ([AVVideoCodecKey: type, AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoColorPropertiesKey: color],
                    kCVPixelFormatType_64RGBAHalf)
        }
    }

    /// Exports the job. Returns frame count and diagnostics.
    package func export(_ job: ExportJob, progress: (@Sendable (Double) -> Void)?) async throws -> (frames: Int, events: [Diagnostic]) {
        let fm = FileManager.default
        if fm.fileExists(atPath: job.outputURL.path) { try fm.removeItem(at: job.outputURL) }
        do {
            return try await run(job, progress: progress)
        } catch {
            try? fm.removeItem(at: job.outputURL)
            if Task.isCancelled { throw AutoColorError.cancelled }
            throw error
        }
    }

    private func run(_ job: ExportJob, progress: (@Sendable (Double) -> Void)?) async throws -> (frames: Int, events: [Diagnostic]) {
        let asset = AVURLAsset(url: job.assetURL)
        let (track, info) = try await AssetInspector.videoTrack(of: asset)
        let hints = await AssetInspector.inputHints(asset: asset, formatDescription: info.formatDescription)
        let detected = try AssetInspector.detectProfile(info.formatDescription, override: job.inputProfile, allowSDRFallback: true, hints: hints)
        let siting = AssetInspector.chromaSiting(info.formatDescription, override: job.configuration.inputChromaSiting)
        let staticConfig = try GPUStaticConfiguration(inputProfile: job.inputProfile, normalization: job.configuration.inputNormalization,
                                                      output: job.configuration.output, siting: siting)
        let width = Int(info.naturalSize.width), height = Int(info.naturalSize.height)
        var (settings, writerFormat) = try Self.videoSettings(codec: job.codec, output: job.configuration.output, width: width,
                                                              height: height, fps: info.nominalFrameRate)
        try Self.checkEncoderAvailable(job.codec)
        Self.propagateGeometry(from: info.formatDescription, into: &settings)
        var events = detected.diagnostics
        var lightLevel: ClipStats?
        if job.configuration.maxCLLPolicy == .twoPass {
            guard job.configuration.output.profile.isHDR else { throw AutoColorError.invalidConfiguration("SDR output rejects .twoPass MaxCLL policy") }
            let before = try Hashing.sha256Hex(fileURL: job.assetURL)
            let stats = try await measureLightLevels(job, asset: asset, track: track, detectedBitDepth: detected.bitDepth, staticConfig: staticConfig)
            guard try Hashing.sha256Hex(fileURL: job.assetURL) == before else {
                throw AutoColorError.invalidConfiguration("source changed between MaxCLL passes")
            }
            lightLevel = stats
            let cll = stats.contentLightLevel
            try Self.applyContentLightLevel(cll, to: &settings, codec: job.codec)
            events.append(.make("maxCLLPolicy", "twoPass MaxCLL=\(cll.maxCLL) MaxFALL=\(cll.maxFALL) over \(stats.frameCount) frames"))
        } else {
            events.append(.make("maxCLLPolicy", "omit"))
        }
        events.append(.make("encoderSettings", "codec=\(job.codec.rawValue) pixelFormat=\(writerFormat) \(width)x\(height)"))

        let writer = try AVAssetWriter(outputURL: job.outputURL, fileType: .mov)
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            if lightLevel != nil { throw AutoColorError.invalidConfiguration("encoder cannot write measured MaxCLL metadata; select .omit") }
            throw AutoColorError.encoderUnavailable("\(job.codec.rawValue) not accepted by AVAssetWriter")
        }
        self.lightLevel = lightLevel
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        vIn.expectsMediaDataInRealTime = false
        vIn.transform = info.preferredTransform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: writerFormat,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        guard writer.canAdd(vIn) else { throw AutoColorError.encoderUnavailable("cannot add video input") }
        writer.add(vIn)

        let audio = try await AudioPassthrough.prepare(asset: asset, writer: writer, policy: job.configuration.audioPolicy, videoRange: info.timeRange)
        events += audio?.diagnostics ?? []
        let decodeFormat = AssetInspector.decodePixelFormat(bitDepth: detected.bitDepth, range: job.inputProfile.range)
        let reader = try SequentialVideoReader(asset: asset, track: track, pixelFormat: decodeFormat)
        audio?.start()
        guard writer.startWriting() else {
            reader.cancel()
            audio?.cancel()
            throw AutoColorError.encoderUnavailable(writer.error?.localizedDescription ?? "writer failed to start")
        }
        do {
            return try await stream(job, writer: writer, vIn: vIn, adaptor: adaptor, reader: reader, audio: audio,
                                    info: info, staticConfig: staticConfig, events: events, progress: progress)
        } catch {
            // Release every reader and never drop a writer that is still in `.writing` (G.8 cancellation/cleanup).
            reader.cancel()
            audio?.cancel()
            if writer.status == .writing { writer.cancelWriting() }
            if error is CancellationError { throw AutoColorError.cancelled }
            throw error
        }
    }

    private func stream(_ job: ExportJob, writer: AVAssetWriter, vIn: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor,
                        reader: SequentialVideoReader, audio: AudioPassthrough?, info: VideoTrackInfo,
                        staticConfig: GPUStaticConfiguration, events: [Diagnostic],
                        progress: (@Sendable (Double) -> Void)?) async throws -> (frames: Int, events: [Diagnostic]) {
        let firstPTS = info.timeRange.start
        writer.startSession(atSourceTime: firstPTS)

        let lookBuffer = try job.userLook.map { try processor.upload($0.lut) }
        let residualBuffers = try job.residuals.mapValues { try processor.upload($0) }
        let residualSizes = Set(job.residuals.values.map(\.size))
        guard residualSizes.count <= 1 else { throw AutoColorError.invalidConfiguration("all residual LUTs must share one size") }
        let residualSize = residualSizes.first ?? 2
        let duration = max(info.durationSeconds, 1e-6)
        var frames = 0
        var oodPixels = 0
        let budget = job.configuration.strategy.deviceBudget ?? DeviceBudget.detect()
        let capacity = CapacityController(limit: budget.maxInFlightFrames)
        var videoDone = false
        var audioDone = audio == nil

        while !videoDone || !audioDone {
            if Task.isCancelled { throw AutoColorError.cancelled }
            var progressed = false
            if !videoDone && vIn.isReadyForMoreMediaData {
                if let frame = try reader.next() {
                    let t = min(max(frame.pts.seconds - firstPTS.seconds, 0), job.timeline.durationSeconds)
                    let state = try job.timeline.renderState(at: t)
                    var look = job.userLook.map { GPULookState(lut: $0) } ?? GPULookState()
                    let left = state.leftResidualLUT.flatMap { residualBuffers[$0] }
                    let right = state.rightResidualLUT.flatMap { residualBuffers[$0] }
                    look.residualLeft = left != nil
                    look.residualRight = right != nil
                    look.residualMix = state.residualMix
                    look.residualSize = residualSize
                    let layout = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(frame.pixelBuffer))
                    let params = GPUParameterBlock.make(config: staticConfig, layout: layout, grade: state.parameters, look: look)
                    guard let pool = adaptor.pixelBufferPool else { throw AutoColorError.encoderUnavailable("no pixel buffer pool") }
                    var outPB: CVPixelBuffer?
                    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB) == kCVReturnSuccess, let outPB else {
                        throw AutoColorError.memoryBudgetExceeded("output pixel buffer pool exhausted")
                    }
                    attachColor(outPB, job.configuration.output)
                    if let ll = lightLevel { Self.attachLightLevel(outPB, ll.contentLightLevel) }
                    let permit = try await capacity.acquire()
                    let ood = try processor.render(source: frame.pixelBuffer, destination: outPB, parameters: params,
                                                   look: lookBuffer, residualLeft: left, residualRight: right, permit: permit)
                    if ood > 0, let l = job.userLook, l.descriptor.outOfDomainBehavior == .reject {
                        throw AutoColorError.lutDomainViolation(min: l.lut.domainMin, max: l.lut.domainMax)
                    }
                    oodPixels += ood
                    let pts = CMTime(value: frame.pts.value, timescale: frame.pts.timescale)
                    guard adaptor.append(outPB, withPresentationTime: pts) else {
                        throw AutoColorError.encoderUnavailable(writer.error?.localizedDescription ?? "append failed")
                    }
                    frames += 1
                    progress?(min(t / duration, 1))
                } else {
                    vIn.markAsFinished()
                    videoDone = true
                }
                progressed = true
            }
            if let audio, !audioDone {
                if try audio.pump() { progressed = true }
                audioDone = audio.isFinished
            }
            if !progressed { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw AutoColorError.encoderUnavailable(writer.error?.localizedDescription ?? "writer did not complete")
        }
        progress?(1)
        lastLightLevel = lightLevel
        var out = events
        if oodPixels > 0 {
            out.append(.make("lutClampedOutOfDomain", "\(oodPixels) pixel(s) fell outside the user LUT domain"))
        }
        return (frames, out)
    }

    // MARK: Encoder, geometry and light-level metadata

    /// `VTCopyVideoEncoderList` check before starting (C.3).
    static func checkEncoderAvailable(_ codec: ExportCodec) throws {
        let type: CMVideoCodecType = switch codec {
        case .hevcMain10, .hevc8Bit: kCMVideoCodecType_HEVC
        case .proRes422: kCMVideoCodecType_AppleProRes422
        case .proRes422HQ: kCMVideoCodecType_AppleProRes422HQ
        case .proRes4444: kCMVideoCodecType_AppleProRes4444
        }
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let encoders = list as? [[String: Any]] else { return }
        let available = encoders.contains { ($0[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == type }
        guard available else { throw AutoColorError.encoderUnavailable("no \(codec.rawValue) encoder on this device") }
    }

    /// Preserves clean aperture and pixel aspect ratio (G.9).
    static func propagateGeometry(from fd: CMFormatDescription, into settings: inout [String: Any]) {
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        func number(_ v: Any?) -> Int? {
            if let n = v as? NSNumber { return n.intValue }
            if let a = v as? [NSNumber], a.count == 2, a[1].doubleValue != 0 { return Int((a[0].doubleValue / a[1].doubleValue).rounded()) }
            return nil
        }
        if let ca = ext[kCMFormatDescriptionExtension_CleanAperture as String] as? [String: Any],
           let w = number(ca[kCMFormatDescriptionKey_CleanApertureWidth as String]), let h = number(ca[kCMFormatDescriptionKey_CleanApertureHeight as String]) {
            settings[AVVideoCleanApertureKey] = [
                AVVideoCleanApertureWidthKey: w, AVVideoCleanApertureHeightKey: h,
                AVVideoCleanApertureHorizontalOffsetKey: number(ca[kCMFormatDescriptionKey_CleanApertureHorizontalOffset as String]) ?? 0,
                AVVideoCleanApertureVerticalOffsetKey: number(ca[kCMFormatDescriptionKey_CleanApertureVerticalOffset as String]) ?? 0,
            ]
        }
        if let par = ext[kCMFormatDescriptionExtension_PixelAspectRatio as String] as? [String: Any],
           let hs = number(par[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String]),
           let vs = number(par[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String]) {
            settings[AVVideoPixelAspectRatioKey] = [AVVideoPixelAspectRatioHorizontalSpacingKey: hs, AVVideoPixelAspectRatioVerticalSpacingKey: vs]
        }
    }

    /// CTA-861.3 content light level payload: big-endian UInt16 MaxCLL, MaxFALL.
    static func lightLevelData(_ cll: (maxCLL: Int, maxFALL: Int)) -> Data {
        let a = UInt16(cll.maxCLL).bigEndian, b = UInt16(cll.maxFALL).bigEndian
        return withUnsafeBytes(of: a) { Data($0) } + withUnsafeBytes(of: b) { Data($0) }
    }

    static func applyContentLightLevel(_ cll: (maxCLL: Int, maxFALL: Int), to settings: inout [String: Any], codec: ExportCodec) throws {
        guard codec == .hevcMain10 else { return } // ProRes carries it as a per-frame attachment.
        var props = settings[AVVideoCompressionPropertiesKey] as? [String: Any] ?? [:]
        props[kVTCompressionPropertyKey_ContentLightLevelInfo as String] = lightLevelData(cll)
        settings[AVVideoCompressionPropertiesKey] = props
    }

    static func attachLightLevel(_ pb: CVPixelBuffer, _ cll: (maxCLL: Int, maxFALL: Int)) {
        CVBufferSetAttachment(pb, kCVImageBufferContentLightLevelInfoKey, lightLevelData(cll) as CFData, .shouldPropagate)
    }

    /// Pass 1 of `.twoPass`: renders every frame with the frozen render state and measures output light levels with
    /// the H.4 GPU reductions.
    private func measureLightLevels(_ job: ExportJob, asset: AVAsset, track: AVAssetTrack, detectedBitDepth: Int,
                                    staticConfig: GPUStaticConfiguration) async throws -> ClipStats {
        let library = try LookShaderLibrary(device: processor.device)
        guard let queue = processor.device.makeCommandQueue() else { throw AutoColorError.invalidConfiguration("command queue") }
        var cacheOut: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, processor.device, nil, &cacheOut)
        guard let cache = cacheOut else { throw AutoColorError.invalidConfiguration("texture cache") }
        let reader = try SequentialVideoReader(asset: asset, track: track,
                                               pixelFormat: AssetInspector.decodePixelFormat(bitDepth: detectedBitDepth, range: job.inputProfile.range))
        defer { reader.cancel() }
        let lookBuffer = try job.userLook.map { try processor.upload($0.lut) }
        let residualBuffers = try job.residuals.mapValues { try processor.upload($0) }
        let outSpace = ColorSpace(output: job.configuration.output)
        var stats = ClipStats.empty
        var firstPTS: MediaTimestamp?
        while let frame = try reader.next() {
            try Task.checkCancellation()
            let first = firstPTS ?? frame.pts
            firstPTS = first
            let t = min(max(frame.pts.seconds - first.seconds, 0), job.timeline.durationSeconds)
            let state = try job.timeline.renderState(at: t)
            var look = job.userLook.map { GPULookState(lut: $0) } ?? GPULookState()
            let left = state.leftResidualLUT.flatMap { residualBuffers[$0] }, right = state.rightResidualLUT.flatMap { residualBuffers[$0] }
            look.residualLeft = left != nil
            look.residualRight = right != nil
            look.residualMix = state.residualMix
            look.residualSize = job.residuals.values.first?.size ?? 2
            let layout = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(frame.pixelBuffer))
            let params = GPUParameterBlock.make(config: staticConfig, layout: layout, grade: state.parameters, look: look)
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, CVPixelBufferGetWidth(frame.pixelBuffer), CVPixelBufferGetHeight(frame.pixelBuffer), kCVPixelFormatType_64RGBAHalf,
                                [kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary, &pb)
            guard let rendered = pb else { throw AutoColorError.memoryBudgetExceeded("two-pass render buffer") }
            try processor.render(source: frame.pixelBuffer, destination: rendered, parameters: params, look: lookBuffer, residualLeft: left, residualRight: right)
            var tex: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, rendered, nil, .rgba16Float, CVPixelBufferGetWidth(rendered),
                                                            CVPixelBufferGetHeight(rendered), 0, &tex) == kCVReturnSuccess,
                  let tex, let mtl = CVMetalTextureGetTexture(tex), let cb = queue.makeCommandBuffer() else {
                throw AutoColorError.invalidConfiguration("cannot wrap rendered frame")
            }
            let handle = try autoreleasepool { try HDRStatistics.measure(mtl, space: outSpace, commandBuffer: cb, library: library) }
            Self.commitAndWait(cb)
            withExtendedLifetime(tex) {}
            stats = HDRStatistics.merge(stats, handle.result())
        }
        return stats
    }

    /// Synchronous submit-and-wait (one frame in flight on this path).
    static func commitAndWait(_ cb: MTLCommandBuffer) {
        cb.commit()
        cb.waitUntilCompleted()
    }

    private func attachColor(_ pb: CVPixelBuffer, _ out: OutputConfiguration) {
        let p = Self.colorProperties(out)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, p[AVVideoColorPrimariesKey]! as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, p[AVVideoTransferFunctionKey]! as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, p[AVVideoYCbCrMatrixKey]! as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_TopLeft, .shouldPropagate)
    }
}

/// One audio track's reader → writer pipe (C.3). Owned by the exporter task.
final class AudioTrackPipe {
    let input: AVAssetWriterInput
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private(set) var finished = false

    init(input: AVAssetWriterInput, reader: AVAssetReader, output: AVAssetReaderTrackOutput) {
        self.input = input
        self.reader = reader
        self.output = output
    }

    func start() { reader.startReading() }

    /// Appends one sample; returns false when finished.
    func appendNext() throws -> Bool {
        guard !finished else { return false }
        guard let sb = output.copyNextSampleBuffer() else {
            input.markAsFinished()
            finished = true
            if reader.status == .failed { throw AutoColorError.unsupportedAudioTrack(reader.error?.localizedDescription ?? "audio read failed") }
            return false
        }
        guard input.append(sb) else { throw AutoColorError.unsupportedAudioTrack("audio append failed") }
        return true
    }

    func cancel() { reader.cancelReading() }
}

/// All audio tracks of the export (C.3 `AudioExportPolicy`). Every compatible track is preserved with its start
/// offset; samples are trimmed to the video time range, never stretched or downmixed.
final class AudioPassthrough {
    let pipes: [AudioTrackPipe]
    private(set) var diagnostics: [Diagnostic] = []

    private init(pipes: [AudioTrackPipe], diagnostics: [Diagnostic]) {
        self.pipes = pipes
        self.diagnostics = diagnostics
    }

    static func prepare(asset: AVAsset, writer: AVAssetWriter, policy: AudioExportPolicy, videoRange: CMTimeRange) async throws -> AudioPassthrough? {
        if policy == .omit { return nil }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return nil }
        var pipes = [AudioTrackPipe]()
        var diags = [Diagnostic]()
        for (i, track) in tracks.enumerated() {
            let formats = try await track.load(.formatDescriptions)
            guard let fd = formats.first else { throw AutoColorError.unsupportedAudioTrack("audio track \(i) has no format") }
            var input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fd)
            var readerSettings: [String: Any]?
            if !writer.canAdd(input) {
                guard policy == .passthroughOrAAC else {
                    throw AutoColorError.unsupportedAudioTrack("audio track \(i) cannot be passed through (.passthroughOnly)")
                }
                let channels = Int(CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee.mChannelsPerFrame ?? 0)
                guard channels == 1 || channels == 2 else {
                    throw AutoColorError.unsupportedAudioTrack("audio track \(i) has \(channels) channels; only mono/stereo may fall back to AAC")
                }
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: channels, AVSampleRateKey: 48_000,
                    AVEncoderBitRateKey: channels == 1 ? 128_000 : 256_000,
                ])
                guard writer.canAdd(input) else { throw AutoColorError.unsupportedAudioTrack("AAC fallback rejected for track \(i)") }
                readerSettings = [AVFormatIDKey: kAudioFormatLinearPCM]
                diags.append(.make("encoderSettings", "audio track \(i) re-encoded as AAC-LC \(channels)ch 48 kHz"))
            }
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = videoRange
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: readerSettings)
            guard reader.canAdd(output) else { throw AutoColorError.unsupportedAudioTrack("reader cannot output audio track \(i)") }
            reader.add(output)
            pipes.append(AudioTrackPipe(input: input, reader: reader, output: output))
        }
        return AudioPassthrough(pipes: pipes, diagnostics: diags)
    }

    func start() { pipes.forEach { $0.start() } }

    var isFinished: Bool { pipes.allSatisfy(\.finished) }

    /// Appends at most one sample per ready track; returns whether anything progressed.
    func pump() throws -> Bool {
        var progressed = false
        for p in pipes where !p.finished && p.input.isReadyForMoreMediaData {
            _ = try p.appendNext()
            progressed = true
        }
        return progressed
    }

    func cancel() { pipes.forEach { $0.cancel() } }
}
