import AutoColorCore
import CoreGraphics
import Foundation
import ImageIO
import simd

/// One full-resolution linear-DWG frame plus the primary grade to render it with (E.3, H.3).
package struct AdvisorFrame: Sendable {
    /// Row-major linear DWG pixels, `width * height` entries.
    package var pixels: [SIMD3<Float>]
    package var width: Int
    package var height: Int
    /// Primary grade applied before the advisor output transform (A.4 steps 1–10, no LUTs).
    package var grade: GradeParameters

    package init(pixels: [SIMD3<Float>], width: Int, height: Int, grade: GradeParameters = .identity) {
        self.pixels = pixels
        self.width = width
        self.height = height
        self.grade = grade
    }
}

/// Opaque 8-bit sRGB image, row-major interleaved `RGB` (3 bytes per pixel), before JPEG encoding.
package struct AdvisorRGB8Image: Sendable, Hashable {
    package var width: Int
    package var height: Int
    package var bytes: [UInt8]

    package init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    /// Black image of the given size.
    package static func black(width: Int, height: Int) -> AdvisorRGB8Image {
        AdvisorRGB8Image(width: width, height: height, bytes: [UInt8](repeating: 0, count: width * height * 3))
    }

    package func pixel(x: Int, y: Int) -> SIMD3<UInt8> {
        let i = (y * width + x) * 3
        return SIMD3(bytes[i], bytes[i + 1], bytes[i + 2])
    }
}

