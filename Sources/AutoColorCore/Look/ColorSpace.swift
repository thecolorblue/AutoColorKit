import CoreGraphics
import CoreVideo
import Foundation

/// Whether values are scene-referred (camera/working) or display-referred (encoded for a display).
public enum Referred: String, Sendable, Codable, Hashable { case scene, display }

/// Transfer direction of a `.transfer` operation.
public enum TransferDirection: String, Sendable, Codable, Hashable {
    /// Encoded → linear.
    case decode
    /// Linear → encoded.
    case encode

    public var inverse: TransferDirection { self == .decode ? .encode : .decode }
}

/// A transfer curve used by the Look layer.
///
/// Linear values follow the pipeline convention: `1.0` is reference/diffuse white. For PQ and HLG that is
/// `referenceWhiteNits` (BT.2408 default 203 nits); for SDR curves it is display peak white.
public enum TransferCurve: Sendable, Hashable, Codable {
    /// A pipeline transfer function. `.pq` and `.hlg` use 203-nit reference white (HLG: 1000-nit display, γ 1.2).
    case standard(TransferFunction)
    /// Pure signed power `v^gamma` (decode) / `l^(1/gamma)` (encode).
    case gamma(Float)
    /// SMPTE ST 2084 with an explicit reference white.
    case pq(referenceWhiteNits: Float)
    /// ARIB STD-B67 including the BT.2100 OOTF, with explicit display parameters.
    case hlg(referenceWhiteNits: Float, peakNits: Float, systemGamma: Float?)

    public static let linear = TransferCurve.standard(.linear)

    public var isLinear: Bool {
        if case .standard(.linear) = self { return true }
        if case .gamma(let g) = self { return g == 1 }
        return false
    }

    /// High dynamic range display encodings.
    public var isHDR: Bool {
        switch self {
        case .standard(let f): return f == .pq || f == .hlg
        case .pq, .hlg: return true
        case .gamma: return false
        }
    }

    /// Normalized form: `.standard(.pq/.hlg)` expanded to their explicit parameters.
    public var normalized: TransferCurve {
        switch self {
        case .standard(.pq): return .pq(referenceWhiteNits: 203)
        case .standard(.hlg): return .hlg(referenceWhiteNits: 203, peakNits: 1000, systemGamma: nil)
        default: return self
        }
    }

    /// The pipeline transfer function, when one exists.
    public var transferFunction: TransferFunction? {
        switch self {
        case .standard(let f): return f
        case .pq: return .pq
        case .hlg: return .hlg
        case .gamma(let g): return g == 1 ? .linear : nil
        }
    }

    package func validate() throws {
        switch self {
        case .standard: return
        case .gamma(let g):
            guard g.isFinite, g > 0 else { throw LookError.invalidOperation("gamma must be positive and finite") }
        case .pq(let w):
            guard w.isFinite, w > 0, w <= 10000 else { throw LookError.invalidOperation("PQ reference white out of range") }
        case .hlg(let w, let p, let g):
            guard w.isFinite, w > 0, p.isFinite, p > 0, p <= 10000 else { throw LookError.invalidOperation("HLG luminance out of range") }
            if let g, !(g.isFinite && (1.0...1.5).contains(g)) { throw LookError.invalidOperation("HLG system gamma must be in [1, 1.5]") }
        }
    }

    private enum CodingKeys: String, CodingKey, CaseIterable { case curve, gamma, referenceWhiteNits, peakNits, systemGamma }

    public init(from decoder: Decoder) throws {
        try StrictKeys.check(decoder, allowed: CodingKeys.self)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let curve = try c.decode(String.self, forKey: .curve)
        switch curve {
        case "gamma": self = .gamma(try c.decode(Float.self, forKey: .gamma))
        case "pqReferenced": self = .pq(referenceWhiteNits: try c.decode(Float.self, forKey: .referenceWhiteNits))
        case "hlgReferenced":
            self = .hlg(referenceWhiteNits: try c.decode(Float.self, forKey: .referenceWhiteNits),
                        peakNits: try c.decode(Float.self, forKey: .peakNits),
                        systemGamma: try c.decodeIfPresent(Float.self, forKey: .systemGamma))
        default:
            guard let f = TransferFunction(rawValue: curve) else { throw LookError.invalidOperation("unknown transfer curve '\(curve)'") }
            self = .standard(f)
        }
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .standard(let f): try c.encode(f.rawValue, forKey: .curve)
        case .gamma(let g):
            try c.encode("gamma", forKey: .curve)
            try c.encode(g, forKey: .gamma)
        case .pq(let w):
            try c.encode("pqReferenced", forKey: .curve)
            try c.encode(w, forKey: .referenceWhiteNits)
        case .hlg(let w, let p, let g):
            try c.encode("hlgReferenced", forKey: .curve)
            try c.encode(w, forKey: .referenceWhiteNits)
            try c.encode(p, forKey: .peakNits)
            try c.encodeIfPresent(g, forKey: .systemGamma)
        }
    }
}

