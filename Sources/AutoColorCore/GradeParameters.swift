import Foundation

/// Non-destructive primary grade (A.4 / B.2).
public struct GradeParameters: Sendable, Codable, Hashable {
    public var exposure: Float
    public var temperature: Float
    public var tint: Float
    public var contrast: Float
    public var pivot: Float
    public var liftMaster: Float
    public var liftRGB: SIMD3<Float>
    public var gammaMaster: Float
    public var gammaRGB: SIMD3<Float>
    public var gainMaster: Float
    public var gainRGB: SIMD3<Float>
    public var shadows: Float
    public var highlights: Float
    public var saturation: Float
    public var vibrance: Float
    public var colorMatrix: [Float]
    public var userLUTIntensity: Float

    public init(exposure: Float, temperature: Float, tint: Float, contrast: Float, pivot: Float,
                liftMaster: Float, liftRGB: SIMD3<Float>, gammaMaster: Float, gammaRGB: SIMD3<Float>,
                gainMaster: Float, gainRGB: SIMD3<Float>, shadows: Float, highlights: Float,
                saturation: Float, vibrance: Float, colorMatrix: [Float], userLUTIntensity: Float) {
        self.exposure = exposure
        self.temperature = temperature
        self.tint = tint
        self.contrast = contrast
        self.pivot = pivot
        self.liftMaster = liftMaster
        self.liftRGB = liftRGB
        self.gammaMaster = gammaMaster
        self.gammaRGB = gammaRGB
        self.gainMaster = gainMaster
        self.gainRGB = gainRGB
        self.shadows = shadows
        self.highlights = highlights
        self.saturation = saturation
        self.vibrance = vibrance
        self.colorMatrix = colorMatrix
        self.userLUTIntensity = userLUTIntensity
    }

    public static let identityMatrix: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

    public static let identity = GradeParameters(
        exposure: 0, temperature: 0, tint: 0, contrast: 1, pivot: 0.33604327,
        liftMaster: 0, liftRGB: .zero, gammaMaster: 0, gammaRGB: .zero,
        gainMaster: 1, gainRGB: SIMD3(repeating: 1), shadows: 0, highlights: 0,
        saturation: 1, vibrance: 0, colorMatrix: identityMatrix, userLUTIntensity: 1)

    /// A.4 bounds.
    package enum Bounds {
        static let exposure: ClosedRange<Float> = -4...4
        static let unit: ClosedRange<Float> = -1...1
        static let contrast: ClosedRange<Float> = 0.5...1.8
        static let pivot: ClosedRange<Float> = 0.15...0.55
        static let lift: ClosedRange<Float> = -0.25...0.25
        static let gamma: ClosedRange<Float> = -0.35...0.35
        static let gain: ClosedRange<Float> = 0.5...1.8
        static let saturation: ClosedRange<Float> = 0...2
        static let lutIntensity: ClosedRange<Float> = 0...1
    }

    package var allFinite: Bool {
        let scalars = [exposure, temperature, tint, contrast, pivot, liftMaster, gammaMaster, gainMaster,
                       shadows, highlights, saturation, vibrance, userLUTIntensity]
        let vecs = [liftRGB, gammaRGB, gainRGB]
        return scalars.allSatisfy(\.isFinite) && vecs.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
            && colorMatrix.count == 9 && colorMatrix.allSatisfy(\.isFinite)
    }

    /// Returns a copy with every field clamped to its A.4 bounds. Precondition: finite values.
    public func clamped() -> GradeParameters {
        precondition(allFinite, "clamped() requires finite values")
        func c(_ x: Float, _ r: ClosedRange<Float>) -> Float { min(max(x, r.lowerBound), r.upperBound) }
        func cv(_ v: SIMD3<Float>, _ r: ClosedRange<Float>) -> SIMD3<Float> { SIMD3(c(v.x, r), c(v.y, r), c(v.z, r)) }
        return GradeParameters(
            exposure: c(exposure, Bounds.exposure), temperature: c(temperature, Bounds.unit), tint: c(tint, Bounds.unit),
            contrast: c(contrast, Bounds.contrast), pivot: c(pivot, Bounds.pivot),
            liftMaster: c(liftMaster, Bounds.lift), liftRGB: cv(liftRGB, Bounds.lift),
            gammaMaster: c(gammaMaster, Bounds.gamma), gammaRGB: cv(gammaRGB, Bounds.gamma),
            gainMaster: c(gainMaster, Bounds.gain), gainRGB: cv(gainRGB, Bounds.gain),
            shadows: c(shadows, Bounds.unit), highlights: c(highlights, Bounds.unit),
            saturation: c(saturation, Bounds.saturation), vibrance: c(vibrance, Bounds.unit),
            colorMatrix: colorMatrix, userLUTIntensity: c(userLUTIntensity, Bounds.lutIntensity))
    }

