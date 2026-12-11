import Foundation
import simd

/// Bradford white balance from temperature/tint (A.4 step 2, G.1).
package enum WhiteBalance {
    /// A.4 mired mapping: -1 → 4000 K, 0 → 6504 K, +1 → 10000 K.
    package static func sourceCCT(temperature: Double) -> Double {
        let m0 = 1e6 / 6504.0
        let m = temperature >= 0 ? m0 + temperature * (100 - m0) : m0 + (-temperature) * (250 - m0)
        return 1e6 / m
    }

    /// Kang 2002 Planckian-locus x(T), y(T) (Colour reference coefficients).
    package static func planckianXY(_ t: Double) -> (Double, Double) {
        let x: Double
        let y: Double
        if t <= 4000 {
            x = -0.2661239e9 / pow(t, 3) - 0.2343589e6 / (t * t) + 0.8776956e3 / t + 0.179910
            y = -0.9549476 * pow(x, 3) - 1.37418593 * x * x + 2.09137015 * x - 0.16748867
        } else {
            x = -3.0258469e9 / pow(t, 3) + 2.1070379e6 / (t * t) + 0.2226347e3 / t + 0.240390
            y = 3.0817580 * pow(x, 3) - 5.87338670 * x * x + 3.75112997 * x - 0.37001483
        }
        return (x, y)
    }

    package static func uv(_ x: Double, _ y: Double) -> SIMD2<Double> {
        let d = -2 * x + 12 * y + 3
        return SIMD2(4 * x / d, 6 * y / d)
    }

    package static func q(_ t: Double) -> SIMD2<Double> {
        let (x, y) = planckianXY(t)
        return uv(x, y)
    }

    /// Source white XYZ (Y = 1) for (temperature, tint), per G.1.
    package static func sourceWhiteXYZ(temperature: Double, tint: Double) -> Vec3 {
        let t = sourceCCT(temperature: temperature)
        let a = uv(0.3127, 0.3290) + q(t) - q(6504)
        let d = q(min(t + 1, 10001)) - q(max(t - 1, 3999))
        var n = simd_normalize(SIMD2(-d.y, d.x))
        if n.y < 0 { n = -n }
        let p = a + tint * 0.03 * n
        let u = p.x, v = p.y
        let den = 2 * u - 8 * v + 4
        let xs = 3 * u / den, ys = 2 * v / den
        return Vec3(xs / ys, 1, (1 - xs - ys) / ys)
    }

    /// Linear DWG white-balance matrix `M_wb`. Exact identity at (0,0).
    package static func matrix(temperature: Double, tint: Double) -> Mat3 {
        if temperature == 0 && tint == 0 { return .identity3 }
        let xyzS = sourceWhiteXYZ(temperature: temperature, tint: tint)
        let lmsD65 = ColorMatrices.bradford * ColorMatrices.d65XYZ
        let lmsS = ColorMatrices.bradford * xyzS
        let cat = ColorMatrices.bradfordInverse * Mat3.diagonal(lmsD65 / lmsS) * ColorMatrices.bradford
        return ColorMatrices.xyzToRGB(.dwg) * cat * ColorMatrices.rgbToXYZ(.dwg)
    }
}
