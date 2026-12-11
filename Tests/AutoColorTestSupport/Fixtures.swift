@preconcurrency import AVFoundation
import AutoColorCore
import CoreVideo
import Foundation

/// Synthetic fixtures (F.2 / G.10) generated in CPU Double.
public enum Fixtures {
    public static let seed: UInt64 = 0x0000_0000_2026_AC01

    /// G.10 item 1 chart in linear DWG (320×180).
    public static func chart(width: Int = 320, height: Int = 180) -> [SIMD3<Float>] {
        let levels: [Double] = [0.02, 0.04, 0.08, 0.18, 0.36, 0.72]
        let rows: [SIMD3<Double>] = [SIMD3(1, 1, 1), SIMD3(1.15, 0.9, 0.9), SIMD3(0.9, 1.15, 0.9), SIMD3(0.9, 0.9, 1.15)]
        var px = [SIMD3<Float>]()
        px.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                if y < 144 {
                    let col = x * 6 / width, row = y / 36
                    px.append((rows[row] * levels[col]).float)
                } else {
                    let u = (Double(x) + 0.5) / Double(width)
                    px.append(SIMD3(repeating: Float(0.01 + 0.79 * u)))
                }
            }
        }
        return px
    }

    /// Area-averages an image to 256×144 (the proxy geometry).
    public static func proxy(from img: [SIMD3<Float>], width: Int, height: Int) -> [SIMD3<Float>] {
        var out = [SIMD3<Float>]()
        for y in 0..<144 {
            for x in 0..<256 {
                let x0 = Double(x) * Double(width) / 256, x1 = Double(x + 1) * Double(width) / 256
                let y0 = Double(y) * Double(height) / 144, y1 = Double(y + 1) * Double(height) / 144
                var acc = SIMD3<Double>.zero, w = 0.0
                for py in Int(y0.rounded(.down))..<Int(y1.rounded(.up)) {
                    let wy = min(Double(py + 1), y1) - max(Double(py), y0)
                    for pxi in Int(x0.rounded(.down))..<Int(x1.rounded(.up)) {
                        let wx = min(Double(pxi + 1), x1) - max(Double(pxi), x0)
                        acc += SIMD3<Double>(img[py * width + pxi]) * wx * wy
                        w += wx * wy
                    }
                }
                out.append((acc / w).float)
            }
        }
        return out
    }

    /// Creates an IOSurface-backed pixel buffer.
    public static func pixelBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        CVPixelBufferCreate(nil, width, height, format, attrs as CFDictionary, &pb)
        return pb!
    }

    /// Fills a 64RGBAHalf buffer with encoded RGB values.
    public static func fillHalf(_ pb: CVPixelBuffer, _ f: (Int, Int) -> SIMD3<Float>) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let row = CVPixelBufferGetBytesPerRow(pb)
        let base = CVPixelBufferGetBaseAddress(pb)!
        for y in 0..<h {
            let p = (base + y * row).assumingMemoryBound(to: Float16.self)
            for x in 0..<w {
                let v = f(x, y)
                p[x * 4] = Float16(v.x); p[x * 4 + 1] = Float16(v.y); p[x * 4 + 2] = Float16(v.z); p[x * 4 + 3] = 1
            }
        }
    }

    public static func readHalf(_ pb: CVPixelBuffer, x: Int, y: Int) -> SIMD3<Float> {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let p = (CVPixelBufferGetBaseAddress(pb)! + y * CVPixelBufferGetBytesPerRow(pb)).assumingMemoryBound(to: Float16.self)
        return SIMD3(Float(p[x * 4]), Float(p[x * 4 + 1]), Float(p[x * 4 + 2]))
    }

    /// Writes a small 8-bit Rec.709-tagged HEVC `.mov` whose frames come from `frame(i) → BGRA encoded RGB`.
    public static func writeSDRVideo(to url: URL, width: Int = 128, height: Int = 72, frames: Int = 24, fps: Int32 = 24,
                                     frame: @escaping (Int, Int, Int) -> SIMD3<Float>) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let pb else { throw AutoColorError.memoryBudgetExceeded("pool") }
            CVPixelBufferLockBaseAddress(pb, [])
            let base = CVPixelBufferGetBaseAddress(pb)!
            let row = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<height {
                let p = (base + y * row).assumingMemoryBound(to: UInt8.self)
                for x in 0..<width {
                    let c = frame(i, x, y)
                    p[x * 4] = UInt8(max(0, min(255, (c.z * 255).rounded())))
                    p[x * 4 + 1] = UInt8(max(0, min(255, (c.y * 255).rounded())))
                    p[x * 4 + 2] = UInt8(max(0, min(255, (c.x * 255).rounded())))
                    p[x * 4 + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw AutoColorError.encoderUnavailable(writer.error?.localizedDescription ?? "") }
    }

    public static func temporaryURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("AutoColorKitTests-\(UUID().uuidString)-\(name)")
    }
}