    /// Componentwise linear interpolation; `t` clamped to `[0,1]`.
    public func interpolated(to other: GradeParameters, t: Float) -> GradeParameters {
        precondition(allFinite && other.allFinite && t.isFinite, "interpolated requires finite values")
        let u = min(max(t, 0), 1)
        func m(_ a: Float, _ b: Float) -> Float { a + (b - a) * u }
        func mv(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> { a + (b - a) * u }
        return GradeParameters(
            exposure: m(exposure, other.exposure), temperature: m(temperature, other.temperature), tint: m(tint, other.tint),
            contrast: m(contrast, other.contrast), pivot: m(pivot, other.pivot),
            liftMaster: m(liftMaster, other.liftMaster), liftRGB: mv(liftRGB, other.liftRGB),
            gammaMaster: m(gammaMaster, other.gammaMaster), gammaRGB: mv(gammaRGB, other.gammaRGB),
            gainMaster: m(gainMaster, other.gainMaster), gainRGB: mv(gainRGB, other.gainRGB),
            shadows: m(shadows, other.shadows), highlights: m(highlights, other.highlights),
            saturation: m(saturation, other.saturation), vibrance: m(vibrance, other.vibrance),
            colorMatrix: zip(colorMatrix, other.colorMatrix).map { m($0, $1) },
            userLUTIntensity: m(userLUTIntensity, other.userLUTIntensity))
    }

    package func validate() throws {
        guard allFinite else { throw AutoColorError.invalidConfiguration("grade contains non-finite values or invalid matrix length") }
    }
}

/// The optimization subset (E.2) addressed by index: ten standard coordinates plus the optional eleventh
/// `userLUTIntensity` (step 0.10, radius 0.25, bounds 0...1, color group `c_wb`).
package enum OptimizationCoordinate: Int, CaseIterable, Sendable {
    case exposure, contrast, temperature, tint, highlights, shadows, liftMaster, gammaMaster, saturation, vibrance
    case userLUTIntensity

    /// The ten E.2 coordinates (the eleventh is opt-in).
    package static let standard: [OptimizationCoordinate] = Array(allCases.prefix(10))

    /// Coordinates used for a configuration.
    package static func active(includeUserLUTIntensity: Bool) -> [OptimizationCoordinate] {
        includeUserLUTIntensity ? allCases : standard
    }

    package var initialStep: Double { [0.25, 0.08, 0.10, 0.08, 0.12, 0.12, 0.03, 0.04, 0.10, 0.10, 0.10][rawValue] }

    /// Trust-region base radius `r_p` (E.2).
    package var trustRadius: Double { [1.0, 0.25, 0.35, 0.25, 0.35, 0.35, 0.08, 0.12, 0.30, 0.30, 0.25][rawValue] }

    package var isTonal: Bool {
        switch self {
        case .exposure, .contrast, .shadows, .highlights, .liftMaster, .gammaMaster: return true
        default: return false
        }
    }

    package var bounds: ClosedRange<Double> {
        switch self {
        case .exposure: return -4...4
        case .contrast: return 0.5...1.8
        case .temperature, .tint, .highlights, .shadows, .vibrance: return -1...1
        case .liftMaster: return -0.25...0.25
        case .gammaMaster: return -0.35...0.35
        case .saturation: return 0...2
        case .userLUTIntensity: return 0...1
        }
    }

    package func get(_ p: GradeParameters) -> Double {
        switch self {
        case .exposure: return Double(p.exposure)
        case .contrast: return Double(p.contrast)
        case .temperature: return Double(p.temperature)
        case .tint: return Double(p.tint)
        case .highlights: return Double(p.highlights)
        case .shadows: return Double(p.shadows)
        case .liftMaster: return Double(p.liftMaster)
        case .gammaMaster: return Double(p.gammaMaster)
        case .saturation: return Double(p.saturation)
        case .vibrance: return Double(p.vibrance)
        case .userLUTIntensity: return Double(p.userLUTIntensity)
        }
    }

    /// Returns a copy with this coordinate replaced (rounded to Float once, H.4).
    package func set(_ p: GradeParameters, _ value: Double) -> GradeParameters {
        var q = p
        let f = Float(value)
        switch self {
        case .exposure: q.exposure = f
        case .contrast: q.contrast = f
        case .temperature: q.temperature = f
        case .tint: q.tint = f
        case .highlights: q.highlights = f
        case .shadows: q.shadows = f
        case .liftMaster: q.liftMaster = f
        case .gammaMaster: q.gammaMaster = f
        case .saturation: q.saturation = f
        case .vibrance: q.vibrance = f
        case .userLUTIntensity: q.userLUTIntensity = f
        }
        return q
    }
}
