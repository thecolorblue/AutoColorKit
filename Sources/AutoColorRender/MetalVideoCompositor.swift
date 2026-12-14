@preconcurrency import AVFoundation
import AutoColorCore
import CoreVideo
import Foundation
import Metal

/// Everything the compositor needs to render the pipeline's frozen timeline (B.5): the same `MetalColorProcessor`
/// path and parameter block the exporter uses, so playback and export agree (F.1).
package struct PipelineRenderPlan: @unchecked Sendable {
    package let processor: MetalColorProcessor
    package let timeline: GradeTimeline
    package let staticConfig: GPUStaticConfiguration
    package let userLook: LoadedLUT?
    package let lookBuffer: GPULUTBuffer?
    package let residualBuffers: [UUID: GPULUTBuffer]
    package let residualSize: Int
    /// Source timestamp of timeline time 0.
    package let firstPTSSeconds: Double

    package init(processor: MetalColorProcessor, timeline: GradeTimeline, staticConfig: GPUStaticConfiguration, userLook: LoadedLUT?,
                 residuals: [UUID: LUT3D], firstPTSSeconds: Double) throws {
        self.processor = processor
        self.timeline = timeline
        self.staticConfig = staticConfig
        self.userLook = userLook
        lookBuffer = try userLook.map { try processor.upload($0.lut) }
        residualBuffers = try residuals.mapValues { try processor.upload($0) }
        residualSize = residuals.values.first?.size ?? 2
        self.firstPTSSeconds = firstPTSSeconds
    }

    /// Renders one frame exactly like `VideoGradeExporter` (same parameter block, same kernels).
    package func render(source: CVPixelBuffer, destination: CVPixelBuffer, at seconds: Double) throws {
        let t = min(max(seconds - firstPTSSeconds, 0), timeline.durationSeconds)
        let state = try timeline.renderState(at: t)
        var look = userLook.map { GPULookState(lut: $0) } ?? GPULookState()
        let left = state.leftResidualLUT.flatMap { residualBuffers[$0] }
        let right = state.rightResidualLUT.flatMap { residualBuffers[$0] }
        look.residualLeft = left != nil
        look.residualRight = right != nil
        look.residualMix = state.residualMix
        look.residualSize = residualSize
        let layout = try SourcePixelLayout.from(pixelFormat: CVPixelBufferGetPixelFormatType(source))
        let params = GPUParameterBlock.make(config: staticConfig, layout: layout, grade: state.parameters, look: look)
        try processor.render(source: source, destination: destination, parameters: params, look: lookBuffer, residualLeft: left, residualRight: right)
    }
}

/// Per-frame look provider for `AVVideoComposition.grading` (Look layer, L3). Returns an opaque renderable; the
/// compositor calls `render` and passes frames through unchanged when the provider yields `nil`.
package protocol FrameLookRenderer: Sendable {
    /// Returns `false` for pass-through.
    func render(source: CVPixelBuffer, destination: CVPixelBuffer, time: CMTime) throws -> Bool
}

/// Composition instruction for `MetalVideoCompositor`. Custom compositors receive no initializer arguments, so the
/// render plan (pipeline timeline or look provider) travels on the instruction.
public final class GradeCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    package enum Kind: @unchecked Sendable {
        case pipeline(PipelineRenderPlan)
        case look(any FrameLookRenderer)
    }

    public let timeRange: CMTimeRange
    public let enablePostProcessing = false
    public let containsTweening = true
    public let requiredSourceTrackIDs: [NSValue]?
    public let passthroughTrackID = kCMPersistentTrackID_Invalid
    package let trackID: CMPersistentTrackID
    package let kind: Kind

    package init(timeRange: CMTimeRange, trackID: CMPersistentTrackID, kind: Kind) {
        self.timeRange = timeRange
        self.trackID = trackID
        requiredSourceTrackIDs = [NSNumber(value: trackID)]
        self.kind = kind
    }
}

/// Custom AVFoundation compositor sharing the export render path (B.5). Each instance is created and owned by
/// AVFoundation per composition; its state (render context, Metal queue) is instance-scoped on a private serial queue.
public final class MetalVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let queue = DispatchQueue(label: "AutoColorKit.MetalVideoCompositor")
    private var renderContext: AVVideoCompositionRenderContext?
    private var cancelled = false

    public let supportsHDRSourceFrames = true
    public let supportsWideColorSourceFrames = true

    public var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                                                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                                      kCVPixelFormatType_64RGBAHalf, kCVPixelFormatType_32BGRA],
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }

    public var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_64RGBAHalf,
                                                      kCVPixelFormatType_32BGRA],
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }

    public override init() { super.init() }

    public func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        queue.sync { renderContext = newRenderContext }
    }

    public func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async { [self] in
            if cancelled {
                request.finishCancelledRequest()
                return
            }
            do {
                request.finish(withComposedVideoFrame: try compose(request))
            } catch {
                request.finish(with: error)
            }
        }
    }

    public func cancelAllPendingVideoCompositionRequests() {
        queue.sync { cancelled = true }
        queue.async { [self] in cancelled = false }
    }

    private func compose(_ request: AVAsynchronousVideoCompositionRequest) throws -> CVPixelBuffer {
        guard let instruction = request.videoCompositionInstruction as? GradeCompositionInstruction else {
            throw AutoColorError.unsupportedComposition("MetalVideoCompositor requires GradeCompositionInstruction")
        }
        guard let source = request.sourceFrame(byTrackID: instruction.trackID) else {
            throw AutoColorError.unsupportedComposition("missing source frame")
        }
        guard let ctx = renderContext, let dest = ctx.newPixelBuffer() else {
            throw AutoColorError.memoryBudgetExceeded("render context pixel buffer pool exhausted")
        }
        switch instruction.kind {
        case .pipeline(let plan):
            try plan.render(source: source, destination: dest, at: request.compositionTime.seconds)
            return dest
        case .look(let provider):
            return try provider.render(source: source, destination: dest, time: request.compositionTime) ? dest : source
        }
    }

    /// Builds a composition for a file-backed asset's single video track with the given instruction kind.
    package static func makeComposition(asset: AVAsset, kind: GradeCompositionInstruction.Kind,
                                        colorSpace: ColorSpace?) async throws -> AVVideoComposition {
        let (track, info) = try await AssetInspector.videoTrack(of: asset)
        let duration = try await asset.load(.duration)
        let composition = AVMutableVideoComposition()
        composition.customVideoCompositorClass = MetalVideoCompositor.self
        let fps = info.nominalFrameRate > 0 ? info.nominalFrameRate : 30
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))
        composition.renderSize = info.naturalSize
        composition.instructions = [GradeCompositionInstruction(timeRange: CMTimeRange(start: .zero, duration: duration),
                                                                trackID: track.trackID, kind: kind)]
        if let attrs = colorSpace?.imageBufferAttachments {
            composition.colorPrimaries = attrs[kCVImageBufferColorPrimariesKey as String]
            composition.colorTransferFunction = attrs[kCVImageBufferTransferFunctionKey as String]
            composition.colorYCbCrMatrix = colorSpace?.primaries == .rec2020 ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2
        }
        return composition
    }
}
