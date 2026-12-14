import Foundation
import simd

/// Tone-mapping operator math. Input and output are linear DWG with 1.0 = reference white.
/// A.6 operators call the pipeline's `OutputTransform` helpers; BT.2390 / BT.2446 / HDR10+ are interchange-only (L4).
package enum ToneMapping {
    package static func apply(_ op: ToneMapOperator, _ rgb: Vec3) -> Vec3 {
        switch op {
        case .bypass: return rgb
        case .filmicRolloff(let w, let p): return OutputTransform.toneMapDWG(rgb, rMax: Double(p) / Double(w), hdrToSDR: false)
        case .hdrToSDR: return OutputTransform.toneMapDWG(rgb, rMax: 1, hdrToSDR: true)
        case .bt2390EETF(let t, let s, let w):
            return scaleLuminance(rgb) { bt2390(nits: $0 * Double(w), sourcePeak: Double(s), targetPeak: Double(t)) / Double(w) }
        case .bt2446MethodA(let t, let w):
            return scaleLuminance(rgb) { bt2446A(sdrRelative: $0, hdrPeak: Double(t)) / Double(w) }
        case .hdr10PlusBezier(let c):
            return scaleLuminance(rgb) { hdr10Plus(nits: $0 * 203, curve: c) / 203 }
        }
    }

    /// Applies a luminance mapping as a hue-preserving RGB scale.
    package static func scaleLuminance(_ rgb: Vec3, _ f: (Double) -> Double) -> Vec3 {
        let y = (ColorMatrices.dwgY * rgb).sum()
        guard y > 1e-9 else { return rgb }
        return rgb * (f(y) / y)
    }

    /// BT.2390-3 EETF in the PQ domain (black level 0).
    package static func bt2390(nits: Double, sourcePeak: Double, targetPeak: Double) -> Double {
        let pqSrc = Transfer.encodePQNits(sourcePeak)
        let e1 = min(max(Transfer.encodePQNits(max(nits, 0)) / pqSrc, 0), 1)
        let maxLum = Transfer.encodePQNits(targetPeak) / pqSrc
        let ks = 1.5 * maxLum - 0.5
        var e2 = e1
        if e1 >= ks, ks < 1 {
            let t = (e1 - ks) / (1 - ks)
            let t2 = t * t, t3 = t2 * t
            e2 = (2 * t3 - 3 * t2 + 1) * ks + (t3 - 2 * t2 + t) * (1 - ks) + (-2 * t3 + 3 * t2) * maxLum
        }
        return Transfer.decodePQNits(min(max(e2, 0), 1) * pqSrc)
    }

    /// BT.2446 Method A inverse (SDR → HDR) on luminance. Input is SDR-relative (1.0 = SDR white); output in nits.
    package static func bt2446A(sdrRelative y: Double, hdrPeak: Double) -> Double {
        let sdrPeak = 100.0
        let rhoS = 1 + 32 * pow(sdrPeak / 10000, 1 / 2.4)
        let rhoH = 1 + 32 * pow(hdrPeak / 10000, 1 / 2.4)
        let ySDR = pow(min(max(y, 0), 1), 1 / 2.4)
        let yc = Foundation.log(1 + (rhoS - 1) * ySDR) / Foundation.log(rhoS)
        let yp: Double
        let knee1 = 1.077 * 0.7399
        let knee2 = -1.1510 * 0.9909 * 0.9909 + 2.7811 * 0.9909 - 0.6302
        if yc <= knee1 {
            yp = yc / 1.077
        } else if yc <= knee2 {
            // Solve -1.1510 p² + 2.7811 p − 0.6302 = yc for the root in [0.7399, 0.9909].
            let a = -1.1510, b = 2.7811, c = -0.6302 - yc
            yp = (-b + (b * b - 4 * a * c).squareRoot()) / (2 * a)
        } else {
            yp = 2 * yc - 1
        }
        let yHDR = (pow(rhoH, yp) - 1) / (rhoH - 1)
        return pow(min(max(yHDR, 0), 1), 2.4) * hdrPeak
    }

    /// ST 2094-40 Bézier curve with knee point.
    package static func hdr10Plus(nits: Double, curve c: HDR10PlusCurve) -> Double {
        let x = min(max(nits / Double(c.sourceMaxLuminance), 0), 1)
        let kx = Double(c.kneePointX), ky = Double(c.kneePointY)
        let y: Double
        if x <= kx || kx >= 1 {
            y = kx > 0 ? ky / kx * x : x
        } else {
            let t = (x - kx) / (1 - kx)
            let p = [0.0] + c.anchors.map(Double.init) + [1.0]
            let n = p.count - 1
            var b = 0.0
            for k in 0...n {
                b += binomial(n, k) * pow(t, Double(k)) * pow(1 - t, Double(n - k)) * p[k]
            }
            y = ky + (1 - ky) * b
        }
        return y * Double(c.targetDisplayLuminance)
    }

    package static func binomial(_ n: Int, _ k: Int) -> Double {
        var r = 1.0
        for i in 0..<k { r = r * Double(n - i) / Double(i + 1) }
        return r
    }
}
