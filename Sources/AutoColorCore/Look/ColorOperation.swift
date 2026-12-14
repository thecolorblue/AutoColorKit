import Foundation
import simd

/// One stateless per-pixel color operation (Update Plan §3.1).
///
/// Working-space conventions (documented per case):
/// - `.whiteBalance`, `.toneMap` expect linear DWG (1.0 = reference white).
/// - `.primaryGrade`, `.filmFade`, `.splitTone`, `.hueShaping` expect DWG/DI-encoded values (A.4 / `CinematicLook`).
/// - Every other case is space-agnostic.
public indirect enum ColorOperation: Sendable, Hashable {
    // Parametric
    case cdl(CDL)
    case matrix(Matrix3x4)
    case curves(Curves)
    case exposure(stops: Float)
    case whiteBalance(WhiteBalanceOp)
    case saturation(Float)
    case contrast(ContrastOp)
    case range(RangeOp)
    case clamp(ClampOp)
    // Creative
    case filmFade(FilmFade)
    case splitTone(SplitTone)
    case hueShaping([HueBand])
    case primaryGrade(GradeParameters)
    // Color space
    case transfer(TransferCurve, TransferDirection)
    case gamut(from: Primaries, to: Primaries, adaptation: ChromaticAdaptation)
    case gamutMap(GamutMapping)
    // Sampled
    case lut1D(LUT1D)
    case lut3D(LookLUT3D)
    // Blend
    case blend(Blend)
    // Tone mapping
    case toneMap(ToneMapOperator)
    // L4
    case log(LogParameters)

    /// Stable `op` tag used by `.look.json` and the GPU op table.
    public var tag: String {
        switch self {
        case .cdl: return "cdl"
        case .matrix: return "matrix"
        case .curves: return "curves"
        case .exposure: return "exposure"
        case .whiteBalance: return "whiteBalance"
        case .saturation: return "saturation"
        case .contrast: return "contrast"
        case .range: return "range"
        case .clamp: return "clamp"
        case .filmFade: return "filmFade"
        case .splitTone: return "splitTone"
        case .hueShaping: return "hueShaping"
        case .primaryGrade: return "primaryGrade"
        case .transfer: return "transfer"
        case .gamut: return "gamut"
        case .gamutMap: return "gamutMap"
        case .lut1D: return "lut1D"
        case .lut3D: return "lut3D"
        case .blend: return "blend"
        case .toneMap: return "toneMap"
        case .log: return "log"
        }
    }

    /// Whether the operation is backed by sampled data (LUTs).
    public var isSampled: Bool {
        switch self {
        case .lut1D, .lut3D: return true
        case .blend(let b): return (b.a + b.b).contains(where: \.isSampled)
        default: return false
        }
    }

    /// True for operations that can be the identity and are removed by `simplified()`.
    public var isIdentity: Bool {
        switch self {
        case .exposure(let s): return s == 0
        case .saturation(let s): return s == 1
        case .matrix(let m): return m == .identity
        case .cdl(let c): return c == .identity
        case .contrast(let c): return c.amount == 1
        case .curves(let c): return c.isIdentity
        case .whiteBalance(let w): return w.temperature == 0 && w.tint == 0
        case .gamut(let a, let b, _): return a == b
        case .hueShaping(let bands): return bands.isEmpty
        case .toneMap(.bypass): return true
        case .blend(let b): return (b.amount == 0 && b.a.isEmpty) || (b.amount == 1 && b.b.isEmpty) || (b.a.isEmpty && b.b.isEmpty)
        case .transfer(let t, _): return t.isLinear
        case .primaryGrade(let g): return g == .identity
        case .filmFade(let f): return f.amount == 0 && f.contrast == 1 && f.highlightRolloff == 0
        case .splitTone(let s): return s.isIdentity
        default: return false
        }
    }
}

// MARK: - Parametric payloads

/// ASC CDL (v1.2): `out = (in * slope + offset) ^ power`, then saturation with Rec.709 luma weights.
public struct CDL: Sendable, Hashable, Codable {
    public enum Style: String, Sendable, Hashable, Codable {
        /// ASC v1.2 / CLF `Fwd`: clamps to `[0,1]` after the SOP and after saturation.
        case clamping
        /// CLF `FwdNoClamp`: negative values bypass the power, no clamp.
        case noClamp
    }

