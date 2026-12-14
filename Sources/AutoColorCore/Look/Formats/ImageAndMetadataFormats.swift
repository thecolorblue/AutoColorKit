import CoreGraphics
import Foundation
import ImageIO
import simd
import UniformTypeIdentifiers

// MARK: - HaldCLUT (.png / .tiff)

/// HaldCLUT images: level `L` holds an `L²`-sized cube in an `L³ × L³` image, red fastest, then green, then blue.
/// Pixels are read raw (no color management). Export writes 16-bit PNG and reports quantization error.
package struct HaldCLUTFormat: LookFormatReader, LookFormatWriter {
    package init() {}

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw LookError.parse(line: nil, message: "unreadable HaldCLUT image")
        }
        let w = img.width, h = img.height
        guard w == h else { throw LookError.parse(line: nil, message: "HaldCLUT must be square") }
        let level = Int(cbrt(Double(w)).rounded())
        let pow3 = level * level * level
        guard pow3 == w, level >= 2 else { throw LookError.parse(line: nil, message: "image side \(w) is not a cube of an integer level") }
        let n = level * level
        guard LookLUT3D.sizeRange.contains(n) else { throw LookError.parse(line: nil, message: "HaldCLUT level \(level) out of range") }
        let px = try Self.rgb(img)
        var warnings = [LookWarning]()
        if img.bitsPerComponent < 16 {
            warnings.append(LookWarning(code: "lowPrecision", message: "\(img.bitsPerComponent)-bit HaldCLUT; 16-bit is preferred"))
        }
        let lut = try LUT3D(size: n, table: px)
        let look = Look(inputSpace: options.inputSpace, outputSpace: options.resolvedOutputSpace, operations: [.lut3D(try LookLUT3D(lut: lut))])
        return ImportResult(value: LookSet(looks: [look]), format: .haldCLUT, warnings: warnings)
    }

    /// Raw RGB values in `[0,1]` in image order (row-major), without color conversion.
    static func rgb(_ img: CGImage) throws -> [SIMD3<Float>] {
        let w = img.width, h = img.height
        guard let cs = CGColorSpace(name: CGColorSpace.genericRGBLinear) ?? Optional(CGColorSpaceCreateDeviceRGB()) else {
            throw LookError.parse(line: nil, message: "no RGB color space")
        }
        // Draw into a 16-bit RGBA context using the image's own color space so no conversion happens.
        let space = img.colorSpace ?? cs
        guard space.model == .rgb else { throw LookError.parse(line: nil, message: "HaldCLUT must be RGB") }
        var buf = [UInt16](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8,
                                      space: space, bitmapInfo: info) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw LookError.parse(line: nil, message: "cannot decode HaldCLUT pixels") }
        var out = [SIMD3<Float>]()
        out.reserveCapacity(w * h)
        let scale: Float = 1.0 / 65535
        for i in 0..<(w * h) {
            let r = Float(buf[4 * i]), g = Float(buf[4 * i + 1]), b = Float(buf[4 * i + 2])
            out.append(SIMD3<Float>(r, g, b) * scale)
        }
        return out
    }

    package func fidelity(of look: Look) -> ExportFidelity? { .baked(maxError: .nan) }

    package func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult {
        let look = set.looks[0]
        // Pick the level whose cube size is closest to the requested LUT size (level 2...11).
        let level = max(2, min(11, Int(Double(options.lutSize).squareRoot().rounded())))
        let n = level * level, side = level * level * level
        var opts = options
        opts.lutSize = n
        var warnings = [LookWarning]()
        var lut: LUT3D
        var bakeErr: Float = 0
        if case .lut3D(let l) = ExportBaking.singleOp(look), l.shaper == nil, l.size == n, l.lut.domainMin == .zero, l.lut.domainMax == .one {
            lut = l.lut
        } else {
            let (b, w) = try ExportBaking.bake3D(look, options: opts, allowShaper: false)
            lut = b.lut.lut
            bakeErr = b.maxError
            warnings += w
        }
        var buf = [UInt16](repeating: 0, count: side * side * 3)
        var qErr: Float = 0
        for (i, v) in lut.table.enumerated() {
            let c = simd_clamp(v, .zero, .one) * 65535
            for k in 0..<3 {
                let q = c[k].rounded()
                qErr = max(qErr, abs(q - c[k]) / 65535)
                buf[3 * i + k] = UInt16(q).bigEndian
            }
        }
        if lut.table.contains(where: { $0.min() < 0 || $0.max() > 1 }) {
            warnings.append(LookWarning(code: "clipped", message: "HaldCLUT stores [0,1]; out-of-range outputs were clipped"))
        }
        let data = NSMutableData()
        guard let provider = CGDataProvider(data: Data(bytes: buf, count: buf.count * 2) as CFData),
              let img = CGImage(width: side, height: side, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: side * 6,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw LookError.unsupportedExport("cannot encode HaldCLUT PNG")
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { throw LookError.unsupportedExport("PNG encoding failed") }
        warnings.append(LookWarning(code: "quantized", message: "16-bit HaldCLUT level \(level) (quantization error \(qErr))"))
        return ExportResult(data: data as Data, fidelity: .baked(maxError: max(bakeErr, qErr)), warnings: warnings)
    }
}

