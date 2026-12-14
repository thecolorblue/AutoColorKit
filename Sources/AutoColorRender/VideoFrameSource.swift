@preconcurrency import AVFoundation
import AutoColorCore
import CryptoKit
import Foundation

/// Sequential frame reader (G.2). Owned by one task; not Sendable.
package protocol VideoFrameReader: AnyObject {
    /// Next frame in strictly increasing PTS order, or `nil` at end of stream.
    func next() async throws -> SourceFrame?
}

/// Frame-source test seam (G.2). `sourceSHA256` / `referenceSHA256` everywhere mean `contentSHA256()`.
package protocol VideoFrameSource: Sendable {
    /// Metadata-derived or synthetic profile; `nil` defers to C.5 detection.
    var declaredProfile: ColorSpaceProfile? { get }
    var chromaSiting: ChromaSiting? { get }
    /// A fresh reader yielding every frame in PTS order from the first.
    func makeSequentialReader() async throws -> any VideoFrameReader
    /// The frame with exactly this PTS, else `.invalidConfiguration`.
    func frame(at pts: MediaTimestamp) async throws -> SourceFrame
    func contentSHA256() async throws -> String
}

/// Enforces G.3: presentation timestamps must strictly increase.
package struct PTSMonotonicityGuard {
    private var last: MediaTimestamp?

    package init() {}

    package mutating func check(_ pts: MediaTimestamp) throws {
        if let last, !(last < pts) {
            throw AutoColorError.unsupportedComposition(last == pts ? "repeated presentation timestamp \(pts.value)/\(pts.timescale)"
                                                                      : "regressing presentation timestamp \(pts.value)/\(pts.timescale)")
        }
        last = pts
    }
}

/// `AVAssetReader`-backed reader for one video track; rejects repeated or regressing PTS.
package final class AVAssetFrameReader: VideoFrameReader {
    private let reader: SequentialVideoReader
    private var guardPTS = PTSMonotonicityGuard()

    package init(reader: SequentialVideoReader) { self.reader = reader }

    package func next() async throws -> SourceFrame? {
        guard let f = try reader.next() else { return nil }
        try guardPTS.check(f.pts)
        return f
    }

    deinit { reader.cancel() }
}

/// File-backed frame source (G.2). `contentSHA256` streams the file in 1 MiB chunks.
package struct AVAssetFrameSource: VideoFrameSource {
    package let url: URL
    package let declaredProfile: ColorSpaceProfile?
    package let chromaSiting: ChromaSiting?
    package let pixelFormat: OSType

    package init(url: URL, declaredProfile: ColorSpaceProfile? = nil, chromaSiting: ChromaSiting? = nil,
                 pixelFormat: OSType = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) throws {
        guard url.isFileURL else { throw AutoColorError.invalidConfiguration("frame source requires a local file URL") }
        self.url = url
        self.declaredProfile = declaredProfile
        self.chromaSiting = chromaSiting
        self.pixelFormat = pixelFormat
    }

    package func makeSequentialReader() async throws -> any VideoFrameReader {
        let asset = AVURLAsset(url: url)
        let (track, _) = try await AssetInspector.videoTrack(of: asset)
        return AVAssetFrameReader(reader: try SequentialVideoReader(asset: asset, track: track, pixelFormat: pixelFormat))
    }

    package func frame(at pts: MediaTimestamp) async throws -> SourceFrame {
        let asset = AVURLAsset(url: url)
        let (track, _) = try await AssetInspector.videoTrack(of: asset)
        let start = CMTime(value: pts.value, timescale: pts.timescale)
        let reader = try SequentialVideoReader(asset: asset, track: track, pixelFormat: pixelFormat,
                                               timeRange: CMTimeRange(start: start, duration: .positiveInfinity))
        defer { reader.cancel() }
        while let f = try reader.next() {
            if f.pts == pts || (!(f.pts < pts) && !(pts < f.pts)) { return f }
            if pts < f.pts { break }
        }
        throw AutoColorError.invalidConfiguration("no frame with PTS \(pts.value)/\(pts.timescale)")
    }

    package func contentSHA256() async throws -> String {
        try Hashing.sha256Hex(fileURL: url)
    }
}
