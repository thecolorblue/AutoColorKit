import Foundation

public enum YCbCrMatrix: String, Sendable, Codable, Hashable { case bt709, bt2020NCL }
public enum SignalRange: String, Sendable, Codable, Hashable { case video, full }
public enum CameraVariant: String, Sendable, Codable, Hashable { case arriEI800 }
public enum InverseRenderingMode: String, Sendable, Codable, Hashable { case directDisplayLinear }
/// Output tone mapping.
/// - `filmicRolloff`: A.6 curve.
/// - `bypass`: no tone mapping.
/// - `hdrToSDR`: HDR sources delivered as SDR. A whole-range power compression (calibrated against Apple's HLG→SDR
///   rendering) runs before the A.6 curve, so content above reference white keeps its gradation instead of piling up
///   near SDR white. This is a library addition beyond PLAN A.6; see README.
public enum ToneMappingMode: String, Sendable, Codable, Hashable { case filmicRolloff, bypass, hdrToSDR }
public enum ChromaSiting: String, Sendable, Codable, Hashable { case left, center, topLeft }

/// Complete input/output color profile (B.2).
public struct ColorSpaceProfile: Sendable, Codable, Hashable {
    public var primaries: ColorPrimaries
    public var transferFunction: TransferFunction
    public var isSceneReferred: Bool
    public var ycbcrMatrix: YCbCrMatrix?
    public var range: SignalRange
    public var cameraVariant: CameraVariant?

    public init(primaries: ColorPrimaries, transferFunction: TransferFunction, isSceneReferred: Bool,
                ycbcrMatrix: YCbCrMatrix?, range: SignalRange, cameraVariant: CameraVariant? = nil) {
        self.primaries = primaries
        self.transferFunction = transferFunction
        self.isSceneReferred = isSceneReferred
        self.ycbcrMatrix = ycbcrMatrix
        self.range = range
        self.cameraVariant = cameraVariant
    }

    public static let rec709SDR = ColorSpaceProfile(primaries: .rec709, transferFunction: .rec709Power24, isSceneReferred: false, ycbcrMatrix: .bt709, range: .video)
    public static let displayP3SDR = ColorSpaceProfile(primaries: .displayP3, transferFunction: .sRGB, isSceneReferred: false, ycbcrMatrix: .bt709, range: .video)
    public static let rec2020HLG = ColorSpaceProfile(primaries: .rec2020, transferFunction: .hlg, isSceneReferred: false, ycbcrMatrix: .bt2020NCL, range: .video)
    public static let rec2020PQ = ColorSpaceProfile(primaries: .rec2020, transferFunction: .pq, isSceneReferred: false, ycbcrMatrix: .bt2020NCL, range: .video)
    public static let dwgDI = ColorSpaceProfile(primaries: .dwg, transferFunction: .davinciIntermediate, isSceneReferred: true, ycbcrMatrix: nil, range: .full)
    public static let dwgLinear = ColorSpaceProfile(primaries: .dwg, transferFunction: .linear, isSceneReferred: true, ycbcrMatrix: nil, range: .full)

    /// Profile roles from the exhaustive A.3 table.
    package struct Support: Sendable { let sceneReferred: Bool; let input: Bool; let output: Bool; let lookLUT: Bool }

    package static func support(_ p: ColorPrimaries, _ t: TransferFunction) -> Support? {
        switch (p, t) {
        case (.rec709, .rec709Power24), (.rec709, .bt1886), (.displayP3, .sRGB), (.rec2020, .pq), (.rec2020, .hlg):
            return Support(sceneReferred: false, input: true, output: true, lookLUT: false)
        case (.rec2020, .appleLog), (.dwg, .davinciIntermediate), (.dwg, .linear), (.acesCG, .linear),
             (.sGamut3, .sLog3), (.sGamut3Cine, .sLog3), (.arriWideGamut3, .arriLogC3),
             (.canonCinemaGamut, .canonLog3), (.rec2020, .canonLog3),
             (.acesCG, .acesCCT), (.acesCG, .acesCC), (.acesAP0, .linear):
            return Support(sceneReferred: true, input: true, output: false, lookLUT: true)
        default:
            return nil
        }
    }

    package var isHDR: Bool { transferFunction == .pq || transferFunction == .hlg }

    /// Validates this profile for a role; throws `.unsupportedProfile` / `.invalidConfiguration`.
    package func validate(role: ProfileRole) throws {
        guard let s = Self.support(primaries, transferFunction) else {
            throw AutoColorError.unsupportedProfile("\(primaries.rawValue)/\(transferFunction.rawValue)")
        }
        guard s.sceneReferred == isSceneReferred else {
            throw AutoColorError.invalidConfiguration("isSceneReferred mismatch for \(primaries.rawValue)/\(transferFunction.rawValue)")
        }
        switch role {
        case .input:
            if transferFunction == .arriLogC3 && cameraVariant != .arriEI800 {
                throw AutoColorError.unsupportedProfile("ARRI LogC3 requires cameraVariant .arriEI800")
            }
        case .output:
            guard s.output else { throw AutoColorError.unsupportedProfile("\(primaries.rawValue)/\(transferFunction.rawValue) is not a delivery profile") }
        case .lookLUT:
            guard s.lookLUT else { throw AutoColorError.invalidConfiguration("\(primaries.rawValue)/\(transferFunction.rawValue) is not a look-LUT profile") }
        }
    }
}