    public var slope: SIMD3<Float>
    public var offset: SIMD3<Float>
    public var power: SIMD3<Float>
    public var saturation: Float
    public var style: Style

    public init(slope: SIMD3<Float> = .one, offset: SIMD3<Float> = .zero, power: SIMD3<Float> = .one, saturation: Float = 1,
                style: Style = .noClamp) {
        self.slope = slope
        self.offset = offset
        self.power = power
        self.saturation = saturation
        self.style = style
    }

    public static let identity = CDL()

    package func validate() throws {
        let v = [slope.x, slope.y, slope.z, offset.x, offset.y, offset.z, power.x, power.y, power.z, saturation]
        guard v.allSatisfy(\.isFinite), power.min() > 0, slope.min() >= 0, saturation >= 0 else {
            throw LookError.invalidOperation("CDL values must be finite with power > 0, slope >= 0, saturation >= 0")
        }
    }
}

/// Row-major 3×4 affine matrix: `out = M[:, 0..<3] * in + M[:, 3]`.
public struct Matrix3x4: Sendable, Hashable, Codable {
    public var values: [Float]

    public init(values: [Float]) {
        precondition(values.count == 12, "Matrix3x4 needs 12 values")
        self.values = values
    }

    public init(matrix3x3 m: [Float], offset: SIMD3<Float> = .zero) {
        precondition(m.count == 9)
        values = [m[0], m[1], m[2], offset.x, m[3], m[4], m[5], offset.y, m[6], m[7], m[8], offset.z]
    }

    public static let identity = Matrix3x4(values: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0])

    package var linear: Mat3 {
        Mat3(rowMajor: [[Double(values[0]), Double(values[1]), Double(values[2])],
                        [Double(values[4]), Double(values[5]), Double(values[6])],
                        [Double(values[8]), Double(values[9]), Double(values[10])]])
    }

    package var offset: Vec3 { Vec3(Double(values[3]), Double(values[7]), Double(values[11])) }

    package init(linear: Mat3, offset: Vec3 = .zero) {
        let r = linear.rowMajorValues.map(Float.init)
        self.init(matrix3x3: r, offset: offset.float)
    }

    public init(from decoder: Decoder) throws {
        let v = try decoder.singleValueContainer().decode([Float].self)
        guard v.count == 12, v.allSatisfy(\.isFinite) else { throw LookError.invalidOperation("matrix needs 12 finite values") }
        values = v
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
    }
}

/// Curve interpolation (`.acv` fidelity uses natural cubic splines).
public enum CurveInterpolation: String, Sendable, Hashable, Codable {
    case monotoneCubicHermite, naturalCubicSpline, linear
}

/// Per-channel then master curves (Photoshop order: R/G/B first, then the composite master curve).
public struct Curves: Sendable, Hashable, Codable {
    /// Control points `(x, y)` with strictly increasing `x`; an empty array is the identity.
    public var master: [SIMD2<Float>]
    public var red: [SIMD2<Float>]
    public var green: [SIMD2<Float>]
    public var blue: [SIMD2<Float>]
    public var interpolation: CurveInterpolation

    public static let maxPoints = 16

    public init(master: [SIMD2<Float>] = [], red: [SIMD2<Float>] = [], green: [SIMD2<Float>] = [], blue: [SIMD2<Float>] = [],
                interpolation: CurveInterpolation = .monotoneCubicHermite) {
        self.master = master
        self.red = red
        self.green = green
        self.blue = blue
        self.interpolation = interpolation
    }

    public var isIdentity: Bool {
        [master, red, green, blue].allSatisfy { pts in pts.isEmpty || pts.allSatisfy { $0.x == $0.y } }
    }

    package func validate() throws {
        for pts in [master, red, green, blue] {
            guard pts.count <= Self.maxPoints, pts.count != 1 else {
                throw LookError.invalidOperation("curves need 0 or 2...\(Self.maxPoints) points")
            }
            guard pts.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { throw LookError.invalidOperation("curve points must be finite") }
            for (a, b) in zip(pts, pts.dropFirst()) where !(a.x < b.x) {
                throw LookError.invalidOperation("curve x values must be strictly increasing")
            }
        }
    }
}

