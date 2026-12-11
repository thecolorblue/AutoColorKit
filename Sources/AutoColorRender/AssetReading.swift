@preconcurrency import AVFoundation
import AutoColorCore
import CoreMedia
import Foundation

/// A decoded frame (G.2). Single owner at a time; crosses isolation only by value hand-off.
package struct SourceFrame: @unchecked Sendable {
    package let pixelBuffer: CVPixelBuffer
    package let pts: MediaTimestamp
    package let duration: MediaTimestamp
}

/// Result of C.5 input metadata detection.
package struct DetectedInput: Sendable {
    package var profile: ColorSpaceProfile
    package var confidence: Double
    package var bitDepth: Int
    package var diagnostics: [Diagnostic]
}

/// Video track facts used by analysis and export.
package struct VideoTrackInfo: Sendable {
    package var naturalSize: CGSize
    package var preferredTransform: CGAffineTransform
    package var nominalFrameRate: Float
    package var durationSeconds: Double
    package var formatDescription: CMFormatDescription
    package var timeRange: CMTimeRange
}

package enum AssetInspector {
    /// Loads the single video track; rejects zero or multiple video tracks (G.9).
    package static func videoTrack(of asset: AVAsset) async throws -> (AVAssetTrack, VideoTrackInfo) {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first else {
            throw AutoColorError.unsupportedComposition("expected exactly one video track, found \(tracks.count)")
        }
        let (size, transform, fps, range, formats) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate, .timeRange, .formatDescriptions)
        guard let fd = formats.first else { throw AutoColorError.unsupportedComposition("video track has no format description") }
        let info = VideoTrackInfo(naturalSize: size, preferredTransform: transform, nominalFrameRate: fps,
                                  durationSeconds: range.duration.seconds, formatDescription: fd, timeRange: range)
        return (track, info)
    }

    /// C.5 detection from format description extensions.
    package static func detectProfile(_ fd: CMFormatDescription, override: ColorSpaceProfile?, allowSDRFallback: Bool) throws -> DetectedInput {
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        let prim = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let tf = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let mat = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
        let full = (ext[kCMFormatDescriptionExtension_FullRangeVideo as String] as? Bool) ?? false
        let bits = (ext[kCMFormatDescriptionExtension_Depth as String] as? Int).map { $0 > 24 ? 10 : 8 }
            ?? (CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_HEVC && isTenBitHEVC(ext) ? 10 : 8)
        let range: SignalRange = full ? .full : .video
        var diags = [Diagnostic]()
        var detected: ColorSpaceProfile?
        switch (prim, tf) {
        case (String(kCMFormatDescriptionColorPrimaries_ITU_R_2020)?, String(kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG)?):
            detected = ColorSpaceProfile(primaries: .rec2020, transferFunction: .hlg, isSceneReferred: false, ycbcrMatrix: .bt2020NCL, range: range)
        case (String(kCMFormatDescriptionColorPrimaries_ITU_R_2020)?, String(kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)?):
            detected = ColorSpaceProfile(primaries: .rec2020, transferFunction: .pq, isSceneReferred: false, ycbcrMatrix: .bt2020NCL, range: range)
        case (String(kCMFormatDescriptionColorPrimaries_ITU_R_709_2)?, String(kCMFormatDescriptionTransferFunction_ITU_R_709_2)?):
            detected = ColorSpaceProfile(primaries: .rec709, transferFunction: .rec709Power24, isSceneReferred: false, ycbcrMatrix: .bt709, range: range)
        case (String(kCMFormatDescriptionColorPrimaries_P3_D65)?, _):
            detected = ColorSpaceProfile(primaries: .displayP3, transferFunction: .sRGB, isSceneReferred: false, ycbcrMatrix: .bt709, range: range)
        default:
            detected = nil
        }
        if let d = detected, let m = mat {
            let expected = d.primaries == .rec2020 ? String(kCMFormatDescriptionYCbCrMatrix_ITU_R_2020) : String(kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
            if m != expected && override == nil {
                throw AutoColorError.ambiguousInputMetadata("YCbCr matrix \(m) contradicts primaries/transfer")
            }
        }
        if let override {
            try override.validate(role: .input)
            if override != detected {
                diags.append(.make("inputProfileOverridden", "caller override \(override.primaries.rawValue)/\(override.transferFunction.rawValue)"))
            }
            return DetectedInput(profile: override, confidence: 1, bitDepth: bits, diagnostics: diags)
        }
        if let d = detected { return DetectedInput(profile: d, confidence: 1, bitDepth: bits, diagnostics: diags) }
        if bits == 8 && allowSDRFallback {
            diags.append(.make("sdrFallbackUsed", "missing color tags; assuming Rec.709 power 2.4"))
            return DetectedInput(profile: .rec709SDR, confidence: 0.5, bitDepth: 8, diagnostics: diags)
        }
        throw AutoColorError.ambiguousInputMetadata("missing or unsupported color tags (primaries: \(prim ?? "nil"), transfer: \(tf ?? "nil"))")
    }

    private static func isTenBitHEVC(_ ext: [String: Any]) -> Bool {
        // HEVC Main10 sources signal a non-709 transfer or BitsPerComponent; treat HDR transfers as 10-bit.
        let tf = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        return tf == String(kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG) || tf == String(kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)
            || (ext["BitsPerComponent"] as? Int ?? 8) > 8
    }

    /// Chroma siting from the format description (C.2); falls back to the caller value or left (type 0).
    package static func chromaSiting(_ fd: CMFormatDescription, override: ChromaSiting?) -> ChromaSiting {
        if let override { return override }
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        switch ext[kCMFormatDescriptionExtension_ChromaLocationTopField as String] as? String {
        case String(kCMFormatDescriptionChromaLocation_Center)?: return .center
        case String(kCMFormatDescriptionChromaLocation_TopLeft)?: return .topLeft
        default: return .left
        }
    }

    /// Pixel format to request from the decoder: 10-bit for HDR/log sources (C.2 / A input rules).
    package static func decodePixelFormat(bitDepth: Int, range: SignalRange) -> OSType {
        if bitDepth > 8 {
            return range == .full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }
        return range == .full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
}

/// Sequential decoder over an asset's single video track. Not Sendable; owned by one task.
package final class SequentialVideoReader {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput

    package init(asset: AVAsset, track: AVAssetTrack, pixelFormat: OSType, timeRange: CMTimeRange? = nil) throws {
        reader = try AVAssetReader(asset: asset)
        if let timeRange { reader.timeRange = timeRange }
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw AutoColorError.unsupportedPixelFormat(pixelFormat) }
        reader.add(output)
        guard reader.startReading() else {
            throw AutoColorError.validationFailed("reader failed to start: \(reader.error?.localizedDescription ?? "unknown")")
        }
    }

    /// Next frame in PTS order, or nil at end of stream.
    package func next() throws -> SourceFrame? {
        while let sb = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            let dur = CMSampleBufferGetDuration(sb)
            return SourceFrame(pixelBuffer: pb, pts: MediaTimestamp(value: pts.value, timescale: pts.timescale),
                               duration: dur.isValid ? MediaTimestamp(value: dur.value, timescale: dur.timescale) : MediaTimestamp(value: 0, timescale: pts.timescale))
        }
        if reader.status == .failed {
            throw AutoColorError.validationFailed("decode failed: \(reader.error?.localizedDescription ?? "unknown")")
        }
        return nil
    }

    package func cancel() { reader.cancelReading() }
}
