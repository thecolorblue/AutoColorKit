import Foundation
import simd

/// Oklab conversion (A.5) with signed cube roots.
package enum Oklab {
    package static let m1 = Mat3(rowMajor: [
        [0.8189330101, 0.3618667424, -0.1288597137],
        [0.0329845436, 0.9293118715, 0.0361456387],
        [0.0482003018, 0.2643662691, 0.6338517070],
    ])
    package static let m2 = Mat3(rowMajor: [
        [0.2104542553, 0.7936177850, -0.0040720468],
        [1.9779984951, -2.4285922050, 0.4505937099],
        [0.0259040371, 0.7827717662, -0.8086757660],
    ])
    package static let m1Inv = m1.inverse
    package static let m2Inv = m2.inverse
    package static let dwgToLMS = m1 * ColorMatrices.rgbToXYZ(.dwg)
    package static let lmsToDWG = ColorMatrices.xyzToRGB(.dwg) * m1Inv

    package static func fromXYZ(_ xyz: Vec3) -> Vec3 {
        let lms = m1 * xyz
        let c = Vec3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
        return m2 * c
    }

    package static func toXYZ(_ lab: Vec3) -> Vec3 {
        let c = m2Inv * lab
        return m1Inv * (c * c * c)
    }

    /// Scene Oklab from linear DWG (diffuse white = 1).
    package static func fromDWG(_ rgb: Vec3) -> Vec3 {
        let lms = dwgToLMS * rgb
        return m2 * Vec3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
    }

    package static func toDWG(_ lab: Vec3) -> Vec3 {
        let c = m2Inv * lab
        return lmsToDWG * (c * c * c)
    }
}