/// Fully specified color encoding for a `Look`'s input or output (Update Plan §3.2).
public struct ColorSpace: Sendable, Hashable, Codable {
    public var primaries: Primaries
    public var transfer: TransferCurve
    /// Range of the RGB values the Look reads or writes (`.full` = normalized `[0,1]` code values).
    public var range: SignalRange
    public var referred: Referred
    /// Display peak luminance in nits for display-referred spaces (`nil` = SDR 100 nits / unspecified).
    public var peakLuminance: Float?

    public init(primaries: Primaries, transfer: TransferCurve, range: SignalRange = .full, referred: Referred,
                peakLuminance: Float? = nil) {
        self.primaries = primaries
        self.transfer = transfer
        self.range = range
        self.referred = referred
        self.peakLuminance = peakLuminance
    }

    // MARK: Presets

    public static let rec709 = ColorSpace(primaries: .rec709, transfer: .standard(.bt1886), referred: .display)
    public static let sRGB = ColorSpace(primaries: .rec709, transfer: .standard(.sRGB), referred: .display)
    public static let displayP3 = ColorSpace(primaries: .displayP3, transfer: .standard(.sRGB), referred: .display)
    public static let rec2100PQ = ColorSpace(primaries: .rec2020, transfer: .pq(referenceWhiteNits: 203), referred: .display, peakLuminance: 1000)
    public static let rec2100HLG = ColorSpace(primaries: .rec2020, transfer: .hlg(referenceWhiteNits: 203, peakNits: 1000, systemGamma: nil),
                                              referred: .display, peakLuminance: 1000)
    public static let acesCCT = ColorSpace(primaries: .acesAP1, transfer: .standard(.acesCCT), referred: .scene)
    public static let acesCC = ColorSpace(primaries: .acesAP1, transfer: .standard(.acesCC), referred: .scene)
    public static let acesCG = ColorSpace(primaries: .acesAP1, transfer: .linear, referred: .scene)
    public static let aces2065 = ColorSpace(primaries: .acesAP0, transfer: .linear, referred: .scene)
    public static let linearRec2020 = ColorSpace(primaries: .rec2020, transfer: .linear, referred: .scene)
    public static let linearRec709 = ColorSpace(primaries: .rec709, transfer: .linear, referred: .scene)
    public static let appleLog = ColorSpace(primaries: .rec2020, transfer: .standard(.appleLog), referred: .scene)
    public static let dwgDI = ColorSpace(primaries: .dwg, transfer: .standard(.davinciIntermediate), referred: .scene)
    public static let dwgLinear = ColorSpace(primaries: .dwg, transfer: .linear, referred: .scene)

    /// Whether this space carries HDR display values (PQ/HLG or a peak above 100 nits).
    public var isHDR: Bool {
        if transfer.isHDR { return true }
        if let p = peakLuminance, referred == .display { return p > 100 }
        return false
    }

    /// Same encoding ignoring `range` and nominal peak (used for exact-match checks between pipeline and Look spaces).
    public func matchesEncoding(_ other: ColorSpace) -> Bool {
        primaries == other.primaries && transfer.normalized == other.transfer.normalized && referred == other.referred
    }

    package func validate() throws {
        try transfer.validate()
        if case .custom(let c) = primaries, !c.isValid { throw LookError.invalidOperation("degenerate custom chromaticities") }
        if let p = peakLuminance, !(p.isFinite && p > 0 && p <= 10000) { throw LookError.invalidOperation("peakLuminance out of range") }
    }

    // MARK: ColorSpaceProfile bridges

    /// Bridges from a pipeline profile. RGB values are full-range normalized; the profile's `range` describes the
    /// YCbCr signal, which `LookRenderer` handles when reading video buffers.
    public init(profile: ColorSpaceProfile, referenceWhiteNits: Float = 203, peakNits: Float = 1000, hlgSystemGamma: Float? = nil) {
        let t: TransferCurve
        switch profile.transferFunction {
        case .pq: t = .pq(referenceWhiteNits: referenceWhiteNits)
        case .hlg: t = .hlg(referenceWhiteNits: referenceWhiteNits, peakNits: peakNits, systemGamma: hlgSystemGamma)
        default: t = .standard(profile.transferFunction)
        }
        self.init(primaries: .named(profile.primaries), transfer: t, range: .full,
                  referred: profile.isSceneReferred ? .scene : .display, peakLuminance: profile.isHDR ? peakNits : nil)
    }

