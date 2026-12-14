import Foundation
import simd

/// Gamut primaries (Appendix B.2).
public enum ColorPrimaries: String, Sendable, Codable, Hashable, CaseIterable {
    case rec709, displayP3, rec2020, dwg, acesCG, sGamut3, sGamut3Cine, arriWideGamut3, canonCinemaGamut
    /// ACES AP0 (ACES2065-1 primaries, ACES white ≈ D60).
    case acesAP0
    /// DCI-P3 with the DCI white point (0.314, 0.351).
    case dciP3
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
        case .acesAP0, .dciP3: return npm(Chromaticities.of(p))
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
        case .acesAP0, .dciP3: return npm(Chromaticities.of(p)).inverse
        }
    }

    package static func isD60(_ p: ColorPrimaries) -> Bool { p == .acesCG || p == .acesAP0 }

    /// CAT from the primaries' native white to D65 (published Bradford D60→D65 for ACES, computed Bradford otherwise).
    package static func catToD65(_ p: ColorPrimaries) -> Mat3 {
        if isD60(p) { return catD60toD65 }
        if p == .dciP3 { return adaptation(from: Chromaticities.of(p).whiteXYZ, to: d65XYZ, method: .bradford) }
        return .identity3
    }

    /// `M_XYZ_to_DWG * M_CAT * M_src_to_XYZ` (A.1).
    package static func toDWG(_ p: ColorPrimaries) -> Mat3 {
        if p == .dwg { return .identity3 }
        return xyzToRGB(.dwg) * catToD65(p) * rgbToXYZ(p)
    }

    /// Inverse path linear DWG → primaries (including inverse CAT for non-D65 whites).
    package static func fromDWG(_ p: ColorPrimaries) -> Mat3 {
        if p == .dwg { return .identity3 }
        return xyzToRGB(p) * catToD65(p).inverse * rgbToXYZ(.dwg)
    }

    // MARK: Chromaticity-derived matrices and chromatic adaptation (L1)

    /// Normalized primary matrix (RGB → XYZ, Y of white = 1) from chromaticities, in Double.
    package static func npm(_ c: Chromaticities) -> Mat3 {
        func xyz(_ x: Double, _ y: Double) -> Vec3 { Vec3(x / y, 1, (1 - x - y) / y) }
        let p = Mat3(columns: (xyz(c.redX, c.redY), xyz(c.greenX, c.greenY), xyz(c.blueX, c.blueY)))
        let s = p.inverse * c.whiteXYZ
        return Mat3(columns: (p.columns.0 * s.x, p.columns.1 * s.y, p.columns.2 * s.z))
    }

    package static let cat02 = Mat3(rowMajor: [
        [0.7328, 0.4296, -0.1624],
        [-0.7036, 1.6975, 0.0061],
        [0.0030, 0.0136, 0.9834],
    ])
    package static let vonKries = Mat3(rowMajor: [
        [0.40024, 0.70760, -0.08081],
        [-0.22630, 1.16532, 0.04570],
        [0.0, 0.0, 0.91822],
    ])

    /// Von Kries-style adaptation matrix (XYZ → XYZ) between two white points.
    package static func adaptation(from src: Vec3, to dst: Vec3, method: ChromaticAdaptation) -> Mat3 {
        let cone: Mat3
        switch method {
        case .none: return .identity3
        case .bradford: cone = bradford
        case .cat02: cone = cat02
        case .vonKries: cone = vonKries
        }
        if simd_length(src - dst) < 1e-12 { return .identity3 }
        let s = cone * src, d = cone * dst
        return cone.inverse * Mat3.diagonal(d / s) * cone
    }

    /// RGB → XYZ for any primaries.
    package static func rgbToXYZ(of p: Primaries) -> Mat3 {
        switch p {
        case .named(let n): return rgbToXYZ(n)
        case .custom(let c): return npm(c)
        }
    }

    package static func whiteXYZ(_ p: Primaries) -> Vec3 {
        switch p {
        case .named(let n):
            if isD60(n) { return d60XYZ }
            if n == .dciP3 { return Chromaticities.of(n).whiteXYZ }
            return d65XYZ
        case .custom(let c): return c.whiteXYZ
        }
    }

    /// Linear RGB conversion matrix between primaries. Named pairs with Bradford adaptation go through the
    /// published A.1 DWG hub matrices, so they match the pipeline exactly.
    package static func conversion(from a: Primaries, to b: Primaries, adaptation method: ChromaticAdaptation) -> Mat3 {
        if a == b { return .identity3 }
        if case .named(let na) = a, case .named(let nb) = b, method == .bradford {
            return fromDWG(nb) * toDWG(na)
        }
        let cat = adaptation(from: whiteXYZ(a), to: whiteXYZ(b), method: method)
        return rgbToXYZ(of: b).inverse * cat * rgbToXYZ(of: a)
    }

    /// Middle row of the RGB→XYZ matrix: luminance weights.
    package static func yWeights(_ p: ColorPrimaries) -> Vec3 {
        let m = rgbToXYZ(p).transpose
        return m.columns.1
    }
}

/// Chromatic adaptation transform used when white points differ.
public enum ChromaticAdaptation: String, Sendable, Codable, Hashable, CaseIterable {
    case bradford, cat02, vonKries, none
}

/// CIE xy chromaticities of three primaries and a white point.
public struct Chromaticities: Sendable, Codable, Hashable {
    public var redX: Double, redY: Double
    public var greenX: Double, greenY: Double
    public var blueX: Double, blueY: Double
    public var whiteX: Double, whiteY: Double

