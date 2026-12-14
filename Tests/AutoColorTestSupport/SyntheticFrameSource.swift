import AutoColorCore
import AutoColorRender
import CoreVideo
import CryptoKit
import Foundation

/// In-memory frame source (G.2). `contentSHA256` hashes, per frame in order, `pts.value` (LE Int64),
/// `pts.timescale` (LE Int32), then the RGBA Float16 pixels row-major without padding (LE).
package struct SyntheticFrameSource: VideoFrameSource, @unchecked Sendable {
    package let width: Int
    package let height: Int
    package let timestamps: [MediaTimestamp]
    package let declaredProfile: ColorSpaceProfile?
    package let chromaSiting: ChromaSiting?
    let pixel: @Sendable (Int, Int, Int) -> SIMD3<Float>

    package init(width: Int, height: Int, timestamps: [MediaTimestamp], profile: ColorSpaceProfile = .rec709SDR,
                pixel: @escaping @Sendable (Int, Int, Int) -> SIMD3<Float>) {
        self.width = width
        self.height = height
        self.timestamps = timestamps
        declaredProfile = profile
        chromaSiting = nil
        self.pixel = pixel
    }

    func makeFrame(_ i: Int) -> SourceFrame {
        let pb = Fixtures.pixelBuffer(width: width, height: height, format: kCVPixelFormatType_64RGBAHalf)
        Fixtures.fillHalf(pb) { x, y in pixel(i, x, y) }
        let next = i + 1 < timestamps.count ? timestamps[i + 1] : MediaTimestamp(value: timestamps[i].value + 1, timescale: timestamps[i].timescale)
        return SourceFrame(pixelBuffer: pb, pts: timestamps[i],
                           duration: MediaTimestamp(value: next.value - timestamps[i].value, timescale: timestamps[i].timescale))
    }

    final class Reader: VideoFrameReader {
        let source: SyntheticFrameSource
        var index = 0
        var guardPTS = PTSMonotonicityGuard()
        init(_ s: SyntheticFrameSource) { source = s }
        func next() async throws -> SourceFrame? {
            guard index < source.timestamps.count else { return nil }
            defer { index += 1 }
            let f = source.makeFrame(index)
            try guardPTS.check(f.pts)
            return f
        }
    }

    package func makeSequentialReader() async throws -> any VideoFrameReader { Reader(self) }

    package func frame(at pts: MediaTimestamp) async throws -> SourceFrame {
        guard let i = timestamps.firstIndex(where: { !($0 < pts) && !(pts < $0) }) else {
            throw AutoColorError.invalidConfiguration("no frame with PTS \(pts.value)/\(pts.timescale)")
        }
        return makeFrame(i)
    }

    package func contentSHA256() async throws -> String {
        var h = SHA256()
        for (i, ts) in timestamps.enumerated() {
            withUnsafeBytes(of: ts.value.littleEndian) { h.update(bufferPointer: $0) }
            withUnsafeBytes(of: ts.timescale.littleEndian) { h.update(bufferPointer: $0) }
            var px = [UInt16]()
            px.reserveCapacity(width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let c = pixel(i, x, y)
                    for v in [c.x, c.y, c.z, 1] { px.append(Float16(v).bitPattern.littleEndian) }
                }
            }
            px.withUnsafeBytes { h.update(bufferPointer: $0) }
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
