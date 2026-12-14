import Foundation
import simd

/// Creative "cinematic" look builder. Emits a canonical DWG/DI → DWG/DI `Look` made of the stateless creative
/// operations `.filmFade`, `.hueShaping` and `.splitTone` (blended by `strength`), and bakes it to a
/// `.postPrimaryLook` LUT applied after the automatic primary correction (A.4 step 9). This is a library addition
/// beyond the PLAN's automatic-correction scope; it uses only the plan's look-LUT contract.
public struct CinematicLook: Sendable, Codable, Hashable {
    /// Overall blend toward the look, `[0,1]`.
    public var strength: Float
    /// Filmic S-curve contrast, matte toe and highlight rolloff.
    public var filmFade: FilmFade
    /// Chroma shaping, split toning and global cast (Oklab).
    public var colorTone: SplitTone
    /// Oklab hue bands.
    public var hueBands: [HueBand]

    public static let maxTint = 0.1

    public init(strength: Float = 1, filmFade: FilmFade, colorTone: SplitTone, hueBands: [HueBand]) {
        self.strength = strength
        self.filmFade = filmFade
        self.colorTone = colorTone
        self.hueBands = hueBands
    }

    /// Backwards-compatible initializer (v1.0 field set).
    public init(strength: Float = 1.0, contrast: Float = 1.18, fade: Float = 0.035, splitTone: Float = 0.75,
                saturation: Float = 0.92, hueShaping: Float = 0.6,
                shadowTint: SIMD2<Double> = SIMD2(-0.022, -0.016), highlightTint: SIMD2<Double> = SIMD2(0.012, 0.026),
                globalTint: SIMD2<Double> = .zero, globalSaturation: Float = 1) {
        self.strength = strength
        filmFade = FilmFade(amount: fade, toeWidth: 0.32, highlightRolloff: 0, contrast: contrast)
        colorTone = SplitTone(amount: splitTone, shadowTint: SIMD2<Float>(shadowTint), highlightTint: SIMD2<Float>(highlightTint),
                              globalTint: SIMD2<Float>(globalTint), globalSaturation: globalSaturation, saturatedScale: saturation)
        hueBands = Self.standardBands(hueShaping)
    }

    /// v1.0 hue shaping as bands: blue/cyan pulled toward teal, greens toward a desaturated olive.
    public static func standardBands(_ amount: Float) -> [HueBand] {
        [HueBand(centerDegrees: 240, widthDegrees: 50, hueShiftDegrees: -17.5 * amount),
         HueBand(centerDegrees: 150, widthDegrees: 35, hueShiftDegrees: -18 * amount, saturationScale: 1 - 0.25 * amount)]
    }

    // MARK: Legacy accessors

    public var contrast: Float {
        get { filmFade.contrast }
        set { filmFade.contrast = newValue }
    }
    public var fade: Float {
        get { filmFade.amount }
        set { filmFade.amount = newValue }
    }
    public var splitTone: Float {
        get { colorTone.amount }
        set { colorTone.amount = newValue }
    }
    public var saturation: Float {
        get { colorTone.saturatedScale }
        set { colorTone.saturatedScale = newValue }
    }
    public var globalSaturation: Float {
        get { colorTone.globalSaturation }
        set { colorTone.globalSaturation = newValue }
    }
    public var shadowTint: SIMD2<Double> {
        get { SIMD2<Double>(colorTone.shadowTint) }
        set { colorTone.shadowTint = SIMD2<Float>(newValue) }
    }
    public var highlightTint: SIMD2<Double> {
        get { SIMD2<Double>(colorTone.highlightTint) }
        set { colorTone.highlightTint = SIMD2<Float>(newValue) }
    }
    public var globalTint: SIMD2<Double> {
        get { SIMD2<Double>(colorTone.globalTint) }
        set { colorTone.globalTint = SIMD2<Float>(newValue) }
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
        let tints = [shadowTint, highlightTint, globalTint, SIMD2<Double>(colorTone.midtoneTint)]
        guard strength.isFinite, (0...1).contains(strength), (0.5...2).contains(contrast), (0...0.2).contains(fade),
              (0...1).contains(splitTone), (0...2).contains(saturation), (0...2).contains(globalSaturation),
              tints.allSatisfy({ $0.x.isFinite && $0.y.isFinite && simd_length($0) <= Self.maxTint }) else {
            throw AutoColorError.invalidConfiguration("cinematic look parameters out of range")
        }
        do {
            for op in operations { try op.validate() }
        } catch {
            throw AutoColorError.invalidConfiguration("cinematic look parameters out of range: \(error.localizedDescription)")
        }
    }

    /// The creative operations at full strength.
    public var operations: [ColorOperation] {
        [.filmFade(filmFade), .hueShaping(hueBands), .splitTone(colorTone)]
    }

    /// Canonical DWG/DI → DWG/DI look (`.blend` with the identity when `strength < 1`).
    public func toLook() -> Look {
        let ops: [ColorOperation] = strength >= 1 ? operations : [.blend(Blend(a: [], b: operations, amount: strength))]
        return Look(name: "CinematicLook", inputSpace: .dwgDI, outputSpace: .dwgDI, operations: ops)
    }

    /// Tone curve on DI luminance (S-curve, matte toe, rolloff).
    package func toneDI(_ y: Double) -> Double { LookMath.filmTone(y, filmFade) }

    /// Applies the look to one DI value (linear DWG encoded in DI) through the canonical `Look`.
    public func apply(di v: SIMD3<Double>) -> SIMD3<Double> { toLook().evaluateDouble(v) }

    /// Generates the look LUT and its descriptor (DWG/DI, `.postPrimaryLook`, `.clampWithDiagnostic`).
    public func makeLUT(size: Int = 33, id: UUID = UUID()) throws -> LoadedLUT {
        try validate()
        return try Self.bake(toLook(), size: size, id: id)
    }

    /// The baked look as `.cube` text.
    public func exportCubeString(size: Int = 33, id: UUID = UUID()) throws -> String {
        CubeFile.write(try makeLUT(size: size, id: id).lut)
    }

    /// Bakes several looks applied in order into one post-primary LUT.
    public static func compose(_ looks: [CinematicLook], size: Int = 33, id: UUID = UUID()) throws -> LoadedLUT {
        for l in looks { try l.validate() }
        let chain = Look(name: "CinematicLook.compose", inputSpace: .dwgDI, outputSpace: .dwgDI,
                         operations: looks.flatMap { $0.toLook().operations })
        return try bake(chain, size: size, id: id)
    }

    /// Bakes a primary grade followed by a look into one DWG/DI LUT (input: ungraded DI).
    public static func fromGrade(_ grade: GradeParameters, look: CinematicLook, size: Int = 33, id: UUID = UUID()) throws -> LoadedLUT {
        try grade.validate()
        try look.validate()
        let chain = Look(name: "CinematicLook.fromGrade", inputSpace: .dwgDI, outputSpace: .dwgDI,
                         operations: [.primaryGrade(grade)] + look.toLook().operations)
        return try bake(chain, size: size, id: id)
    }

    static func bake(_ look: Look, size: Int, id: UUID) throws -> LoadedLUT {
        let chain = look.prepared
        let lut = try LUT3D.generate(size: size, title: "AutoColorKit \(id.uuidString.lowercased())") { chain.apply($0) }
        let desc = LUTDescriptor(id: id, size: size, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero,
                                 domainMax: .one, shaper: .none, placement: .postPrimaryLook,
                                 outOfDomainBehavior: .clampWithDiagnostic, intensity: 1)
        return try LoadedLUT(descriptor: desc, lut: lut)
    }
}
