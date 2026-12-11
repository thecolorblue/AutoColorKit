import Foundation
import simd

/// Creative "cinematic" look generator. Produces a DWG/DI → DWG/DI `.postPrimaryLook` LUT that is
/// applied after the automatic primary correction (A.4 step 9). This is a library addition beyond the
/// PLAN's automatic-correction scope; it uses only the plan's look-LUT contract.
public struct CinematicLook: Sendable, Codable, Hashable {
    /// Overall blend toward the look, `[0,1]`.
    public var strength: Float
    /// Filmic S-curve contrast around DI middle grey (1 = none).
    public var contrast: Float
    /// Matte black lift in DI units (0 = none).
    public var fade: Float
    /// Split-tone amount, `[0,1]`, scaling `shadowTint` and `highlightTint`.
    public var splitTone: Float
    /// Chroma multiplier applied only to already-saturated colors.
    public var saturation: Float
    /// Pulls blue/cyan hues toward teal and greens toward a desaturated olive, `[0,1]`.
    public var hueShaping: Float
    /// Oklab (a, b) offset added to shadows at full split tone.
    public var shadowTint: SIMD2<Double>
    /// Oklab (a, b) offset added to highlights at full split tone.
    public var highlightTint: SIMD2<Double>
    /// Oklab (a, b) offset added everywhere (overall warm/cool cast), scaled toward black.
    public var globalTint: SIMD2<Double>
    /// Chroma multiplier applied to every color before the tints, `[0,2]` (1 = unchanged).
    public var globalSaturation: Float

    public static let maxTint = 0.1

    public init(strength: Float = 1.0, contrast: Float = 1.18, fade: Float = 0.035, splitTone: Float = 0.75,
                saturation: Float = 0.92, hueShaping: Float = 0.6,
                shadowTint: SIMD2<Double> = SIMD2(-0.022, -0.016), highlightTint: SIMD2<Double> = SIMD2(0.012, 0.026),
                globalTint: SIMD2<Double> = .zero, globalSaturation: Float = 1) {
        self.strength = strength
        self.contrast = contrast
        self.fade = fade
        self.splitTone = splitTone
        self.saturation = saturation
        self.hueShaping = hueShaping
        self.shadowTint = shadowTint
        self.highlightTint = highlightTint
        self.globalTint = globalTint
        self.globalSaturation = globalSaturation
    }

    /// Teal-and-orange blockbuster look: teal shadows, orange highlights, punchy contrast.
    public static let tealOrange = CinematicLook()
    /// Warm, faded film-print look: lower contrast, milky blacks, amber/brown shadows, golden highlights,
    /// an overall warm cast, and gently muted color.
    public static let warmFilm = CinematicLook(
        contrast: 1.08, fade: 0.06, splitTone: 1, saturation: 0.85, hueShaping: 0.45,
        shadowTint: SIMD2(0.010, 0.016), highlightTint: SIMD2(0.008, 0.030),
        globalTint: SIMD2(0.004, 0.012), globalSaturation: 0.85)
    /// Cool, heavily desaturated, contrasty thriller look with blue-steel shadows.
    public static let coolNoir = CinematicLook(
        contrast: 1.30, fade: 0.015, splitTone: 1, saturation: 0.8, hueShaping: 0.6,
        shadowTint: SIMD2(-0.010, -0.028), highlightTint: SIMD2(-0.004, -0.008),
        globalTint: SIMD2(-0.004, -0.012), globalSaturation: 0.45)

    public static func preset(named name: String) -> CinematicLook? {
        switch name.lowercased() {
        case "teal-orange", "tealorange", "cinematic", "blockbuster": return .tealOrange
        case "warm-film", "warmfilm", "film": return .warmFilm
        case "cool-noir", "coolnoir", "noir": return .coolNoir
        default: return nil
        }
    }

    public func validate() throws {
        let vals = [strength, contrast, fade, splitTone, saturation, hueShaping, globalSaturation]
        let tints = [shadowTint, highlightTint, globalTint]
        guard vals.allSatisfy(\.isFinite), (0...1).contains(strength), (0.5...2).contains(contrast),
              (0...0.2).contains(fade), (0...1).contains(splitTone), (0...2).contains(saturation),
              (0...1).contains(hueShaping), (0...2).contains(globalSaturation),
              tints.allSatisfy({ $0.x.isFinite && $0.y.isFinite && simd_length($0) <= Self.maxTint }) else {
            throw AutoColorError.invalidConfiguration("cinematic look parameters out of range")
        }
    }