/// Bradford white balance in linear DWG using the A.4 temperature/tint mapping.
public struct WhiteBalanceOp: Sendable, Hashable, Codable {
    public var temperature: Float
    public var tint: Float

    public init(temperature: Float, tint: Float) {
        self.temperature = temperature
        self.tint = tint
    }
}

/// Contrast around a pivot: linear (`softness == 0`) or a filmic S that eases to slope 1 at the extremes.
public struct ContrastOp: Sendable, Hashable, Codable {
    public var amount: Float
    public var pivot: Float
    public var softness: Float

    public init(amount: Float, pivot: Float = 0.33604327, softness: Float = 0) {
        self.amount = amount
        self.pivot = pivot
        self.softness = softness
    }
}

/// CLF-style range mapping: `[minIn, maxIn] → [minOut, maxOut]` per channel, optionally clamped.
public struct RangeOp: Sendable, Hashable, Codable {
    public var minIn: Float
    public var maxIn: Float
    public var minOut: Float
    public var maxOut: Float
    public var clamp: Bool

    public init(minIn: Float, maxIn: Float, minOut: Float, maxOut: Float, clamp: Bool = false) {
        self.minIn = minIn
        self.maxIn = maxIn
        self.minOut = minOut
        self.maxOut = maxOut
        self.clamp = clamp
    }

    /// Limited (video) range → full range for an 8/10/12-bit signal.
    public static func videoToFull(bitDepth: Int) -> RangeOp {
        let (lo, hi) = Transfer.videoRangeBounds(bitDepth: bitDepth)
        return RangeOp(minIn: Float(lo), maxIn: Float(hi), minOut: 0, maxOut: 1)
    }

    public static func fullToVideo(bitDepth: Int) -> RangeOp {
        let (lo, hi) = Transfer.videoRangeBounds(bitDepth: bitDepth)
        return RangeOp(minIn: 0, maxIn: 1, minOut: Float(lo), maxOut: Float(hi))
    }

    public var inverse: RangeOp { RangeOp(minIn: minOut, maxIn: maxOut, minOut: minIn, maxOut: maxIn, clamp: clamp) }
}

/// Per-channel clamp.
public struct ClampOp: Sendable, Hashable, Codable {
    public var lower: Float?
    public var upper: Float?

    public init(lower: Float?, upper: Float?) {
        self.lower = lower
        self.upper = upper
    }
}

// MARK: - Creative payloads (DWG/DI)

/// Filmic tone shaping on DI luminance with hue-preserving scaling: S-curve contrast, matte toe, and a soft
/// highlight rolloff. `contrast` is an extension field carrying `CinematicLook`'s S-curve.
public struct FilmFade: Sendable, Hashable, Codable {
    /// Black lift in DI units at the toe.
    public var amount: Float
    /// DI width of the toe region over which the lift fades out.
    public var toeWidth: Float
    /// Highlight compression amount `[0,1]` above DI 0.75.
    public var highlightRolloff: Float
    /// S-curve contrast around DI middle grey (1 = none).
    public var contrast: Float

    public init(amount: Float, toeWidth: Float = 0.32, highlightRolloff: Float = 0, contrast: Float = 1) {
        self.amount = amount
        self.toeWidth = toeWidth
        self.highlightRolloff = highlightRolloff
        self.contrast = contrast
    }
}

/// Oklab color shaping: chroma scaling, split toning and a global cast.
public struct SplitTone: Sendable, Hashable, Codable {
    /// Scales the shadow/midtone/highlight tints.
    public var amount: Float
    /// Oklab (a, b) tints.
    public var shadowTint: SIMD2<Float>
    public var midtoneTint: SIMD2<Float>
    public var highlightTint: SIMD2<Float>
    /// Shifts the shadow/highlight split in Oklab L (`-1...1`, ±0.1 L).
    public var balance: Float
    /// Overall cast, faded toward black.
    public var globalTint: SIMD2<Float>
    /// Chroma multiplier for every color (extension field, `CinematicLook.globalSaturation`).
    public var globalSaturation: Float
    /// Chroma multiplier reached by already-saturated colors (extension field, `CinematicLook.saturation`).
    public var saturatedScale: Float

