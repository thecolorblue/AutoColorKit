@preconcurrency import AVFoundation
import AutoColorCore
import CoreMedia
import Foundation

/// A decoded frame (G.2). Single owner at a time; crosses isolation only by value hand-off.
package struct SourceFrame: @unchecked Sendable {
    package let pixelBuffer: CVPixelBuffer
    package let pts: MediaTimestamp
    package let duration: MediaTimestamp

    package init(pixelBuffer: CVPixelBuffer, pts: MediaTimestamp, duration: MediaTimestamp) {
        self.pixelBuffer = pixelBuffer
        self.pts = pts
        self.duration = duration
    }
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

    /// Container-level hints that the format description alone does not carry (C.5).
    package struct InputHints: Sendable {
        package var appleLog = false
        package var dolbyVision = false
        package init(appleLog: Bool = false, dolbyVision: Bool = false) {
            self.appleLog = appleLog
            self.dolbyVision = dolbyVision
        }
    }

    /// Reads Apple Log QuickTime metadata and Dolby Vision configuration boxes (C.5).
    package static func inputHints(asset: AVAsset, formatDescription fd: CMFormatDescription) async -> InputHints {
        var h = InputHints()
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        h.dolbyVision = dolbyVisionAtoms(fd)
        if let tf = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String, tf.lowercased().contains("applelog") {
            h.appleLog = true
        }
        if let items = try? await asset.load(.metadata) {
            for item in items {
                let key = (item.identifier?.rawValue ?? "") + " " + ((item.key as? String) ?? "")
                guard key.contains("color-space") || key.contains("colorspace") || key.contains("camera.log") else { continue }
                if let v = try? await item.load(.stringValue), v.replacingOccurrences(of: " ", with: "").lowercased().contains("applelog") {
                    h.appleLog = true
                }
            }
        }
        return h
    }

    /// Dolby Vision configuration boxes in the sample description (`dvcC` / `dvvC` / `dvwC`).
    package static func dolbyVisionAtoms(_ fd: CMFormatDescription) -> Bool {
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        guard let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] else { return false }
        return atoms.keys.contains { ["dvcC", "dvvC", "dvwC"].contains($0) }
    }

    /// `chromaSitingOverride` when the caller's siting differs from the tagged siting (C.2).
    package static func chromaSitingDiagnostic(_ fd: CMFormatDescription, override: ChromaSiting?) -> Diagnostic? {
        guard let override else { return nil }
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        guard ext[kCMFormatDescriptionExtension_ChromaLocationTopField as String] != nil else { return nil }
        let tagged = chromaSiting(fd, override: nil)
        return tagged == override ? nil : .make("chromaSitingOverride", "caller siting \(override.rawValue) replaces tagged \(tagged.rawValue)")
    }

    /// C.5 detection from format description extensions plus container hints.
    package static func detectProfile(_ fd: CMFormatDescription, override: ColorSpaceProfile?, allowSDRFallback: Bool,
                                      hints: InputHints = InputHints()) throws -> DetectedInput {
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
        var confidence = 1.0
        switch (prim, tf) {
        case (String(kCMFormatDescriptionColorPrimaries_ITU_R_2020)?, String(kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG)?):
            detected = ColorSpaceProfile(primaries: .rec2020, transferFunction: .hlg, isSceneReferred: false, ycbcrMatrix: .bt2020NCL, range: range)
        case (String(kCMFormatDescriptionColorPrimaries_ITU_R_2020)?, String(kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)?):
            detected = ColorSpaceProfile(primaries: .rec2020, transferFunction: .pq, isSceneReferred: false, ycbcrMatrix: .bt2020NCL, range: range)
        case (String(kCMFormatDescriptionColorPrimaries_ITU_R_709_2)?, String(kCMFormatDescriptionTransferFunction_ITU_R_709_2)?):
            detected = ColorSpaceProfile(primaries: .rec709, transferFunction: .rec709Power24, isSceneReferred: false, ycbcrMatrix: .bt709, range: range)
        case (String(kCMFormatDescriptionColorPrimaries_P3_D65)?, String(kCMFormatDescriptionTransferFunction_ITU_R_709_2)?),
             (String(kCMFormatDescriptionColorPrimaries_P3_D65)?, String(kCVImageBufferTransferFunction_sRGB)?):
            // Strict P3_D65: only with an SDR transfer tag (C.5).
            detected = ColorSpaceProfile(primaries: .displayP3, transferFunction: .sRGB, isSceneReferred: false, ycbcrMatrix: .bt709, range: range)
        default:
            detected = nil
        }
        if hints.appleLog {
            detected = ColorSpaceProfile(primaries: .rec2020, transferFunction: .appleLog, isSceneReferred: true, ycbcrMatrix: nil, range: range)
            confidence = 0.95
        } else if hints.dolbyVision, detected?.transferFunction == .hlg {
            confidence = 0.95
            diags.append(.make("dolbyVisionBaseLayerUsed", "Dolby Vision 8.4: grading the HLG base layer; RPU metadata is not preserved"))
        }
        if let d = detected, let m = mat, d.transferFunction != .appleLog {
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
        if let d = detected { return DetectedInput(profile: d, confidence: confidence, bitDepth: bits, diagnostics: diags) }
        if bits == 8 && allowSDRFallback {
            diags.append(.make("sdrFallbackUsed", "missing color tags; assuming Rec.709 power 2.4"))
            return DetectedInput(profile: .rec709SDR, confidence: 0.5, bitDepth: 8, diagnostics: diags)
        }
        throw AutoColorError.ambiguousInputMetadata("missing or unsupported color tags (primaries: \(prim ?? "nil"), transfer: \(tf ?? "nil"))")
    }

    /// 10-bit when the `hvcC` profile is Main 10 (or a higher-bit-depth range extension), an HDR transfer is tagged, or
    /// `BitsPerComponent` says so. Untagged Main 10 streams must not fall into the 8-bit SDR fallback.
    package static func isTenBitHEVC(_ ext: [String: Any]) -> Bool {
        let tf = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        if tf == String(kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG) || tf == String(kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ) {
            return true
        }
        if (ext["BitsPerComponent"] as? Int ?? 8) > 8 { return true }
        if let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
           let hvcC = atoms["hvcC"] as? Data, hvcC.count > 18 {
            let bytes = [UInt8](hvcC)
            let profile = bytes[1] & 0x1F
            let lumaBitDepth = Int(bytes[17] & 0x07) + 8   // hvcC byte 17: bitDepthLumaMinus8
            return profile == 2 || lumaBitDepth > 8
        }
        return false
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
        while let sb = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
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

extension AssetInspector {
    /// The decoded frame nearest to `seconds` after `firstPTS` (ties choose the earlier frame), for H.2 re-decode.
    package static func nearestFrame(asset: AVAsset, track: AVAssetTrack, pixelFormat: OSType, firstPTS: MediaTimestamp,
                                     seconds: Double, frameDuration: Double, trackRange: CMTimeRange? = nil) throws -> SourceFrame {
        let target = firstPTS.seconds + seconds
        // Narrow window first; open-GOP streams (CRA/RASL) can refuse to decode right after a mid-stream seek, so retry
        // from progressively earlier starts (and finally the track start) before giving up.
        var lastError: Error?
        for back in [2.0 * frameDuration, 3.0, 10.0, Double.infinity] {
            var range = CMTimeRange(start: CMTime(seconds: max(target - back, 0), preferredTimescale: 600_000),
                                    end: CMTime(seconds: target + 3 * frameDuration, preferredTimescale: 600_000))
            if let trackRange { range = range.intersection(trackRange) }
            if range.duration <= .zero, let trackRange {
                range = CMTimeRange(start: max(trackRange.end - CMTime(seconds: 5 * frameDuration, preferredTimescale: 600_000), trackRange.start),
                                    end: trackRange.end)
            }
            do {
                let reader = try SequentialVideoReader(asset: asset, track: track, pixelFormat: pixelFormat, timeRange: range)
                defer { reader.cancel() }
                var best: SourceFrame?
                while let f = try reader.next() {
                    if let b = best, abs(f.pts.seconds - target) >= abs(b.pts.seconds - target) { break }
                    best = f
                }
                if let best { return best }
            } catch {
                lastError = error
            }
        }
        throw lastError ?? AutoColorError.validationFailed("cannot re-decode a frame near \(seconds)s")
    }
}
