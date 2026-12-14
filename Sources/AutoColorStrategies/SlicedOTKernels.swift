import Accelerate
import Foundation

/// Scalar kernels for G.7 transport, RBF fitting and the sliced-Wasserstein diagnostic.
///
/// Samples are stored interleaved (`x0, y0, z0, x1, ...`) and loops run over raw pointers so that
/// unoptimized (debug) builds stay fast enough for tests. Arithmetic is plain IEEE Double in a fixed
/// sequential order (no vectorized reductions), so results are reproducible across hosts. Accelerate is
/// used only for the value-only sort of reference projections, which permutes values without rounding;
/// the source rank order uses an in-house stable merge sort (G.7 ties by original index).
package enum SlicedOTKernels {
    /// `exp(-e)` is exactly `+0.0` in IEEE Double for `e > 745.2`, so skipping those terms is exact.
    private static let expUnderflow = 746.0

    package static func interleave(_ v: [SIMD3<Double>]) -> [Double] {
        var out = [Double]()
        out.reserveCapacity(v.count * 3)
        for p in v { out += [p.x, p.y, p.z] }
        return out
    }

    package static func deinterleave(_ v: [Double]) -> [SIMD3<Double>] {
        stride(from: 0, to: v.count, by: 3).map { SIMD3(v[$0], v[$0 + 1], v[$0 + 2]) }
    }

    /// Interleaves `(c.x, c.y, c.z, disp.x, disp.y, disp.z)` per sample for `rbf(at:pairs:...)`.
    package static func interleave(centers: [SIMD3<Double>], displacements: [SIMD3<Double>]) -> [Double] {
        var out = [Double]()
        out.reserveCapacity(centers.count * 6)
        for (c, d) in zip(centers, displacements) { out += [c.x, c.y, c.z, d.x, d.y, d.z] }
        return out
    }

    /// `x_i · d` for interleaved samples.
    package static func project(_ packed: [Double], _ d: SIMD3<Double>) -> [Double] {
        let (d0, d1, d2) = (d.x, d.y, d.z)
        let n = packed.count / 3
        return packed.withUnsafeBufferPointer { src in
            let p = src.baseAddress!
            return [Double](unsafeUninitializedCapacity: n) { out, initialized in
                let o = out.baseAddress!
                var i = 0
                while i < n {
                    o[i] = p[3 * i] * d0 + p[3 * i + 1] * d1 + p[3 * i + 2] * d2
                    i += 1
                }
                initialized = n
            }
        }
    }

    /// Ascending value sort.
    package static func sortedAscending(_ v: [Double]) -> [Double] {
        var s = v
        let n = vDSP_Length(s.count)
        s.withUnsafeMutableBufferPointer { vDSP_vsortD($0.baseAddress!, n, 1) }
        return s
    }

    /// Indices ordered by value ascending, ties by original index: a bottom-up stable merge sort of the
    /// identity permutation (taking the left run on equal keys), so ties keep original index order.
    package static func stableOrder(_ v: [Double]) -> [Int] {
        let n = v.count
        var a = Array(0..<n), b = [Int](repeating: 0, count: n)
        var width = 1
        while width < n {
            v.withUnsafeBufferPointer { vb in
                a.withUnsafeBufferPointer { ab in
                    b.withUnsafeMutableBufferPointer { bb in
                        mergePass(keys: vb.baseAddress!, from: ab.baseAddress!, to: bb.baseAddress!, count: n, width: width)
                    }
                }
            }
            swap(&a, &b)
            width *= 2
        }
        return a
    }

    /// Merges adjacent sorted runs of `width` from `src` into `dst`.
    private static func mergePass(keys: UnsafePointer<Double>, from src: UnsafePointer<Int>, to dst: UnsafeMutablePointer<Int>,
                                  count n: Int, width: Int) {
        var lo = 0
        while lo < n {
            let mid = min(lo + width, n), hi = min(lo + 2 * width, n)
            var i = lo, j = mid, k = lo
            while i < mid && j < hi {
                if keys[src[j]] < keys[src[i]] { dst[k] = src[j]; j += 1 } else { dst[k] = src[i]; i += 1 }
                k += 1
            }
            while i < mid { dst[k] = src[i]; i += 1; k += 1 }
            while j < hi { dst[k] = src[j]; j += 1; k += 1 }
            lo = hi
        }
    }

    /// One G.7 direction on interleaved samples: pair equal ranks and update all samples simultaneously,
    /// `x_i += step * (sorted(y·d)[rank_i] - x_i·d) * d`.
    package static func transportStep(_ x: inout [Double], reference y: [Double], direction d: SIMD3<Double>, stepSize: Double) {
        let px = project(x, d)
        let py = sortedAscending(project(y, d))
        let order = stableOrder(px)
        let (d0, d1, d2) = (d.x, d.y, d.z)
        let n = px.count
        px.withUnsafeBufferPointer { pxb in
            py.withUnsafeBufferPointer { pyb in
                order.withUnsafeBufferPointer { ob in
                    x.withUnsafeMutableBufferPointer { xb in
                        let (pp, qq, oo, xx) = (pxb.baseAddress!, pyb.baseAddress!, ob.baseAddress!, xb.baseAddress!)
                        var rank = 0
                        while rank < n {
                            let i = oo[rank]
                            let s = stepSize * (qq[rank] - pp[i])
                            xx[3 * i] += s * d0
                            xx[3 * i + 1] += s * d1
                            xx[3 * i + 2] += s * d2
                            rank += 1
                        }
                    }
                }
            }
        }
    }

    /// `sum_i(w_i * disp_i) / sum_i(w_i)`, `w_i = exp(-||z - c_i||² / (2 sigma²))`, accumulated in sample
    /// order; zero when the total is below `minimumTotalWeight`. `pairs` comes from `interleave(centers:displacements:)`.
    package static func rbf(at z: SIMD3<Double>, pairs: [Double], sigma: Double, minimumTotalWeight: Double) -> SIMD3<Double> {
        let twoSigma2 = 2 * sigma * sigma
        let (z0, z1, z2) = (z.x, z.y, z.z)
        let sums: (Double, Double, Double, Double) = pairs.withUnsafeBufferPointer { buf in
            let p = buf.baseAddress!
            let end = buf.count
            var ax = 0.0, ay = 0.0, az = 0.0, total = 0.0
            var k = 0
            while k < end {
                let ex = z0 - p[k], ey = z1 - p[k + 1], ez = z2 - p[k + 2]
                let e = (ex * ex + ey * ey + ez * ez) / twoSigma2
                if e <= expUnderflow {
                    let w = exp(-e)
                    ax += w * p[k + 3]
                    ay += w * p[k + 4]
                    az += w * p[k + 5]
                    total += w
                }
                k += 6
            }
            return (ax, ay, az, total)
        }
        return sums.3 < minimumTotalWeight ? .zero : SIMD3(sums.0, sums.1, sums.2) / sums.3
    }

    /// 1D-sliced Wasserstein-2 over `directions`: `sqrt(mean_d mean_k (sort(x·d)_k - sort(y·d)_k)²)`.
    package static func slicedWasserstein(_ x: [SIMD3<Double>], _ y: [SIMD3<Double>], directions: [SIMD3<Double>]) -> Double {
        let px = interleave(x), py = interleave(y)
        let n = x.count
        var acc = 0.0
        for d in directions {
            let a = sortedAscending(project(px, d)), b = sortedAscending(project(py, d))
            var s = 0.0
            for k in 0..<n { s += (a[k] - b[k]) * (a[k] - b[k]) }
            acc += s / Double(n)
        }
        return (acc / Double(directions.count)).squareRoot()
    }
}