    public init(redX: Double, redY: Double, greenX: Double, greenY: Double, blueX: Double, blueY: Double,
                whiteX: Double, whiteY: Double) {
        self.redX = redX
        self.redY = redY
        self.greenX = greenX
        self.greenY = greenY
        self.blueX = blueX
        self.blueY = blueY
        self.whiteX = whiteX
        self.whiteY = whiteY
    }

    package var whiteXYZ: Vec3 { Vec3(whiteX / whiteY, 1, (1 - whiteX - whiteY) / whiteY) }

    public var isValid: Bool {
        let v = [redX, redY, greenX, greenY, blueX, blueY, whiteX, whiteY]
        guard v.allSatisfy(\.isFinite), redY != 0, greenY != 0, blueY != 0, whiteY > 0 else { return false }
        return abs(ColorMatrices.npm(self).determinant) > 1e-9
    }

    /// Published chromaticities for primaries that are not tabulated as matrices in A.1.
    package static func of(_ p: ColorPrimaries) -> Chromaticities {
        switch p {
        case .acesAP0: return Chromaticities(redX: 0.7347, redY: 0.2653, greenX: 0.0, greenY: 1.0, blueX: 0.0001, blueY: -0.0770,
                                             whiteX: 0.32168, whiteY: 0.33767)
        case .dciP3: return Chromaticities(redX: 0.680, redY: 0.320, greenX: 0.265, greenY: 0.690, blueX: 0.150, blueY: 0.060,
                                           whiteX: 0.314, whiteY: 0.351)
        case .acesCG: return Chromaticities(redX: 0.713, redY: 0.293, greenX: 0.165, greenY: 0.830, blueX: 0.128, blueY: 0.044,
                                            whiteX: 0.32168, whiteY: 0.33767)
        case .rec709: return Chromaticities(redX: 0.64, redY: 0.33, greenX: 0.30, greenY: 0.60, blueX: 0.15, blueY: 0.06,
                                            whiteX: 0.3127, whiteY: 0.3290)
        case .displayP3: return Chromaticities(redX: 0.680, redY: 0.320, greenX: 0.265, greenY: 0.690, blueX: 0.150, blueY: 0.060,
                                               whiteX: 0.3127, whiteY: 0.3290)
        case .rec2020: return Chromaticities(redX: 0.708, redY: 0.292, greenX: 0.170, greenY: 0.797, blueX: 0.131, blueY: 0.046,
                                             whiteX: 0.3127, whiteY: 0.3290)
        case .dwg: return Chromaticities(redX: 0.8000, redY: 0.3130, greenX: 0.1682, greenY: 0.9877, blueX: 0.0790, blueY: -0.1155,
                                         whiteX: 0.3127, whiteY: 0.3290)
        case .sGamut3: return Chromaticities(redX: 0.730, redY: 0.280, greenX: 0.140, greenY: 0.855, blueX: 0.100, blueY: -0.050,
                                             whiteX: 0.3127, whiteY: 0.3290)
        case .sGamut3Cine: return Chromaticities(redX: 0.766, redY: 0.275, greenX: 0.225, greenY: 0.800, blueX: 0.089, blueY: -0.087,
                                                 whiteX: 0.3127, whiteY: 0.3290)
        case .arriWideGamut3: return Chromaticities(redX: 0.6840, redY: 0.3130, greenX: 0.2210, greenY: 0.8480, blueX: 0.0861, blueY: -0.1020,
                                                    whiteX: 0.3127, whiteY: 0.3290)
        case .canonCinemaGamut: return Chromaticities(redX: 0.740, redY: 0.270, greenX: 0.170, greenY: 1.140, blueX: 0.080, blueY: -0.100,
                                                      whiteX: 0.3127, whiteY: 0.3290)
        }
    }
}

/// Gamut primaries for the Look layer: a named pipeline gamut or arbitrary chromaticities.
public enum Primaries: Sendable, Hashable, Codable {
    case named(ColorPrimaries)
    case custom(Chromaticities)

    public static let rec709 = Primaries.named(.rec709)
    public static let displayP3 = Primaries.named(.displayP3)
    public static let rec2020 = Primaries.named(.rec2020)
    public static let dwg = Primaries.named(.dwg)
    public static let acesAP1 = Primaries.named(.acesCG)
    public static let acesAP0 = Primaries.named(.acesAP0)
    public static let dciP3 = Primaries.named(.dciP3)

    /// Luminance (Y) weights of these primaries.
    public var luminanceWeights: SIMD3<Double> {
        let m = ColorMatrices.rgbToXYZ(of: self).transpose
        return m.columns.1
    }

    private enum CodingKeys: String, CodingKey, CaseIterable { case name, chromaticities }

    public init(from decoder: Decoder) throws {
        try StrictKeys.check(decoder, allowed: CodingKeys.self)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let n = try c.decodeIfPresent(ColorPrimaries.self, forKey: .name) {
            self = .named(n)
        } else if let ch = try c.decodeIfPresent(Chromaticities.self, forKey: .chromaticities) {
            guard ch.isValid else { throw AutoColorError.invalidConfiguration("degenerate chromaticities") }
            self = .custom(ch)
        } else {
            throw AutoColorError.invalidConfiguration("primaries need a name or chromaticities")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .named(let n):
            try c.encode(n, forKey: .name)
            try c.encodeNil(forKey: .chromaticities)
        case .custom(let ch):
            try c.encodeNil(forKey: .name)
            try c.encode(ch, forKey: .chromaticities)
        }
    }
}