// MARK: - HDR10+ JSON (read-only)

/// HDR10+ scene metadata JSON (the `SceneInfo` / `SceneInfoSummary` layout produced by common HDR10+ tools).
/// Each scene becomes a look `.rec2100PQ → .rec2100PQ` containing `.toneMap(.hdr10PlusBezier)` with its frame range.
package struct HDR10PlusFormat: LookFormatReader {
    package init() {}

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scenes = root["SceneInfo"] as? [[String: Any]], !scenes.isEmpty else {
            throw LookError.parse(line: nil, message: "HDR10+ JSON needs a non-empty SceneInfo array")
        }
        var warnings = [LookWarning]()
        let summary = root["SceneInfoSummary"] as? [String: Any]
        let firstFrames = summary?["SceneFirstFrameIndex"] as? [Int]
        let frameCounts = summary?["SceneFrameNumbers"] as? [Int]
        var byScene = [(id: Int, frame: Int, entry: [String: Any])]()
        for (i, s) in scenes.enumerated() {
            let id = s["SceneId"] as? Int ?? i
            let frame = s["SequenceFrameIndex"] as? Int ?? i
            if byScene.last?.id != id { byScene.append((id, frame, s)) }
        }
        var looks = [Look]()
        for (k, sc) in byScene.enumerated() {
            let s = sc.entry
            guard let bez = s["BezierCurveData"] as? [String: Any] else {
                throw LookError.parse(line: nil, message: "scene \(sc.id) has no BezierCurveData")
            }
            let anchors = (bez["Anchors"] as? [NSNumber] ?? []).map { $0.floatValue / 1023 }
            let kx = (bez["KneePointX"] as? NSNumber)?.floatValue ?? 0, ky = (bez["KneePointY"] as? NSNumber)?.floatValue ?? 0
            let target = (s["TargetedSystemDisplayMaximumLuminance"] as? NSNumber)?.floatValue ?? 0
            let lum = s["LuminanceParameters"] as? [String: Any]
            let maxScl = (lum?["MaxScl"] as? [NSNumber])?.map { $0.floatValue / 10 }.max() ?? 1000
            guard target > 0 else { throw LookError.parse(line: nil, message: "scene \(sc.id) has no targeted display luminance") }
            if (s["NumberOfWindows"] as? Int ?? 1) > 1 {
                warnings.append(LookWarning(code: "windows", message: "scene \(sc.id): only the first processing window is used"))
            }
            let curve = HDR10PlusCurve(kneePointX: kx / 4095, kneePointY: ky / 4095, anchors: anchors, targetDisplayLuminance: target,
                                       sourceMaxLuminance: max(maxScl, 1))
            let op = ColorOperation.toneMap(.hdr10PlusBezier(curve))
            try op.validate()
            let start = firstFrames.flatMap { $0.indices.contains(k) ? $0[k] : nil } ?? sc.frame
            let end = start + (frameCounts.flatMap { $0.indices.contains(k) ? $0[k] : nil }
                               ?? ((k + 1 < byScene.count ? byScene[k + 1].frame : start + 1) - sc.frame))
            let ops: [ColorOperation] = [.transfer(.pq(referenceWhiteNits: 203), .decode), .gamut(from: .rec2020, to: .dwg, adaptation: .bradford),
                                         op, .gamut(from: .dwg, to: .rec2020, adaptation: .bradford), .transfer(.pq(referenceWhiteNits: 203), .encode)]
            var out = ColorSpace.rec2100PQ
            out.peakLuminance = target
            looks.append(Look(id: "scene-\(sc.id)", name: "HDR10+ scene \(sc.id)", inputSpace: .rec2100PQ, outputSpace: out, operations: ops,
                              metadata: LookMetadata(tags: ["hdr10plus"], frameRange: LookMetadata.FrameRange(start: start, end: max(end, start + 1)))))
        }
        return ImportResult(value: LookSet(looks: looks), format: .hdr10PlusJSON, warnings: warnings)
    }
}