    public init(amount: Float = 1, shadowTint: SIMD2<Float> = .zero, midtoneTint: SIMD2<Float> = .zero,
                highlightTint: SIMD2<Float> = .zero, balance: Float = 0, globalTint: SIMD2<Float> = .zero,
                globalSaturation: Float = 1, saturatedScale: Float = 1) {
        self.amount = amount
        self.shadowTint = shadowTint
        self.midtoneTint = midtoneTint
        self.highlightTint = highlightTint
        self.balance = balance
        self.globalTint = globalTint
        self.globalSaturation = globalSaturation
        self.saturatedScale = saturatedScale
    }

    public var isIdentity: Bool {
        (amount == 0 || (shadowTint == .zero && midtoneTint == .zero && highlightTint == .zero))
            && globalTint == .zero && globalSaturation == 1 && saturatedScale == 1
    }
}

/// One Oklab hue band. Weight falls smoothly from 1 at `centerDegrees` to 0 at `±widthDegrees`, and is gated
/// toward zero for near-neutral colors (chroma below 0.02).
public struct HueBand: Sendable, Hashable, Codable {
    public var centerDegrees: Float
    public var widthDegrees: Float
    public var hueShiftDegrees: Float
    public var saturationScale: Float
    public var luminanceOffset: Float

    public init(centerDegrees: Float, widthDegrees: Float, hueShiftDegrees: Float = 0, saturationScale: Float = 1,
                luminanceOffset: Float = 0) {
        self.centerDegrees = centerDegrees
        self.widthDegrees = widthDegrees
        self.hueShiftDegrees = hueShiftDegrees
        self.saturationScale = saturationScale
        self.luminanceOffset = luminanceOffset
    }

    public static let maxBands = 8
}

// MARK: - Sampled payloads

public enum LUTInterpolation: String, Sendable, Hashable, Codable { case tetrahedral, trilinear, linear }

/// What a LUT does with inputs outside its domain.
public enum LUTDomainBehavior: String, Sendable, Hashable, Codable {
    /// Clamp to the domain, then sample.
    case clamp
    /// Pass out-of-domain pixels through unchanged (pipeline `.preserveInput` residual semantics).
    case passThrough
}

/// Per-channel 1D LUT with linear interpolation.
public struct LUT1D: Sendable, Hashable {
    public let size: Int
    /// `size` entries of per-channel output values.
    public let table: [SIMD3<Float>]
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>

    public static let sizeRange = 2...65536

    public init(size: Int, table: [SIMD3<Float>], domainMin: SIMD3<Float> = .zero, domainMax: SIMD3<Float> = .one) throws {
        guard Self.sizeRange.contains(size), table.count == size else { throw LookError.invalidOperation("1D LUT needs 2...65536 entries") }
        guard all(domainMin .< domainMax), table.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
            throw LookError.invalidOperation("1D LUT domain must increase and entries must be finite")
        }
        self.size = size
        self.table = table
        self.domainMin = domainMin
        self.domainMax = domainMax
    }

    /// Samples `f` at `size` evenly spaced points per channel.
    public static func generate(size: Int, domainMin: SIMD3<Float> = .zero, domainMax: SIMD3<Float> = .one,
                                _ f: (SIMD3<Double>) -> SIMD3<Double>) throws -> LUT1D {
        let lo = SIMD3<Double>(domainMin), hi = SIMD3<Double>(domainMax)
        let t = (0..<size).map { i -> SIMD3<Float> in f(lo + (hi - lo) * Double(i) / Double(size - 1)).float }
        return try LUT1D(size: size, table: t, domainMin: domainMin, domainMax: domainMax)
    }

    package func sample(_ v: Vec3) -> Vec3 {
        var out = Vec3.zero
        let n = Double(size - 1)
        for c in 0..<3 {
            let lo = Double(domainMin[c]), hi = Double(domainMax[c])
            let x = min(max((v[c] - lo) / (hi - lo), 0), 1) * n
            let i = min(Int(x), size - 2)
            let f = x - Double(i)
            out[c] = Double(table[i][c]) * (1 - f) + Double(table[i + 1][c]) * f
        }
        return out
    }

    /// Whether every channel is non-decreasing (required for analytic inversion).
    public var isMonotonic: Bool {
        for c in 0..<3 {
            for (a, b) in zip(table, table.dropFirst()) where b[c] < a[c] { return false }
        }
        return true
    }
}