    private static let pivot = Transfer.diMiddleGrey

    /// Tone curve on DI luminance: S-curve around middle grey with a matte toe and soft highlight knee.
    package func toneDI(_ y: Double) -> Double {
        let c = Double(contrast)
        let p = Self.pivot
        // Smooth S: contrast in the mids, easing toward slope 1 at the extremes.
        let d = y - p
        let s = p + d * c / (1 + (c - 1) * min(abs(d) / 0.45, 1) * 0.6)
        // Matte toe: lift blacks toward `fade` with a soft shoulder.
        let f = Double(fade)
        let toe = f * (1 - ScalarMath.smoothstep(0.0, 0.32, s))
        return s + toe
    }

    /// Applies the look to one DI value (linear DWG encoded in DI).
    package func apply(di v: Vec3) -> Vec3 {
        let lin = PrimaryGrade.decodeDI(v)
        let yLin = (ColorMatrices.dwgY * lin).sum()
        guard yLin > 1e-7 else { return v }
        // 1. Tone in DI luminance, hue-preserving scale in linear.
        let yDI = Transfer.encodeDI(yLin)
        let toned = lin * (Transfer.decodeDI(toneDI(yDI)) / yLin)
        // 2. Color work in Oklab.
        var lab = Oklab.fromDWG(toned)
        let l = lab.x
        var ab = SIMD2(lab.y, lab.z)
        var chroma = simd_length(ab)
        let hue = atan2(ab.y, ab.x)
        // Hue shaping: blue/cyan (≈200–280°) → teal (≈205°); greens (≈130–170°) → olive, less saturated.
        let h = Double(hueShaping)
        if chroma > 1e-5 {
            let deg = (hue * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
            var newDeg = deg
            let blueW = bump(deg, center: 240, width: 50)
            newDeg -= blueW * h * (deg - 205) * 0.5
            let greenW = bump(deg, center: 150, width: 35)
            newDeg -= greenW * h * 18
            chroma *= 1 - greenW * h * 0.25
            let r = newDeg * .pi / 180
            ab = SIMD2(cos(r), sin(r)) * chroma
        }
        // Saturation: compress already-saturated colors, keep skin-ish mids.
        let s = Double(saturation)
        let satScale = s + (1 - s) * (1 - ScalarMath.smoothstep(0.04, 0.16, chroma))
        ab *= satScale * Double(globalSaturation)
        // Split tone (shadows / highlights, mild on mids) and an overall cast that fades out toward black.
        let st = Double(splitTone)
        let ws = 1 - ScalarMath.smoothstep(0.25, 0.62, l)
        let wh = ScalarMath.smoothstep(0.55, 0.95, l)
        ab += shadowTint * ws * st
        ab += highlightTint * wh * st
        ab += globalTint * ScalarMath.smoothstep(0.0, 0.3, l)
        lab = Vec3(l, ab.x, ab.y)
        let graded = PrimaryGrade.encodeDI(Oklab.toDWG(lab))
        return simd_mix(v, graded, Vec3(repeating: Double(strength)))
    }

    private func bump(_ deg: Double, center: Double, width: Double) -> Double {
        var d = abs(deg - center)
        if d > 180 { d = 360 - d }
        return 1 - ScalarMath.smoothstep(0, width, d)
    }

    /// Generates the look LUT and its descriptor (DWG/DI, `.postPrimaryLook`, `.clampWithDiagnostic`).
    public func makeLUT(size: Int = 33, id: UUID = UUID()) throws -> LoadedLUT {
        try validate()
        let lut = try LUT3D.generate(size: size, title: "AutoColorKit \(id.uuidString.lowercased())") { apply(di: $0) }
        let desc = LUTDescriptor(id: id, size: size, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero,
                                 domainMax: .one, shaper: .none, placement: .postPrimaryLook,
                                 outOfDomainBehavior: .clampWithDiagnostic, intensity: 1)
        return try LoadedLUT(descriptor: desc, lut: lut)
    }
}