package enum ProfileRole: Sendable { case input, output, lookLUT }

/// Input normalization (B.2).
public struct InputNormalization: Sendable, Codable, Hashable {
    public var referenceWhiteNits: Float
    public var hlgPeakNits: Float
    public var hlgSystemGamma: Float?
    public var inverseRenderingMode: InverseRenderingMode

    public init(referenceWhiteNits: Float = 203.0, hlgPeakNits: Float = 1000.0, hlgSystemGamma: Float? = nil,
                inverseRenderingMode: InverseRenderingMode = .directDisplayLinear) {
        self.referenceWhiteNits = referenceWhiteNits
        self.hlgPeakNits = hlgPeakNits
        self.hlgSystemGamma = hlgSystemGamma
        self.inverseRenderingMode = inverseRenderingMode
    }

    package func validate() throws {
        guard referenceWhiteNits.isFinite, referenceWhiteNits > 0 else {
            throw AutoColorError.invalidConfiguration("input reference white must be positive")
        }
        guard hlgPeakNits.isFinite, hlgPeakNits > 0, hlgPeakNits <= 10000 else {
            throw AutoColorError.invalidConfiguration("HLG peak out of range")
        }
        if let g = hlgSystemGamma, !(g.isFinite && g >= 1.0 && g <= 1.5) {
            throw AutoColorError.invalidConfiguration("hlgSystemGamma override must be in [1.0, 1.5]")
        }
    }
}

/// Output delivery configuration (B.2).
public struct OutputConfiguration: Sendable, Codable, Hashable {
    public var profile: ColorSpaceProfile
    public var referenceWhiteNits: Float
    public var peakNits: Float
    public var toneMappingMode: ToneMappingMode
    public var hlgSystemGamma: Float?

    public init(profile: ColorSpaceProfile, referenceWhiteNits: Float, peakNits: Float,
                toneMappingMode: ToneMappingMode, hlgSystemGamma: Float? = nil) {
        self.profile = profile
        self.referenceWhiteNits = referenceWhiteNits
        self.peakNits = peakNits
        self.toneMappingMode = toneMappingMode
        self.hlgSystemGamma = hlgSystemGamma
    }

    public static func recommended(input: ColorSpaceProfile, output: ColorSpaceProfile) -> OutputConfiguration {
        let hdr = output.isHDR
        let mode: ToneMappingMode
        if !input.isSceneReferred && !input.isHDR && !hdr {
            mode = .bypass
        } else if input.isHDR && !hdr {
            mode = .hdrToSDR
        } else {
            mode = .filmicRolloff
        }
        return OutputConfiguration(profile: output, referenceWhiteNits: hdr ? 203 : 100, peakNits: hdr ? 1000 : 100, toneMappingMode: mode)
    }

    /// `R_max = peak / referenceWhite` (A.6).
    package var rMax: Double { Double(peakNits) / Double(referenceWhiteNits) }

    package func validate() throws {
        try profile.validate(role: .output)
        guard referenceWhiteNits.isFinite, peakNits.isFinite, referenceWhiteNits > 0 else {
            throw AutoColorError.invalidConfiguration("non-finite output luminance")
        }
        guard peakNits >= referenceWhiteNits else { throw AutoColorError.invalidConfiguration("peak below reference white") }
        if profile.isHDR {
            guard peakNits <= 10000 else { throw AutoColorError.invalidConfiguration("HDR peak above 10000 nits") }
        } else {
            guard peakNits == referenceWhiteNits else { throw AutoColorError.invalidConfiguration("SDR peak/reference white mismatch") }
        }
        if toneMappingMode == .hdrToSDR && profile.isHDR {
            throw AutoColorError.invalidConfiguration("hdrToSDR tone mapping requires an SDR output profile")
        }
        if let g = hlgSystemGamma, !(g.isFinite && g >= 1.0 && g <= 1.5) {
            throw AutoColorError.invalidConfiguration("hlgSystemGamma override must be in [1.0, 1.5]")
        }
    }
}

public enum MaxCLLPolicy: String, Sendable, Codable, Hashable { case twoPass, omit }
public enum AudioExportPolicy: String, Sendable, Codable, Hashable { case passthroughOnly, passthroughOrAAC, omit }
public enum AnalysisMode: String, Sendable, Codable, Hashable { case accurate, fastStrided }
public enum StrategySelection: String, Sendable, Codable, Hashable { case analytical, refined, hybrid }
public enum ExportCodec: String, Sendable, Codable, Hashable { case hevcMain10, hevc8Bit, proRes422, proRes422HQ, proRes4444 }