/// A 3D LUT of any size `2...129` with optional shaper (Update Plan §3.1).
public struct LookLUT3D: Sendable, Hashable {
    public let lut: LUT3D
    public let shaper: LUT1D?
    public let interpolation: LUTInterpolation
    public let outOfDomain: LUTDomainBehavior

    public static let sizeRange = 2...129

    public init(lut: LUT3D, shaper: LUT1D? = nil, interpolation: LUTInterpolation = .tetrahedral,
                outOfDomain: LUTDomainBehavior = .clamp) throws {
        guard Self.sizeRange.contains(lut.size) else { throw LookError.invalidOperation("3D LUT size must be in 2...129") }
        self.lut = lut
        self.shaper = shaper
        self.interpolation = interpolation == .linear ? .trilinear : interpolation
        self.outOfDomain = outOfDomain
    }

    public var size: Int { lut.size }

    package func sample(_ v: Vec3) -> Vec3 {
        let x = shaper.map { $0.sample(v) } ?? v
        if outOfDomain == .passThrough && !lut.inDomain(x) { return v }
        return interpolation == .trilinear ? lut.sampleTrilinear(x) : lut.sample(x)
    }
}

extension LUT3D {
    /// Trilinear interpolation (input clamped to the domain).
    package func sampleTrilinear(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let lo = SIMD3<Double>(domainMin), hi = SIMD3<Double>(domainMax)
        let n = Double(size - 1)
        let c = simd_clamp((simd_clamp(v, lo, hi) - lo) / (hi - lo) * n, SIMD3<Double>(repeating: 0), SIMD3<Double>(repeating: n))
        let b = SIMD3<Int>(min(Int(c.x), size - 2), min(Int(c.y), size - 2), min(Int(c.z), size - 2))
        let f = c - SIMD3<Double>(Double(b.x), Double(b.y), Double(b.z))
        func lerp(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ t: Double) -> SIMD3<Double> { a + (b - a) * t }
        let c00 = lerp(node(b.x, b.y, b.z), node(b.x + 1, b.y, b.z), f.x)
        let c10 = lerp(node(b.x, b.y + 1, b.z), node(b.x + 1, b.y + 1, b.z), f.x)
        let c01 = lerp(node(b.x, b.y, b.z + 1), node(b.x + 1, b.y, b.z + 1), f.x)
        let c11 = lerp(node(b.x, b.y + 1, b.z + 1), node(b.x + 1, b.y + 1, b.z + 1), f.x)
        return lerp(lerp(c00, c10, f.y), lerp(c01, c11, f.y), f.z)
    }
}

// MARK: - Blend, gamut mapping, tone mapping, log

/// `mix(a(x), b(x), amount)`. Represents intensity, `Look.mix` on sampled ops, the A.4 user-LUT intensity mix,
/// and `GradeTimeline` residual dissolves.
public struct Blend: Sendable, Hashable, Codable {
    public var a: [ColorOperation]
    public var b: [ColorOperation]
    public var amount: Float

    public init(a: [ColorOperation], b: [ColorOperation], amount: Float) {
        self.a = a
        self.b = b
        self.amount = amount
    }
}

/// Gamut mapping after a primaries conversion.
public enum GamutMapping: Sendable, Hashable, Codable {
    /// A.6 negative-component desaturation toward luminance of `primaries` (pipeline output step 2).
    case desaturateNegative(luminance: Primaries)
    /// Soft gamut compression (L4): per-channel distance compression toward the achromatic axis
    /// (ACES RGC style). `threshold` is where compression starts, `limit` the distance mapped to the gamut boundary.
    case softCompression(threshold: Float, limit: Float, power: Float)
}

/// HDR10+ (ST 2094-40) Bézier tone curve parameters for one scene/window.
public struct HDR10PlusCurve: Sendable, Hashable, Codable {
    /// Knee point (normalized input, output) in `[0,1]`.
    public var kneePointX: Float
    public var kneePointY: Float
    /// Bézier anchors (0...15 values in `[0,1]`).
    public var anchors: [Float]
    /// Targeted system display maximum luminance in nits.
    public var targetDisplayLuminance: Float
    /// Scene maximum luminance in nits (maxscl), used to normalize input.
    public var sourceMaxLuminance: Float

