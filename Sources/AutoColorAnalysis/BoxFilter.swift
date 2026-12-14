import AutoColorCore
import Foundation
import simd

/// H.4 exact area-weighted box downsampling in CPU Double (separable spans; product weights equal exact 2D overlap
/// areas). Canonical 256×144 proxies and 64×36 features are produced with this, never with GPU filtering.
package enum ExactBoxFilter {
    /// For each destination index, the overlapped source indices and their overlap lengths (destination-normalized).
    package static func spans(source n: Int, destination m: Int) -> [[(index: Int, weight: Double)]] {
        let scale = Double(n) / Double(m)
        return (0..<m).map { d in
            let lo = Double(d) * scale, hi = Double(d + 1) * scale
            var out = [(Int, Double)]()
            var i = Int(lo.rounded(.down))
            while Double(i) < hi && i < n {
                let w = min(Double(i + 1), hi) - max(Double(i), lo)
                if w > 0 { out.append((i, w / scale)) }
                i += 1
            }
            return out
        }
    }

    /// Downsamples row-major linear RGB(A) to `toWidth × toHeight` linear RGB.
    package static func downsample(_ src: [SIMD4<Float>], width w: Int, height h: Int, toWidth tw: Int, toHeight th: Int) -> [SIMD3<Double>] {
        precondition(src.count == w * h && tw > 0 && th > 0)
        let xs = spans(source: w, destination: tw), ys = spans(source: h, destination: th)
        // Horizontal pass per source row.
        var rows = [SIMD3<Double>](repeating: .zero, count: tw * h)
        for y in 0..<h {
            let base = y * w
            for (dx, span) in xs.enumerated() {
                var acc = SIMD3<Double>.zero
                for (i, wgt) in span {
                    let p = src[base + i]
                    acc += SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z)) * wgt
                }
                rows[y * tw + dx] = acc
            }
        }
        // Vertical pass.
        var out = [SIMD3<Double>](repeating: .zero, count: tw * th)
        for (dy, span) in ys.enumerated() {
            for dx in 0..<tw {
                var acc = SIMD3<Double>.zero
                for (j, wgt) in span { acc += rows[j * tw + dx] * wgt }
                out[dy * tw + dx] = acc
            }
        }
        return out
    }
}