/// Strategy configuration (G.2).
public struct StrategyConfiguration: Sendable, Codable, Hashable {
    public var evaluationBudget: Int
    public var enableVision: Bool
    public var enableAdvisorCritique: Bool
    public var shotGroups: [[Int]]
    public var priorOverrides: [Int: SceneSemanticPriors]
    public var optimizeUserLUTIntensity: Bool
    public var enableResidualLUT: Bool
    public var deviceBudget: DeviceBudget?

    public init(evaluationBudget: Int = 200, enableVision: Bool = true, enableAdvisorCritique: Bool = false,
                shotGroups: [[Int]] = [], priorOverrides: [Int: SceneSemanticPriors] = [:],
                optimizeUserLUTIntensity: Bool = false, enableResidualLUT: Bool = true, deviceBudget: DeviceBudget? = nil) {
        self.evaluationBudget = evaluationBudget
        self.enableVision = enableVision
        self.enableAdvisorCritique = enableAdvisorCritique
        self.shotGroups = shotGroups
        self.priorOverrides = priorOverrides
        self.optimizeUserLUTIntensity = optimizeUserLUTIntensity
        self.enableResidualLUT = enableResidualLUT
        self.deviceBudget = deviceBudget
    }
}

/// Full pipeline configuration (B.2).
public struct ColorPipelineConfiguration: Sendable, Codable, Hashable {
    public var inputProfile: ColorSpaceProfile?
    public var inputNormalization: InputNormalization
    public var output: OutputConfiguration
    public var userLookLUT: LUTAssetReference?
    public var maxCLLPolicy: MaxCLLPolicy
    public var audioPolicy: AudioExportPolicy
    public var allowSDRFallback: Bool
    public var strategy: StrategyConfiguration
    public var inputChromaSiting: ChromaSiting?

    public init(inputProfile: ColorSpaceProfile? = nil, inputNormalization: InputNormalization = InputNormalization(),
                output: OutputConfiguration, userLookLUT: LUTAssetReference? = nil, maxCLLPolicy: MaxCLLPolicy = .omit,
                audioPolicy: AudioExportPolicy = .passthroughOnly, allowSDRFallback: Bool = false,
                strategy: StrategyConfiguration = StrategyConfiguration(), inputChromaSiting: ChromaSiting? = nil) {
        self.inputProfile = inputProfile
        self.inputNormalization = inputNormalization
        self.output = output
        self.userLookLUT = userLookLUT
        self.maxCLLPolicy = maxCLLPolicy
        self.audioPolicy = audioPolicy
        self.allowSDRFallback = allowSDRFallback
        self.strategy = strategy
        self.inputChromaSiting = inputChromaSiting
    }

    /// G.1 validation before processing.
    package func validate() throws {
        if let inputProfile { try inputProfile.validate(role: .input) }
        try inputNormalization.validate()
        try output.validate()
        if maxCLLPolicy == .twoPass && !output.profile.isHDR {
            throw AutoColorError.invalidConfiguration("SDR output rejects .twoPass MaxCLL policy")
        }
        if let lut = userLookLUT { try lut.descriptor.validate() }
        if let m = inputProfile?.ycbcrMatrix {
            let expected: YCbCrMatrix? = switch inputProfile!.primaries {
            case .rec709, .displayP3: .bt709
            case .rec2020: .bt2020NCL
            default: nil
            }
            if let expected, expected != m {
                throw AutoColorError.invalidConfiguration("ycbcrMatrix \(m.rawValue) is incompatible with \(inputProfile!.primaries.rawValue) primaries")
            }
        }
        var seen = Set<Int>()
        for g in strategy.shotGroups {
            guard g.count >= 2 else { throw AutoColorError.invalidConfiguration("shot groups need at least two shots") }
            for id in g {
                guard id >= 0 else { throw AutoColorError.invalidConfiguration("shot group IDs must be nonnegative") }
                guard seen.insert(id).inserted else { throw AutoColorError.invalidConfiguration("shot \(id) appears in more than one group") }
            }
        }
        for (shot, p) in strategy.priorOverrides {
            let v = [p.darknessIntent, p.coloredLightIntent, p.highKeyIntent, p.exposureEvidenceConfidence, p.illuminantEvidenceConfidence]
            guard shot >= 0, v.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
                throw AutoColorError.invalidConfiguration("prior override for shot \(shot) out of [0,1]")
            }
        }
        if let b = strategy.deviceBudget, !(b.defaultLUTSize == 17 || b.defaultLUTSize == 33) {
            throw AutoColorError.invalidConfiguration("device budget LUT size must be 17 or 33")
        }
        let minBudget = 1 + 6 * (strategy.optimizeUserLUTIntensity ? 11 : 10)
        guard strategy.evaluationBudget >= minBudget else {
            throw AutoColorError.invalidConfiguration("evaluationBudget must be >= \(minBudget)")
        }
    }
}