/// Internal advisor-image renderer (H.3, E.3). Pure and deterministic up to the JPEG step.
///
/// Per pixel: A.4 primary grade (linear DWG in) → A.6 SDR `100/100` filmic tone mapping in DWG →
/// DWG→linear Rec.709 with A.6 negative-component desaturation → clamp `[0,1]` → A.2 sRGB encoding →
/// (exact area box-filter fit into the tile, in encoded space) → C.2 full-range 8-bit rounding
/// (`round(255 v)`, ties away from zero). No `ColorSpaceProfile(.rec709,.sRGB)` is constructed (H.3).
///
/// JPEG: ImageIO `public.jpeg`, quality `0.80`, sRGB `CGColorSpace` attached, no caller metadata.
/// ImageIO (macOS 26) emits JFIF APP0, a small Exif APP1 and a Photoshop/IPTC APP13 segment even when no
/// properties are supplied, and does not embed an ICC profile for standard sRGB. `stripMetadata` then
/// removes every APP1–APP15 and COM segment, so the output carries only JFIF APP0 (unavoidable framing)
/// plus the image data; an untagged JPEG is interpreted as sRGB by convention.
package struct AdvisorImageRenderer: Sendable {
    package static let tileWidth = 320
    package static let tileHeight = 180
    package static let contactColumns = 4
    package static let contactRows = 2
    package static let maxContactFrames = 8
    package static let jpegQuality = 0.80
    /// SDR 100/100 → `R_max = 1` (A.6).
    private static let rMax = 1.0

    private let fromDWG = ColorMatrices.fromDWG(.rec709)
    private let rec709Y = ColorMatrices.yWeights(.rec709)

    package init() {}

    // MARK: Public sheets

    /// `4×2` contact sheet (`1280×360`) JPEG (E.3).
    package func contactSheet(frames: [AdvisorFrame]) throws -> Data {
        try Self.encodeJPEG(contactSheetPixels(frames: frames))
    }

    /// `2×1` critique sheet (`640×180`) JPEG: left identity/before, right graded/after (E.3 critique loop).
    package func critiqueSheet(before: AdvisorFrame, after: AdvisorFrame) throws -> Data {
        try Self.encodeJPEG(critiqueSheetPixels(before: before, after: after))
    }

    /// Pre-JPEG contact sheet pixels (H.3 test surface).
    package func contactSheetPixels(frames: [AdvisorFrame]) throws -> AdvisorRGB8Image {
        let chosen = Self.selectKeyframes(frames)
        return try grid(chosen, columns: Self.contactColumns, rows: Self.contactRows)
    }

    /// Pre-JPEG critique sheet pixels (H.3 test surface).
    package func critiqueSheetPixels(before: AdvisorFrame, after: AdvisorFrame) throws -> AdvisorRGB8Image {
        try grid([before, after], columns: 2, rows: 1)
    }

    // MARK: Selection and layout

    /// E.3 keyframe choice: all frames when `n <= 8`, else indices `floor(i*(n-1)/7)` for `i = 0...7`.
    package static func keyframeIndices(count n: Int) -> [Int] {
        guard n > maxContactFrames else { return Array(0..<max(n, 0)) }
        return (0..<maxContactFrames).map { $0 * (n - 1) / (maxContactFrames - 1) }
    }

    package static func selectKeyframes<T>(_ frames: [T]) -> [T] {
        keyframeIndices(count: frames.count).map { frames[$0] }
    }

    /// Aspect-preserving fitted size inside the tile (each side at least 1 pixel).
    package static func fittedSize(width w: Int, height h: Int) -> (width: Int, height: Int) {
        let s = min(Double(tileWidth) / Double(w), Double(tileHeight) / Double(h))
        let fw = min(tileWidth, max(1, Int((Double(w) * s).rounded())))
        let fh = min(tileHeight, max(1, Int((Double(h) * s).rounded())))
        return (fw, fh)
    }

    private func grid(_ frames: [AdvisorFrame], columns: Int, rows: Int) throws -> AdvisorRGB8Image {
        var sheet = AdvisorRGB8Image.black(width: columns * Self.tileWidth, height: rows * Self.tileHeight)
        for (i, frame) in frames.prefix(columns * rows).enumerated() {
            let tile = try renderTile(frame)
            Self.blit(tile, into: &sheet, tileX: (i % columns) * Self.tileWidth, tileY: (i / columns) * Self.tileHeight)
        }
        return sheet
    }

    /// Copies a fitted tile centered in its `320×180` slot; the rest of the slot stays black.
    private static func blit(_ tile: AdvisorRGB8Image, into sheet: inout AdvisorRGB8Image, tileX: Int, tileY: Int) {
        let ox = tileX + (tileWidth - tile.width) / 2
        let oy = tileY + (tileHeight - tile.height) / 2
        for y in 0..<tile.height {
            let src = y * tile.width * 3
            let dst = ((oy + y) * sheet.width + ox) * 3
            sheet.bytes.replaceSubrange(dst..<(dst + tile.width * 3), with: tile.bytes[src..<(src + tile.width * 3)])
        }
    }

    // MARK: Rendering

    /// Renders and fits one frame into an 8-bit image of its fitted tile size.
    package func renderTile(_ frame: AdvisorFrame) throws -> AdvisorRGB8Image {
        guard frame.width > 0, frame.height > 0, frame.pixels.count == frame.width * frame.height else {
            throw AutoColorError.validationFailed("advisor frame size does not match its pixel count")
        }
        let encoded = renderEncoded(frame)
        let (fw, fh) = Self.fittedSize(width: frame.width, height: frame.height)
        let fitted = Self.boxResample(encoded, width: frame.width, height: frame.height, toWidth: fw, toHeight: fh)
        return AdvisorRGB8Image(width: fw, height: fh, bytes: fitted.flatMap(Self.quantize))
    }

    /// Full-resolution sRGB-encoded values in `[0,1]` (before resampling and quantization).
    package func renderEncoded(_ frame: AdvisorFrame) -> [Vec3] {
        let grade = PrimaryGrade(frame.grade)
        return frame.pixels.map { encodePixel(Vec3($0), grade: grade) }
    }

    /// H.3 per-pixel transform: linear DWG → sRGB-encoded Rec.709 in `[0,1]`.
    package func encodePixel(_ rgb: Vec3, grade: PrimaryGrade) -> Vec3 {
        let graded = PrimaryGrade.decodeDI(grade.applyToDI(rgb))
        let toned = OutputTransform.toneMapDWG(graded, rMax: Self.rMax, hdrToSDR: false)
        let rec709 = OutputTransform.desaturateNegative(fromDWG * toned, outY: rec709Y)
        let lin = simd_clamp(rec709, .zero, Vec3(repeating: Self.rMax))
        let enc = Vec3(Transfer.encodeSRGB(lin.x), Transfer.encodeSRGB(lin.y), Transfer.encodeSRGB(lin.z))
        return simd_clamp(enc, .zero, .one)
    }

    /// C.2 full-range 8-bit code: `round(255 v)` with ties away from zero, after clamping to `[0,1]`.
    package static func quantize(_ v: Vec3) -> [UInt8] {
        [code(v.x), code(v.y), code(v.z)]
    }

    package static func code(_ v: Double) -> UInt8 {
        let c = v.isFinite ? min(max(v, 0), 1) : 0
        return UInt8((255 * c).rounded(.toNearestOrAwayFromZero))
    }

    // MARK: Exact box filter

    /// Exact area-weighted (box) resampling, separable: each output pixel averages the source area it covers.
    package static func boxResample(_ src: [Vec3], width w: Int, height h: Int, toWidth fw: Int, toHeight fh: Int) -> [Vec3] {
        let xw = coverage(source: w, target: fw)
        let yw = coverage(source: h, target: fh)
        var rowsResampled = [Vec3](repeating: .zero, count: fw * h)
        for y in 0..<h {
            for x in 0..<fw {
                rowsResampled[y * fw + x] = xw[x].reduce(Vec3.zero) { $0 + src[y * w + $1.index] * $1.weight }
            }
        }
        var out = [Vec3](repeating: .zero, count: fw * fh)
        for y in 0..<fh {
            for x in 0..<fw {
                out[y * fw + x] = yw[y].reduce(Vec3.zero) { $0 + rowsResampled[$1.index * fw + x] * $1.weight }
            }
        }
        return out
    }

    /// For each target index, the source indices it overlaps and their normalized overlap weights.
    package static func coverage(source n: Int, target m: Int) -> [[(index: Int, weight: Double)]] {
        let scale = Double(n) / Double(m)
        return (0..<m).map { t in
            let lo = Double(t) * scale, hi = Double(t + 1) * scale
            let first = Int(lo.rounded(.down)), last = min(n - 1, Int(hi.rounded(.up)) - 1)
            return (first...max(first, last)).compactMap { s -> (index: Int, weight: Double)? in
                let overlap = min(hi, Double(s + 1)) - max(lo, Double(s))
                return overlap > 0 ? (s, overlap / scale) : nil
            }
        }
    }

    // MARK: JPEG

    /// ImageIO JPEG at quality `0.80` with the standard sRGB color space and no supplied metadata (E.3, H.3).
    package static func encodeJPEG(_ image: AdvisorRGB8Image) throws -> Data {
        let cg = try makeCGImage(image)
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            throw AutoColorError.encoderUnavailable("ImageIO JPEG destination")
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: jpegQuality]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw AutoColorError.encoderUnavailable("ImageIO JPEG finalize") }
        return try stripMetadata(out as Data)
    }

    /// Removes APP1–APP15 (Exif, XMP, ICC, IPTC, …) and COM segments before the first SOS marker (E.3 "no metadata").
    package static func stripMetadata(_ jpeg: Data) throws -> Data {
        let b = [UInt8](jpeg)
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { throw AutoColorError.encoderUnavailable("ImageIO JPEG output malformed") }
        var out: [UInt8] = [0xFF, 0xD8]
        var i = 2
        while i + 3 < b.count, b[i] == 0xFF, b[i + 1] != 0xDA {
            let end = i + 2 + (Int(b[i + 2]) << 8 | Int(b[i + 3]))
            guard end <= b.count else { throw AutoColorError.encoderUnavailable("ImageIO JPEG segment overrun") }
            let marker = b[i + 1]
            if !((0xE1...0xEF).contains(marker) || marker == 0xFE) { out.append(contentsOf: b[i..<end]) }
            i = end
        }
        out.append(contentsOf: b[i...])
        return Data(out)
    }

    private static func makeCGImage(_ image: AdvisorRGB8Image) throws -> CGImage {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(image.bytes) as CFData),
              let cg = CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 24,
                               bytesPerRow: image.width * 3, space: space,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw AutoColorError.encoderUnavailable("CGImage creation for advisor sheet") }
        return cg
    }
}