    public init(kneePointX: Float, kneePointY: Float, anchors: [Float], targetDisplayLuminance: Float, sourceMaxLuminance: Float) {
        self.kneePointX = kneePointX
        self.kneePointY = kneePointY
        self.anchors = anchors
        self.targetDisplayLuminance = targetDisplayLuminance
        self.sourceMaxLuminance = sourceMaxLuminance
    }
}

/// Tone mapping operators. All operate on linear DWG with 1.0 = reference white.
public enum ToneMapOperator: Sendable, Hashable, Codable {
    /// Identity.
    case bypass
    /// A.6 filmic rolloff (luminance curve + highlight desaturation), `R_max = peak / referenceWhite`.
    case filmicRolloff(referenceWhiteNits: Float, peakNits: Float)
    /// Library HDR→SDR extension: whole-range compression then A.6 with `R_max = 1`.
    case hdrToSDR
    /// BT.2390 EETF (HDR→lower-peak HDR/SDR), with source mastering peak.
    case bt2390EETF(targetPeakNits: Float, sourcePeakNits: Float = 1000, referenceWhiteNits: Float = 203)
    /// BT.2446 Method A (inverse tone mapping SDR→HDR).
    case bt2446MethodA(targetPeakNits: Float, referenceWhiteNits: Float = 203)
    /// HDR10+ Bézier curve.
    case hdr10PlusBezier(HDR10PlusCurve)

    /// Whether this operator produces a display rendering (an output transform) rather than the identity.
    public var isOutputTransform: Bool { self != .bypass }
}

/// CLF-style logarithmic shaper (`cameraLinToLog` form) with an optional linear segment.
///
/// encode: `y = logSideSlope * log_base(linSideSlope * x + linSideOffset) + logSideOffset` for `x >= linSideBreak`,
/// otherwise `y = linearSlope * x + linearOffset`, with the linear segment matched for value and slope at the break.
public struct LogParameters: Sendable, Hashable, Codable {
    public var base: Float
    public var logSideSlope: Float
    public var logSideOffset: Float
    public var linSideSlope: Float
    public var linSideOffset: Float
    public var linSideBreak: Float?
    public var direction: TransferDirection

    public init(base: Float = 2, logSideSlope: Float = 1, logSideOffset: Float = 0, linSideSlope: Float = 1, linSideOffset: Float = 0,
                linSideBreak: Float? = nil, direction: TransferDirection = .encode) {
        self.base = base
        self.logSideSlope = logSideSlope
        self.logSideOffset = logSideOffset
        self.linSideSlope = linSideSlope
        self.linSideOffset = linSideOffset
        self.linSideBreak = linSideBreak
        self.direction = direction
    }

    package func validate() throws {
        let v = [base, logSideSlope, logSideOffset, linSideSlope, linSideOffset] + (linSideBreak.map { [$0] } ?? [])
        guard v.allSatisfy(\.isFinite), base > 0, base != 1, logSideSlope != 0, linSideSlope != 0 else {
            throw LookError.invalidOperation("invalid log parameters")
        }
    }
}

// MARK: - Errors and warnings

/// Look-layer errors.
public enum LookError: Error, Sendable, Equatable {
    case toneMappingRequired(from: ColorSpace, to: ColorSpace)
    case invalidOperation(String)
    case unsupportedFormat(String)
    case parse(line: Int?, message: String)
    case missingLUTAsset(UUID)
    case notInvertible(String)
    case unsupportedExport(String)
    case schemaVersion(Int)
}

extension LookError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .toneMappingRequired: return "Conversion changes dynamic range; supply ConversionOptions.toneMapping"
        case .invalidOperation(let m): return "Invalid look operation: \(m)"
        case .unsupportedFormat(let m): return "Unsupported look format: \(m)"
        case .parse(let line, let m): return line.map { "Parse error at line \($0): \(m)" } ?? "Parse error: \(m)"
        case .missingLUTAsset(let id): return "Missing LUT asset \(id.uuidString.lowercased())"
        case .notInvertible(let m): return "Not invertible: \(m)"
        case .unsupportedExport(let m): return "Cannot export: \(m)"
        case .schemaVersion(let v): return "Unsupported look schemaVersion \(v)"
        }
    }
}

/// Non-fatal diagnostic returned alongside results (no logging, no global state).
public struct LookWarning: Sendable, Hashable, Codable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}
