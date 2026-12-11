@preconcurrency import AVFoundation
import AutoColorCore
import CoreMedia
import Foundation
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
        let detected = try AssetInspector.detectProfile(info.formatDescription, override: job.inputProfile, allowSDRFallback: true)
        let siting = AssetInspector.chromaSiting(info.formatDescription, override: job.configuration.inputChromaSiting)
        let staticConfig = try GPUStaticConfiguration(inputProfile: job.inputProfile, normalization: job.configuration.inputNormalization,
                                                      output: job.configuration.output, siting: siting)
        let width = Int(info.naturalSize.width), height = Int(info.naturalSize.height)
        let (settings, writerFormat) = try Self.videoSettings(codec: job.codec, output: job.configuration.output, width: width,
                                                              height: height, fps: info.nominalFrameRate)
        var events = detected.diagnostics
        events.append(.make("maxCLLPolicy", "omit"))
        events.append(.make("encoderSettings", "codec=\(job.codec.rawValue) pixelFormat=\(writerFormat) \(width)x\(height)"))

        let writer = try AVAssetWriter(outputURL: job.outputURL, fileType: .mov)
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw AutoColorError.encoderUnavailable("\(job.codec.rawValue) not accepted by AVAssetWriter")
        }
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

        let audio = try await AudioPassthrough.prepare(asset: asset, writer: writer, policy: job.configuration.audioPolicy)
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
        var videoDone = false
        var audioDone = audio == nil

        while !videoDone || !audioDone {
            if Task.isCancelled { throw AutoColorError.cancelled }
            var progressed = false
            if !videoDone && vIn.isReadyForMoreMediaData {
                if let frame = try reader.next() {
                    let t = min(max(frame.pts.seconds - firstPTS.seconds, 0), job.timeline.durationSeconds)
                    let state = try job.timeline.renderState(at: t)
                    var look = GPULookState()
                    if let l = job.userLook {
                        look.lookEnabled = true
                        look.lookIntensity = l.descriptor.intensity
                        look.lookSize = l.lut.size
                        look.lookDomainMin = l.lut.domainMin
                        look.lookDomainMax = l.lut.domainMax
                        look.lookPreserveOutOfDomain = l.descriptor.outOfDomainBehavior != .clampWithDiagnostic
                    }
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
                    try processor.render(source: frame.pixelBuffer, destination: outPB, parameters: params,
                                         look: lookBuffer, residualLeft: left, residualRight: right)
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
            if let audio, !audioDone, audio.input.isReadyForMoreMediaData {
                audioDone = try !audio.appendNext()
                progressed = true
            }
            if !progressed { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw AutoColorError.encoderUnavailable(writer.error?.localizedDescription ?? "writer did not complete")
        }
        progress?(1)
        return (frames, events)
    }

    private func attachColor(_ pb: CVPixelBuffer, _ out: OutputConfiguration) {
        let p = Self.colorProperties(out)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, p[AVVideoColorPrimariesKey]! as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, p[AVVideoTransferFunctionKey]! as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, p[AVVideoYCbCrMatrixKey]! as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_TopLeft, .shouldPropagate)
    }
}

/// Audio passthrough (C.3 `.passthroughOnly`). Owned by the exporter task.
final class AudioPassthrough {
    let input: AVAssetWriterInput
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput

    private init(input: AVAssetWriterInput, reader: AVAssetReader, output: AVAssetReaderTrackOutput) {
        self.input = input
        self.reader = reader
        self.output = output
    }

    static func prepare(asset: AVAsset, writer: AVAssetWriter, policy: AudioExportPolicy) async throws -> AudioPassthrough? {
        if policy == .omit { return nil }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { return nil }
        if tracks.count > 1 { throw AutoColorError.unsupportedAudioTrack("multiple audio tracks are not supported in this build") }
        let formats = try await track.load(.formatDescriptions)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: formats.first)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw AutoColorError.unsupportedAudioTrack("writer cannot pass through audio format") }
        writer.add(input)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { throw AutoColorError.unsupportedAudioTrack("reader cannot output audio track") }
        reader.add(output)
        return AudioPassthrough(input: input, reader: reader, output: output)
    }

    func start() { reader.startReading() }

    /// Appends one sample; returns false when finished.
    func appendNext() throws -> Bool {
        guard let sb = output.copyNextSampleBuffer() else {
            input.markAsFinished()
            if reader.status == .failed { throw AutoColorError.unsupportedAudioTrack(reader.error?.localizedDescription ?? "audio read failed") }
            return false
        }
        guard input.append(sb) else { throw AutoColorError.unsupportedAudioTrack("audio append failed") }
        return true
    }

    func cancel() { reader.cancelReading() }
}
