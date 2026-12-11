import Foundation
import simd

/// Gamut primaries (Appendix B.2).
public enum ColorPrimaries: String, Sendable, Codable, Hashable, CaseIterable {
    case rec709, displayP3, rec2020, dwg, acesCG, sGamut3, sGamut3Cine, arriWideGamut3, canonCinemaGamut
}

/// Published matrices from Appendix A.1 (row-major, Double).
package enum ColorMatrices {
    package static let d65XYZ = Vec3(0.95045593, 1.0, 1.08905775)
    package static let d60XYZ = Vec3(0.95264607, 1.0, 1.00882518)

    package static let bradford = Mat3(rowMajor: [
        [0.8951000, 0.2664000, -0.1614000],
        [-0.7502000, 1.7135000, 0.0367000],
        [0.0389000, -0.0685000, 1.0296000],
    ])
    package static let bradfordInverse = bradford.inverse

    package static let catD60toD65 = Mat3(rowMajor: [
        [0.98722401, -0.00611323, 0.01595329],
        [-0.00759837, 1.00186148, 0.00533004],
        [0.00307258, -0.00509596, 1.08168060],
    ])

    package static let dwgY = Vec3(0.27411851, 0.87363190, -0.14775041)
    package static let rec2020Y = Vec3(0.26270021, 0.67799807, 0.05930172)

    package static func rgbToXYZ(_ p: ColorPrimaries) -> Mat3 {
        switch p {
        case .dwg: return Mat3(rowMajor: [[0.70062239, 0.14877482, 0.10105872], [0.27411851, 0.87363190, -0.14775041], [-0.09896291, -0.13789533, 1.32591599]])
        case .rec709: return Mat3(rowMajor: [[0.41239080, 0.35758434, 0.18048079], [0.21263901, 0.71516868, 0.07219232], [0.01933082, 0.11919478, 0.95053215]])
        case .displayP3: return Mat3(rowMajor: [[0.48657095, 0.26566769, 0.19821729], [0.22897456, 0.69173852, 0.07928691], [0.00000000, 0.04511338, 1.04394437]])
        case .rec2020: return Mat3(rowMajor: [[0.63695805, 0.14461690, 0.16888098], [0.26270021, 0.67799807, 0.05930172], [0.00000000, 0.02807269, 1.06098506]])
        case .acesCG: return Mat3(rowMajor: [[0.66245418, 0.13400421, 0.15618769], [0.27222872, 0.67408177, 0.05368952], [-0.00557465, 0.00406073, 1.01033910]])
        case .sGamut3: return Mat3(rowMajor: [[0.70648271, 0.12880105, 0.11517216], [0.27097967, 0.78660641, -0.05758608], [-0.00967785, 0.00460004, 1.09413556]])
        case .sGamut3Cine: return Mat3(rowMajor: [[0.59908392, 0.24892552, 0.10244649], [0.21507582, 0.88506850, -0.10014432], [-0.03206585, -0.02765839, 1.14878199]])
        case .arriWideGamut3: return Mat3(rowMajor: [[0.63800762, 0.21470386, 0.09774445], [0.29195378, 0.82384104, -0.11579482], [0.00279828, -0.06703424, 1.15329371]])
        case .canonCinemaGamut: return Mat3(rowMajor: [[0.71604965, 0.12968348, 0.10472280], [0.26126136, 0.86964215, -0.13090350], [-0.00967635, -0.23648164, 1.33521573]])
        }
    }

    package static func xyzToRGB(_ p: ColorPrimaries) -> Mat3 {
        switch p {
        case .dwg: return Mat3(rowMajor: [[1.51667204, -0.28147805, -0.14696363], [-0.46491710, 1.25142378, 0.17488461], [0.06484905, 0.10913934, 0.76141462]])
        case .rec709: return Mat3(rowMajor: [[3.24096994, -1.53738318, -0.49861076], [-0.96924364, 1.87596750, 0.04155506], [0.05563008, -0.20397696, 1.05697151]])
        case .displayP3: return Mat3(rowMajor: [[2.49349691, -0.93138362, -0.40271078], [-0.82948897, 1.76266406, 0.02362469], [0.03584583, -0.07617239, 0.95688452]])
        case .rec2020: return Mat3(rowMajor: [[1.71665119, -0.35567078, -0.25336628], [-0.66668435, 1.61648124, 0.01576855], [0.01763986, -0.04277061, 0.94210312]])
        case .acesCG: return Mat3(rowMajor: [[1.64102338, -0.32480329, -0.23642470], [-0.66366286, 1.61533159, 0.01675635], [0.01172189, -0.00828444, 0.98839486]])
        case .sGamut3: return Mat3(rowMajor: [[1.50739990, -0.24582214, -0.17161168], [-0.51815173, 1.35539124, 0.12587867], [0.01551170, -0.00787277, 0.91191637]])
        case .sGamut3Cine: return Mat3(rowMajor: [[1.84677897, -0.52598612, -0.21054521], [-0.44415326, 1.25944290, 0.14939997], [0.04085542, 0.01564089, 0.86820725]])
        case .arriWideGamut3: return Mat3(rowMajor: [[1.78906555, -0.48253386, -0.20007579], [-0.63984866, 1.39639996, 0.19443229], [-0.04153155, 0.08233537, 0.87886848]])
        case .canonCinemaGamut: return Mat3(rowMajor: [[1.48981827, -0.26089590, -0.14242652], [-0.45816657, 1.26162778, 0.15962363], [-0.07034967, 0.22155767, 0.77618160]])
        }
    }

    package static func isD60(_ p: ColorPrimaries) -> Bool { p == .acesCG }

    /// `M_XYZ_to_DWG * M_CAT * M_src_to_XYZ` (A.1).
    package static func toDWG(_ p: ColorPrimaries) -> Mat3 {
        if p == .dwg { return .identity3 }
        let cat = isD60(p) ? catD60toD65 : .identity3
        return xyzToRGB(.dwg) * cat * rgbToXYZ(p)
    }

    /// Inverse path linear DWG → primaries (including inverse CAT for ACEScg).
    package static func fromDWG(_ p: ColorPrimaries) -> Mat3 {
        if p == .dwg { return .identity3 }
        let cat = isD60(p) ? catD60toD65.inverse : .identity3
        return xyzToRGB(p) * cat * rgbToXYZ(.dwg)
    }

    /// Middle row of the RGB→XYZ matrix: luminance weights.
    package static func yWeights(_ p: ColorPrimaries) -> Vec3 {
        let m = rgbToXYZ(p).transpose
        return m.columns.1
    }
}