    /// Bridges from an output configuration (A.6 reference white / peak).
    public init(output: OutputConfiguration) {
        self.init(profile: output.profile, referenceWhiteNits: output.referenceWhiteNits, peakNits: output.peakNits,
                  hlgSystemGamma: output.hlgSystemGamma)
    }

    /// The matching pipeline profile, if this space is expressible as one.
    public var profile: ColorSpaceProfile? {
        guard case .named(let p) = primaries, let tf = transfer.transferFunction else { return nil }
        let sceneReferred = referred == .scene
        let ycc: YCbCrMatrix? = switch p {
        case .rec709, .displayP3: sceneReferred ? nil : .bt709
        case .rec2020: sceneReferred ? nil : .bt2020NCL
        default: nil
        }
        let prof = ColorSpaceProfile(primaries: p, transferFunction: tf, isSceneReferred: sceneReferred, ycbcrMatrix: ycc,
                                     range: sceneReferred ? .full : .video, cameraVariant: tf == .arriLogC3 ? .arriEI800 : nil)
        return ColorSpaceProfile.support(p, tf) != nil ? prof : nil
    }

    // MARK: CoreGraphics / CoreVideo bridges

    /// The matching `CGColorSpace` (extended-range variants for linear and HDR spaces), if one exists.
    public var cgColorSpace: CGColorSpace? {
        guard case .named(let p) = primaries else { return nil }
        let name: CFString?
        switch (p, transfer.normalized) {
        case (.rec709, .standard(.sRGB)): name = CGColorSpace.sRGB
        case (.rec709, .standard(.linear)): name = CGColorSpace.extendedLinearSRGB
        case (.rec709, .standard(.bt1886)), (.rec709, .standard(.rec709Power24)): name = CGColorSpace.itur_709
        case (.displayP3, .standard(.sRGB)): name = CGColorSpace.displayP3
        case (.displayP3, .standard(.linear)): name = CGColorSpace.extendedLinearDisplayP3
        case (.rec2020, .standard(.linear)): name = CGColorSpace.extendedLinearITUR_2020
        case (.rec2020, .pq): name = CGColorSpace.itur_2100_PQ
        case (.rec2020, .hlg): name = CGColorSpace.itur_2100_HLG
        case (.rec2020, .standard(.bt1886)), (.rec2020, .standard(.rec709Power24)): name = CGColorSpace.itur_2020
        case (.acesCG, .standard(.linear)): name = CGColorSpace.acescgLinear
        case (.dciP3, .gamma(let g)) where abs(g - 2.6) < 1e-6: name = CGColorSpace.dcip3
        default: name = nil
        }
        return name.flatMap { CGColorSpace(name: $0) }
    }

    /// Maps a `CGColorSpace` by name. Returns `nil` for unnamed or unsupported spaces.
    public init?(cgColorSpace cs: CGColorSpace) {
        guard let n = cs.name else { return nil }
        let table: [(CFString, ColorSpace)] = [
            (CGColorSpace.sRGB, .sRGB), (CGColorSpace.extendedSRGB, .sRGB),
            (CGColorSpace.linearSRGB, .linearRec709), (CGColorSpace.extendedLinearSRGB, .linearRec709),
            (CGColorSpace.itur_709, .rec709), (CGColorSpace.displayP3, .displayP3), (CGColorSpace.extendedDisplayP3, .displayP3),
            (CGColorSpace.extendedLinearDisplayP3, ColorSpace(primaries: .displayP3, transfer: .linear, referred: .scene)),
            (CGColorSpace.extendedLinearITUR_2020, .linearRec2020), (CGColorSpace.itur_2100_PQ, .rec2100PQ),
            (CGColorSpace.itur_2100_HLG, .rec2100HLG), (CGColorSpace.acescgLinear, .acesCG),
            (CGColorSpace.itur_2020, ColorSpace(primaries: .rec2020, transfer: .standard(.bt1886), referred: .display)),
            (CGColorSpace.dcip3, ColorSpace(primaries: .dciP3, transfer: .gamma(2.6), referred: .display)),
        ]
        guard let match = table.first(where: { $0.0 == n }) else { return nil }
        self = match.1
    }

