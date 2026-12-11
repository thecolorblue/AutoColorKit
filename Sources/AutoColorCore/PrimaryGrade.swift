import Foundation
import simd

/// Precomputed A.4 primary grade for one parameter set. CPU Double reference implementation.
package struct PrimaryGrade: Sendable {
    package let parameters: GradeParameters
    /// `colorMatrix * M_wb * exp2(exposure)` — steps 1–3 combined (all linear, order preserved).
    package let linearMatrix: Mat3
    package let pivot, contrast: Double
    package let lift, gammaPower, gain: Vec3
    package let shadows, highlights, saturation, vibrance: Double

    package init(_ p: GradeParameters) {
        parameters = p
        let wb = WhiteBalance.matrix(temperature: Double(p.temperature), tint: Double(p.tint))
        let cm = p.colorMatrix.count == 9 ? Mat3(rowMajor: [
            [Double(p.colorMatrix[0]), Double(p.colorMatrix[1]), Double(p.colorMatrix[2])],
            [Double(p.colorMatrix[3]), Double(p.colorMatrix[4]), Double(p.colorMatrix[5])],
            [Double(p.colorMatrix[6]), Double(p.colorMatrix[7]), Double(p.colorMatrix[8])],
        ]) : .identity3
        linearMatrix = cm * wb * exp2(Double(p.exposure))
        pivot = Double(p.pivot)
        contrast = Double(p.contrast)
        lift = Vec3(repeating: Double(p.liftMaster)) + Vec3(p.liftRGB)
        let g = Vec3(repeating: Double(p.gammaMaster)) + Vec3(p.gammaRGB)
        gammaPower = Vec3(exp2(-g.x * 1.5), exp2(-g.y * 1.5), exp2(-g.z * 1.5))
        gain = Double(p.gainMaster) * Vec3(p.gainRGB)
        shadows = Double(p.shadows)
        highlights = Double(p.highlights)
        saturation = Double(p.saturation)
        vibrance = Double(p.vibrance)
    }

    /// Steps 1–8: linear DWG → graded DI `v` (before LUTs).
    package func applyToDI(_ rgb: Vec3) -> Vec3 {
        let lin = linearMatrix * rgb
        var v = Vec3(Transfer.encodeDI(lin.x), Transfer.encodeDI(lin.y), Transfer.encodeDI(lin.z))
        // 5. Contrast & pivot.
        v = pivot + (v - pivot) * contrast
        // 6. Lift / gamma / gain.
        v = v * gain + lift * (1.0 - v)
        v = Vec3(ScalarMath.signedPow(v.x, gammaPower.x), ScalarMath.signedPow(v.y, gammaPower.y), ScalarMath.signedPow(v.z, gammaPower.z))
        // 7. Shadows & highlights.
        let yc = min(max((ColorMatrices.dwgY * v).sum(), 0), 1)
        let ws = 1.0 - ScalarMath.smoothstep(0.05, 0.45, yc)
        let wh = ScalarMath.smoothstep(0.50, 0.90, yc)
        v += Vec3(repeating: shadows * 0.12 * ws + highlights * 0.12 * wh)
        // 8. Saturation & vibrance.
        let y = (ColorMatrices.dwgY * v).sum()
        let c = v - Vec3(repeating: y)
        let sEst = min(max(simd_length(c) / 0.35, 0), 1)
        let satMult = max(0.0, saturation + vibrance * 0.5 * (1.0 - sEst))
        return Vec3(repeating: y) + c * satMult
    }

    package static func decodeDI(_ v: Vec3) -> Vec3 {
        Vec3(Transfer.decodeDI(v.x), Transfer.decodeDI(v.y), Transfer.decodeDI(v.z))
    }

    package static func encodeDI(_ v: Vec3) -> Vec3 {
        Vec3(Transfer.encodeDI(v.x), Transfer.encodeDI(v.y), Transfer.encodeDI(v.z))
    }

    /// `Y_DI = encodeDI(dot(DWG_Y, rgb))` (G.5).
    package static func lumaDI(_ rgb: Vec3) -> Double {
        Transfer.encodeDI((ColorMatrices.dwgY * rgb).sum())
    }
}
