import Foundation
import simd

/// Shared scalar helpers (Appendix G.10 "Shared scalar edge rules").
package enum ScalarMath {
    /// `smoothstep(a,b,x)`: `t = clamp((x-a)/(b-a),0,1)`, returns `t*t*(3-2t)`. Requires `a < b`.
    @inlinable
    package static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        precondition(a < b, "smoothstep requires a < b")
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    @inlinable
    package static func clamp(_ x: Double, _ lo: Double, _ hi: Double) -> Double {
        min(max(x, lo), hi)
    }

    @inlinable
    package static func signedPow(_ x: Double, _ p: Double) -> Double {
        x >= 0 ? pow(x, p) : -pow(-x, p)
    }

    /// Median of an unweighted array; even lengths average the two middle values.
    package static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
    }

    /// G.5 proxy order statistic: `p_q = sorted[ceil(q*N)-1]` for q > 0, `sorted[0]` for q == 0.
    package static func orderStatistic(sorted: [Double], q: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        if q <= 0 { return sorted[0] }
        let idx = Int((q * Double(sorted.count)).rounded(.up)) - 1
        return sorted[min(max(idx, 0), sorted.count - 1)]
    }
}

package typealias Vec3 = SIMD3<Double>
package typealias Mat3 = simd_double3x3

package extension simd_double3x3 {
    /// Builds a matrix from row-major rows (`v_out = M * v_in`).
    init(rowMajor r: [[Double]]) {
        precondition(r.count == 3 && r.allSatisfy { $0.count == 3 })
        self.init(rows: [Vec3(r[0][0], r[0][1], r[0][2]),
                         Vec3(r[1][0], r[1][1], r[1][2]),
                         Vec3(r[2][0], r[2][1], r[2][2])])
    }

    /// Row-major flattened values.
    var rowMajorValues: [Double] {
        let t = transpose
        return [t.columns.0.x, t.columns.0.y, t.columns.0.z,
                t.columns.1.x, t.columns.1.y, t.columns.1.z,
                t.columns.2.x, t.columns.2.y, t.columns.2.z]
    }

    static var identity3: simd_double3x3 { matrix_identity_double3x3 }

    static func diagonal(_ d: Vec3) -> simd_double3x3 { simd_double3x3(diagonal: d) }
}

package extension SIMD3 where Scalar == Double {
    init(_ f: SIMD3<Float>) { self.init(Double(f.x), Double(f.y), Double(f.z)) }
    var float: SIMD3<Float> { SIMD3<Float>(Float(x), Float(y), Float(z)) }
    var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite }
}