    /// Interprets `CVImageBuffer` color attachments (primaries + transfer). Returns `nil` when untagged or unsupported.
    public init?(imageBufferAttachments a: [String: Any]) {
        let prim = a[kCVImageBufferColorPrimariesKey as String] as? String
        let tf = a[kCVImageBufferTransferFunctionKey as String] as? String
        guard let prim, let tf else { return nil }
        let primTable: [String: Primaries] = [
            kCVImageBufferColorPrimaries_ITU_R_709_2 as String: .rec709,
            kCVImageBufferColorPrimaries_P3_D65 as String: .displayP3,
            kCVImageBufferColorPrimaries_DCI_P3 as String: .dciP3,
            kCVImageBufferColorPrimaries_ITU_R_2020 as String: .rec2020,
        ]
        guard let p = primTable[prim] else { return nil }
        let hlg = TransferCurve.hlg(referenceWhiteNits: 203, peakNits: 1000, systemGamma: nil)
        let tfTable: [String: (TransferCurve, Referred, Float?)] = [
            kCVImageBufferTransferFunction_ITU_R_709_2 as String: (.standard(.bt1886), .display, nil),
            kCVImageBufferTransferFunction_sRGB as String: (.standard(.sRGB), .display, nil),
            kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String: (.pq(referenceWhiteNits: 203), .display, 1000),
            kCVImageBufferTransferFunction_ITU_R_2100_HLG as String: (hlg, .display, 1000),
            kCVImageBufferTransferFunction_Linear as String: (.linear, .scene, nil),
        ]
        guard let t = tfTable[tf] else { return nil }
        self.init(primaries: p, transfer: t.0, referred: t.1, peakLuminance: t.2)
    }

    /// `CVImageBuffer` attachment values for this space, if it is taggable.
    public var imageBufferAttachments: [String: String]? {
        let prim: CFString
        switch primaries {
        case .named(.rec709): prim = kCVImageBufferColorPrimaries_ITU_R_709_2
        case .named(.displayP3): prim = kCVImageBufferColorPrimaries_P3_D65
        case .named(.dciP3): prim = kCVImageBufferColorPrimaries_DCI_P3
        case .named(.rec2020): prim = kCVImageBufferColorPrimaries_ITU_R_2020
        default: return nil
        }
        let tf: CFString
        switch transfer.normalized {
        case .standard(.bt1886), .standard(.rec709Power24): tf = kCVImageBufferTransferFunction_ITU_R_709_2
        case .standard(.sRGB): tf = kCVImageBufferTransferFunction_sRGB
        case .pq: tf = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case .hlg: tf = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        case .standard(.linear): tf = kCVImageBufferTransferFunction_Linear
        default: return nil
        }
        return [kCVImageBufferColorPrimariesKey as String: prim as String, kCVImageBufferTransferFunctionKey as String: tf as String]
    }
}

/// Options for `ColorSpace.conversion` and Look retargeting.
public struct ConversionOptions: Sendable, Hashable, Codable {
    /// Required when the conversion changes `referred` or crosses SDR↔HDR. Never applied implicitly.
    public var toneMapping: ToneMapOperator?
    public var adaptation: ChromaticAdaptation
    /// Gamut mapping applied after converting to narrower primaries (`nil` = none, values may go negative).
    public var gamutMapping: GamutMapping?

    public init(toneMapping: ToneMapOperator? = nil, adaptation: ChromaticAdaptation = .bradford, gamutMapping: GamutMapping? = nil) {
        self.toneMapping = toneMapping
        self.adaptation = adaptation
        self.gamutMapping = gamutMapping
    }
}

extension ColorSpace {
    /// Pure operation list converting values encoded in `from` into `to`.
    ///
    /// Dynamic-range conversions are never implicit: when `referred` differs or one side is HDR and the other SDR,
    /// `options.toneMapping` must be supplied, otherwise this throws `LookError.toneMappingRequired`.
    /// Tone mapping runs in linear DWG (the A.6 working space).
    public static func conversion(from: ColorSpace, to: ColorSpace, options: ConversionOptions = ConversionOptions()) throws -> [ColorOperation] {
        try from.validate()
        try to.validate()
        let needsToneMap = from.referred != to.referred || from.isHDR != to.isHDR
        if needsToneMap && options.toneMapping == nil { throw LookError.toneMappingRequired(from: from, to: to) }
        if from == to { return [] }
        var ops = [ColorOperation]()
        if from.range == .video { ops.append(.range(.videoToFull(bitDepth: 10))) }
        if !from.transfer.isLinear { ops.append(.transfer(from.transfer, .decode)) }
        if needsToneMap, let tm = options.toneMapping, tm != .bypass {
            if from.primaries != .dwg { ops.append(.gamut(from: from.primaries, to: .dwg, adaptation: options.adaptation)) }
            ops.append(.toneMap(tm))
            if to.primaries != .dwg { ops.append(.gamut(from: .dwg, to: to.primaries, adaptation: options.adaptation)) }
        } else if from.primaries != to.primaries {
            ops.append(.gamut(from: from.primaries, to: to.primaries, adaptation: options.adaptation))
        }
        if let gm = options.gamutMapping, from.primaries != to.primaries { ops.append(.gamutMap(gm)) }
        if !to.transfer.isLinear { ops.append(.transfer(to.transfer, .encode)) }
        if to.range == .video { ops.append(.range(.fullToVideo(bitDepth: 10))) }
        return ops
    }
}
