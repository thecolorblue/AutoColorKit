import AutoColorCore
import Foundation
import simd

/// Clockwise rotation that maps the stored buffer to display orientation (the preferred transform's
/// 90° multiple, PLAN D.2). Raw values are degrees.
package enum VisionOrientation: Int, Sendable, Hashable, CaseIterable {
    case up = 0
    case rotated90 = 90
    case rotated180 = 180
    case rotated270 = 270

    /// The rotation that undoes this one.
    package var inverse: VisionOrientation {
        VisionOrientation(rawValue: (360 - rawValue) % 360)!
    }

    /// Whether width and height swap under this rotation.
    package var swapsAxes: Bool { self == .rotated90 || self == .rotated270 }
}

/// A value that the D.2 box filter can accumulate (Double reductions).
package protocol BoxAccumulable: Sendable {
    static var zero: Self { get }
    static func + (lhs: Self, rhs: Self) -> Self
    func scaled(by w: Double) -> Self
}

extension Double: BoxAccumulable {
    package func scaled(by w: Double) -> Double { self * w }
}

extension SIMD3: BoxAccumulable where Scalar == Double {
    package func scaled(by w: Double) -> SIMD3<Double> { self * w }
}

/// Pure image operations used by the D.4 skin mask. All CPU Double, row-major, deterministic.
package enum VisionImageOps {
    // MARK: - D.2 exact area-weighted box filter

    /// One destination cell's source span along an axis: first source index and per-pixel overlap weights.
    package struct AxisSpan: Sendable, Equatable {
        package var first: Int
        package var weights: [Double]
    }

    /// Overlap weights of source pixels `[i, i+1)` with `[d*S/D, (d+1)*S/D)` for every destination index `d` (D.2).
    package static func axisSpans(source s: Int, destination d: Int) -> [AxisSpan] {
        precondition(s > 0 && d > 0, "box filter dimensions must be positive")
        return (0..<d).map { k in
            let lo = Double(k * s) / Double(d)
            let hi = Double((k + 1) * s) / Double(d)
            let first = Int(lo.rounded(.down))
            let last = min(Int(hi.rounded(.up)) - 1, s - 1)
            let weights = (first...max(first, last)).map { i in
                max(0, min(Double(i + 1), hi) - max(Double(i), lo))
            }
            return AxisSpan(first: first, weights: weights)
        }
    }

    /// D.2 exact area-weighted box filter: destination `(x,y)` averages source rectangle
    /// `[x*W/w,(x+1)*W/w) × [y*H/h,(y+1)*H/h)` weighting each source pixel by its fractional overlap.
    /// Reductions are row-major in Double. `sample(i)` reads row-major source index `i`.
    package static func boxFilter<T: BoxAccumulable>(width: Int, height: Int, toWidth dw: Int, toHeight dh: Int,
                                                     sample: (Int) -> T) -> [T] {
        let xs = axisSpans(source: width, destination: dw)
        let ys = axisSpans(source: height, destination: dh)
        var out = [T]()
        out.reserveCapacity(dw * dh)
        for ySpan in ys {
            let wy = ySpan.weights.reduce(0, +)
            for xSpan in xs {
                let area = wy * xSpan.weights.reduce(0, +)
                var acc = T.zero
                for (j, wyj) in ySpan.weights.enumerated() {
                    let row = (ySpan.first + j) * width
                    for (i, wxi) in xSpan.weights.enumerated() {
                        acc = acc + sample(row + xSpan.first + i).scaled(by: wxi * wyj)
                    }
                }
                out.append(area > 0 ? acc.scaled(by: 1 / area) : T.zero)
            }
        }
        return out
    }

    // MARK: - Orientation

    /// Rotates a row-major image clockwise by `orientation`. Returns the pixels and new dimensions.
    package static func rotate<T>(_ px: [T], width w: Int, height h: Int,
                                  by orientation: VisionOrientation) -> (pixels: [T], width: Int, height: Int) {
        precondition(px.count == w * h, "pixel count mismatch")
        let (ow, oh) = orientation.swapsAxes ? (h, w) : (w, h)
        var out = [T]()
        out.reserveCapacity(px.count)
        for y in 0..<oh {
            for x in 0..<ow {
                let (sx, sy): (Int, Int)
                switch orientation {
                case .up: (sx, sy) = (x, y)
                case .rotated90: (sx, sy) = (y, h - 1 - x)
                case .rotated180: (sx, sy) = (w - 1 - x, h - 1 - y)
                case .rotated270: (sx, sy) = (w - 1 - y, x)
                }
                out.append(px[sy * w + sx])
            }
        }
        return (out, ow, oh)
    }

    /// D.2 Vision sample dimensions in display orientation: long edge `min(maxEdge, sourceLongEdge)`,
    /// short edge `round(short * scale)` (at least 1).
    package static func visionSampleSize(width: Int, height: Int, orientation: VisionOrientation,
                                         maxEdge: Int) -> (width: Int, height: Int) {
        let (dw, dh) = orientation.swapsAxes ? (height, width) : (width, height)
        let long = max(dw, dh), short = min(dw, dh)
        let targetLong = max(1, min(maxEdge, long))
        let scale = Double(targetLong) / Double(long)
        let targetShort = max(1, Int((Double(short) * scale).rounded(.toNearestOrAwayFromZero)))
        return dw >= dh ? (targetLong, targetShort) : (targetShort, targetLong)
    }

    // MARK: - D.4 step 2: even-odd rasterization

    /// Even-odd fill of closed rings (each implicitly closed by joining its endpoints), sampled at pixel
    /// centers `(x+0.5, y+0.5)` in top-left-origin pixel coordinates (D.4 step 2, G.5 Skin).
    package static func rasterizeEvenOdd(_ rings: [[SIMD2<Double>]], width: Int, height: Int) -> [Bool] {
        var mask = [Bool](repeating: false, count: width * height)
        let edges = rings.flatMap(closedEdges)
        guard !edges.isEmpty else { return mask }
        for y in 0..<height {
            let cy = Double(y) + 0.5
            let xs = edges.compactMap { crossing(edge: $0, atY: cy) }.sorted()
            var k = 0
            while k + 1 < xs.count {
                let x0 = max(0, Int((xs[k] - 0.5).rounded(.up)))
                let x1 = min(width, Int((xs[k + 1] - 0.5).rounded(.up)))
                if x0 < x1 { for x in x0..<x1 { mask[y * width + x].toggle() } }
                k += 2
            }
        }
        return mask
    }

    private static func closedEdges(_ ring: [SIMD2<Double>]) -> [(SIMD2<Double>, SIMD2<Double>)] {
        guard ring.count >= 3 else { return [] }
        return ring.indices.map { (ring[$0], ring[($0 + 1) % ring.count]) }
    }

    /// X coordinate where the edge crosses the horizontal line `y` (half-open in y, so vertices count once).
    private static func crossing(edge: (SIMD2<Double>, SIMD2<Double>), atY y: Double) -> Double? {
        let (a, b) = edge
        guard (a.y > y) != (b.y > y) else { return nil }
        return a.x + (y - a.y) * (b.x - a.x) / (b.y - a.y)
    }

    /// One face's skin polygon mask: `faceContour` (even-odd) minus each feature ring (even-odd) (D.4 step 2).
    package static func faceMask(contour: [SIMD2<Double>], holes: [[SIMD2<Double>]], width: Int, height: Int) -> [Bool] {
        let face = rasterizeEvenOdd([contour], width: width, height: height)
        return holes.reduce(face) { acc, hole in
            let h = rasterizeEvenOdd([hole], width: width, height: height)
            return zip(acc, h).map { $0 && !$1 }
        }
    }

    // MARK: - D.4 step 3: per-face disk erosion

    /// Erosion radius for a face: `ceil(0.04 * faceWidth)` in Vision-sample pixels (D.4 step 3).
    package static func erosionRadius(faceWidth: Double) -> Int {
        max(0, Int((0.04 * faceWidth).rounded(.up)))
    }

    /// Erodes `mask` by a disk whose radius varies per pixel (`radius[i] < 0` means "not covered": pixel dropped).
    /// A pixel survives iff every pixel `(dx,dy)` with `dx²+dy² <= r²` lies inside the image and inside `mask`.
    package static func erode(_ mask: [Bool], width: Int, height: Int, radius: [Int]) -> [Bool] {
        precondition(mask.count == width * height && radius.count == mask.count, "mask size mismatch")
        let prefix = rowPrefixSums(mask, width: width, height: height)
        return mask.indices.map { i in
            guard mask[i], radius[i] >= 0 else { return false }
            return diskInside(x: i % width, y: i / width, r: radius[i], width: width, height: height, prefix: prefix)
        }
    }

    private static func rowPrefixSums(_ mask: [Bool], width: Int, height: Int) -> [Int] {
        var p = [Int](repeating: 0, count: (width + 1) * height)
        for y in 0..<height {
            for x in 0..<width {
                p[y * (width + 1) + x + 1] = p[y * (width + 1) + x] + (mask[y * width + x] ? 1 : 0)
            }
        }
        return p
    }

    private static func diskInside(x: Int, y: Int, r: Int, width: Int, height: Int, prefix: [Int]) -> Bool {
        for dy in -r...r {
            let hw = Int(Double(r * r - dy * dy).squareRoot().rounded(.down))
            let yy = y + dy, x0 = x - hw, x1 = x + hw
            guard yy >= 0, yy < height, x0 >= 0, x1 < width else { return false }
            let base = yy * (width + 1)
            if prefix[base + x1 + 1] - prefix[base + x0] != x1 - x0 + 1 { return false }
        }
        return true
    }

    /// Per-pixel erosion radius (D.4 step 3): the largest radius among faces whose bounding box contains the
    /// pixel center; pixels outside every box use the largest radius among faces whose polygon covers them;
    /// otherwise `-1`.
    package static func radiusMap(faces: [(box: CGRect, radius: Int, mask: [Bool])], width: Int, height: Int) -> [Int] {
        (0..<(width * height)).map { i in
            let c = CGPoint(x: Double(i % width) + 0.5, y: Double(i / width) + 0.5)
            let inBox = faces.filter { $0.box.contains(c) }.map(\.radius).max()
            return inBox ?? faces.filter { $0.mask[i] }.map(\.radius).max() ?? -1
        }
    }

    // MARK: - D.4 step 4: display-Oklab gate

    /// D.4 step 4 thresholds on display Oklab.
    package enum SkinGate {
        package static let lightness: ClosedRange<Double> = 0.22...0.88
        package static let hueDegrees: ClosedRange<Double> = 15...75
        package static let chroma: ClosedRange<Double> = 0.02...0.22
    }

    /// Display Oklab of a linear DWG pixel rendered with identity primaries through `output` (G.5:
    /// output-linear relative to reference white → XYZ (D65, via DWG) → Oklab).
    package static func displayOklab(_ rgb: Vec3, output: OutputTransform) -> Vec3 {
        let lin = output.render(rgb).linear
        return Oklab.fromXYZ(ColorMatrices.rgbToXYZ(.dwg) * output.outputLinearToDWG(lin))
    }

    /// Whether a display-Oklab value passes the D.4 skin gate (hue in degrees on `[0,360)`).
    package static func passesSkinGate(_ lab: Vec3) -> Bool {
        let c = (lab.y * lab.y + lab.z * lab.z).squareRoot()
        var h = atan2(lab.z, lab.y) * 180 / .pi
        if h < 0 { h += 360 }
        return SkinGate.lightness.contains(lab.x) && SkinGate.chroma.contains(c) && SkinGate.hueDegrees.contains(h)
    }

    // MARK: - D.4 step 5: proxy mask

    /// Rotates a Vision-sample mask back to stored orientation, box-averages it to `256×144` (D.2 filter,
    /// non-uniform stretch) and thresholds at `>= 0.5` (D.4 step 5).
    package static func proxyMask(_ mask: [Bool], width: Int, height: Int, orientation: VisionOrientation,
                                  proxyWidth: Int = 256, proxyHeight: Int = 144) -> [UInt8] {
        let stored = rotate(mask, width: width, height: height, by: orientation.inverse)
        let avg = boxFilter(width: stored.width, height: stored.height, toWidth: proxyWidth, toHeight: proxyHeight) {
            stored.pixels[$0] ? 1.0 : 0.0
        }
        return avg.map { $0 >= 0.5 ? 1 : 0 }
    }
}
