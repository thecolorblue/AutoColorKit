import Foundation

/// Scene priors (G.2); all in `[0,1]`.
public struct SceneSemanticPriors: Sendable, Codable, Hashable {
    public var darknessIntent: Float
    public var coloredLightIntent: Float
    public var highKeyIntent: Float
    public var exposureEvidenceConfidence: Float
    public var illuminantEvidenceConfidence: Float

    public init(darknessIntent: Float = 0, coloredLightIntent: Float = 0, highKeyIntent: Float = 0,
                exposureEvidenceConfidence: Float = 0, illuminantEvidenceConfidence: Float = 0) {
        self.darknessIntent = darknessIntent
        self.coloredLightIntent = coloredLightIntent
        self.highKeyIntent = highKeyIntent
        self.exposureEvidenceConfidence = exposureEvidenceConfidence
        self.illuminantEvidenceConfidence = illuminantEvidenceConfidence
    }

    package func clamped() -> SceneSemanticPriors {
        func c(_ x: Float) -> Float { x.isFinite ? min(max(x, 0), 1) : 0 }
        return SceneSemanticPriors(darknessIntent: c(darknessIntent), coloredLightIntent: c(coloredLightIntent),
                                   highKeyIntent: c(highKeyIntent), exposureEvidenceConfidence: c(exposureEvidenceConfidence),
                                   illuminantEvidenceConfidence: c(illuminantEvidenceConfidence))
    }
}

/// Exact decoder timestamp (G.2).
public struct MediaTimestamp: Sendable, Codable, Hashable, Comparable {
    public var value: Int64
    public var timescale: Int32

    public init(value: Int64, timescale: Int32) {
        self.value = value
        self.timescale = timescale
    }

    public var seconds: Double { Double(value) / Double(timescale) }

    public static func < (a: MediaTimestamp, b: MediaTimestamp) -> Bool {
        // Cross-multiply to compare exactly.
        let l = a.value.multipliedFullWidth(by: Int64(b.timescale))
        let r = b.value.multipliedFullWidth(by: Int64(a.timescale))
        return l.high != r.high ? l.high < r.high : l.low < r.low
    }
}

public enum DeviceMemoryTier: String, Sendable, Codable, Hashable { case constrained, standard, high }

/// Device budget (C.4).
public struct DeviceBudget: Sendable, Codable, Hashable {
    public var tier: DeviceMemoryTier
    public var maxInFlightFrames: Int
    public var outputPoolDepth: Int
    public var maxProxyCountInRAM: Int
    public var defaultLUTSize: Int
    public var visionMaxEdge: Int

    public init(tier: DeviceMemoryTier, maxInFlightFrames: Int, outputPoolDepth: Int, maxProxyCountInRAM: Int,
                defaultLUTSize: Int, visionMaxEdge: Int) {
        self.tier = tier
        self.maxInFlightFrames = maxInFlightFrames
        self.outputPoolDepth = outputPoolDepth
        self.maxProxyCountInRAM = maxProxyCountInRAM
        self.defaultLUTSize = defaultLUTSize
        self.visionMaxEdge = visionMaxEdge
    }

    public static func forTier(_ tier: DeviceMemoryTier) -> DeviceBudget {
        switch tier {
        case .constrained: return DeviceBudget(tier: .constrained, maxInFlightFrames: 1, outputPoolDepth: 2, maxProxyCountInRAM: 64, defaultLUTSize: 17, visionMaxEdge: 1024)
        case .standard: return DeviceBudget(tier: .standard, maxInFlightFrames: 2, outputPoolDepth: 3, maxProxyCountInRAM: 256, defaultLUTSize: 33, visionMaxEdge: 1280)
        case .high: return DeviceBudget(tier: .high, maxInFlightFrames: 3, outputPoolDepth: 4, maxProxyCountInRAM: 512, defaultLUTSize: 33, visionMaxEdge: 1536)
        }
    }

    /// Tier from physical memory (C.4).
    public static func detect(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> DeviceBudget {
        let gb: UInt64 = 1 << 30
        if physicalMemory < 8 * gb { return forTier(.constrained) }
        if physicalMemory < 24 * gb { return forTier(.standard) }
        return forTier(.high)
    }
}

public struct PercentileSummary: Sendable, Codable, Hashable {
    public var minimum: Double
    public var maximum: Double
    public var values: [Double]

    public init(minimum: Double, maximum: Double, values: [Double]) {
        self.minimum = minimum
        self.maximum = maximum
        self.values = values
    }

    /// D.3 percentile order: p0.1, p1, p5, p10, p50, p90, p95, p99, p99.9, p100.
    public static let quantiles: [Double] = [0.001, 0.01, 0.05, 0.10, 0.50, 0.90, 0.95, 0.99, 0.999, 1.0]
    public static let empty = PercentileSummary(minimum: 0, maximum: 0, values: Array(repeating: 0, count: 10))

    public var p10: Double { values[3] }
    public var p50: Double { values[4] }
    public var p90: Double { values[5] }
    public var p999: Double { values[8] }
}

public struct RGBSample: Sendable, Codable, Hashable {
    public var linearDWG: SIMD3<Float>
    public var weight: Double
    public var pixelIndex: Int

    public init(linearDWG: SIMD3<Float>, weight: Double, pixelIndex: Int) {
        self.linearDWG = linearDWG
        self.weight = weight
        self.pixelIndex = pixelIndex
    }
}

public struct NoiseProfile: Sendable, Codable, Hashable {
    public var sigmaDI: SIMD3<Float>
    public var sampleCount: SIMD3<Int>

    public init(sigmaDI: SIMD3<Float>, sampleCount: SIMD3<Int>) {
        self.sigmaDI = sigmaDI
        self.sampleCount = sampleCount
    }

    public var shadowSigma: Float { sigmaDI.x }
    public var hasShadowEvidence: Bool { sampleCount.x > 0 }
}

/// Store-relative proxy handle (G.2); never an absolute file path.
public struct ProxyReference: Sendable, Codable, Hashable {
    public var index: Int
    public var timestamp: MediaTimestamp
    public var shotID: Int

    public init(index: Int, timestamp: MediaTimestamp, shotID: Int) {
        self.index = index
        self.timestamp = timestamp
        self.shotID = shotID
    }
}

/// Per-keyframe statistics (G.2).
public struct KeyframeStatistics: Sendable, Codable, Hashable {
    /// Proxy dimensions for `skinMask` (row-major 0/1).
    public static let skinMaskWidth = 256, skinMaskHeight = 144

    public var shotID: Int
    public var timestamp: MediaTimestamp
    /// Full-resolution D.3 percentiles of DI-encoded R, G, B and Y (all pixels).
    public var channelDI: [PercentileSummary]
    /// D.3 log2-headroom percentiles (R, G, B, Y), 256 bins on `[-16, 16]`.
    public var headroomLog2: [PercentileSummary]
    /// 256×144 row-major skin mask (0/1); all zero when disabled.
    public var skinMask: [UInt8]
    public var meanDI: Double
    public var oklabMean: SIMD3<Double>
    public var oklabCovariance: [Double]
    public var noise: NoiseProfile
    public var rgbSamples: [RGBSample]
    public var identityClipFraction: Double
    public var priors: SceneSemanticPriors
    public var skinMaskConfidence: Float
    public var proxyLumaDI: PercentileSummary
    public var fullResLumaDI: PercentileSummary
    public var proxyPixelCount: Int
    public var eligibleMidtonePixelCount: Int
    public var chromaVariance: Double
    public var shadesOfGray: SIMD3<Double>

    public init(shotID: Int, timestamp: MediaTimestamp, meanDI: Double, oklabMean: SIMD3<Double>, oklabCovariance: [Double],
                noise: NoiseProfile, rgbSamples: [RGBSample], identityClipFraction: Double, priors: SceneSemanticPriors,
                skinMaskConfidence: Float, proxyLumaDI: PercentileSummary, fullResLumaDI: PercentileSummary,
                proxyPixelCount: Int, eligibleMidtonePixelCount: Int, chromaVariance: Double, shadesOfGray: SIMD3<Double>,
                channelDI: [PercentileSummary] = Array(repeating: .empty, count: 4),
                headroomLog2: [PercentileSummary] = Array(repeating: .empty, count: 4),
                skinMask: [UInt8] = Array(repeating: 0, count: 256 * 144)) {
        self.shotID = shotID
        self.channelDI = channelDI
        self.headroomLog2 = headroomLog2
        self.skinMask = skinMask
        self.timestamp = timestamp
        self.meanDI = meanDI
        self.oklabMean = oklabMean
        self.oklabCovariance = oklabCovariance
        self.noise = noise
        self.rgbSamples = rgbSamples
        self.identityClipFraction = identityClipFraction
        self.priors = priors
        self.skinMaskConfidence = skinMaskConfidence
        self.proxyLumaDI = proxyLumaDI
        self.fullResLumaDI = fullResLumaDI
        self.proxyPixelCount = proxyPixelCount
        self.eligibleMidtonePixelCount = eligibleMidtonePixelCount
        self.chromaVariance = chromaVariance
        self.shadesOfGray = shadesOfGray
    }
}

public enum DiagnosticSeverity: String, Sendable, Codable, Hashable { case info, warning, error }

/// Diagnostic event with a registry code (G.2).
public struct Diagnostic: Sendable, Codable, Hashable {
    public var code: String
    public var severity: DiagnosticSeverity
    public var shotID: Int?
    public var timeSeconds: Double?
    public var message: String

    public init(code: String, severity: DiagnosticSeverity, shotID: Int? = nil, timeSeconds: Double? = nil, message: String) {
        self.code = code
        self.severity = severity
        self.shotID = shotID
        self.timeSeconds = timeSeconds
        self.message = message
    }

    /// Registry of allowed codes with fixed severities (G.2).
    public static let registry: [String: DiagnosticSeverity] = [
        "sdrFallbackUsed": .warning, "inputProfileOverridden": .info, "chromaSitingOverride": .warning,
        "dolbyVisionBaseLayerUsed": .info, "fastStridedMode": .warning, "noUsableAnalysisFrames": .warning,
        "emptyStatistic": .info, "missingNoiseEvidence": .info, "wbSolveFailed": .warning,
        "unknownVisionLabel": .info, "skinMaskDisabled": .info, "advisorUnavailable": .warning,
        "advisorInvalidResponse": .warning, "residualDomainFailure": .warning, "residualOutOfDomainBypass": .info,
        "lutClampedOutOfDomain": .warning, "residualLUTRemoved": .warning, "fallbackToBaseline": .warning,
        "fallbackToIdentity": .warning, "validationCoverage": .info, "maxCLLPolicy": .info,
        "encoderSettings": .info, "unavailableHardwarePath": .warning,
    ]

    /// Creates a diagnostic with the registry severity.
    public static func make(_ code: String, shotID: Int? = nil, time: Double? = nil, _ message: String) -> Diagnostic {
        precondition(registry[code] != nil, "Unknown diagnostic code \(code)")
        return Diagnostic(code: code, severity: registry[code]!, shotID: shotID, timeSeconds: time, message: message)
    }
}

public struct AnalysisDiagnostics: Sendable, Codable, Hashable {
    public var events: [Diagnostic]
    public var effectiveConfiguration: ColorPipelineConfiguration
    public var mode: AnalysisMode
    public var sourceSHA256: String
    public var evaluationsByShot: [Int: Int]
    /// Vision request revision used for skin/scene analysis, `nil` when Vision did not run.
    public var visionRevision: Int?
    /// Validated advisor responses, in request order.
    public var advisorResponses: [AdvisorResponse]

    public init(events: [Diagnostic], effectiveConfiguration: ColorPipelineConfiguration, mode: AnalysisMode,
                sourceSHA256: String, evaluationsByShot: [Int: Int], visionRevision: Int? = nil,
                advisorResponses: [AdvisorResponse] = []) {
        self.visionRevision = visionRevision
        self.advisorResponses = advisorResponses
        self.events = events
        self.effectiveConfiguration = effectiveConfiguration
        self.mode = mode
        self.sourceSHA256 = sourceSHA256
        self.evaluationsByShot = evaluationsByShot
    }
}

public struct ExportDiagnostics: Sendable, Codable, Hashable {
    public var events: [Diagnostic]
    public var frameCount: Int
    public var maxCLL: Int?
    public var maxFALL: Int?
    public var timelineSHA256: String
    public var effectiveConfiguration: ColorPipelineConfiguration

    public init(events: [Diagnostic], frameCount: Int, maxCLL: Int?, maxFALL: Int?, timelineSHA256: String,
                effectiveConfiguration: ColorPipelineConfiguration) {
        self.events = events
        self.frameCount = frameCount
        self.maxCLL = maxCLL
        self.maxFALL = maxFALL
        self.timelineSHA256 = timelineSHA256
        self.effectiveConfiguration = effectiveConfiguration
    }
}

/// How to interpret a reference asset, independent of the source (H.2).
public struct ReferenceInterpretation: Sendable, Codable, Hashable {
    public var inputProfile: ColorSpaceProfile?
    public var inputNormalization: InputNormalization
    public var inputChromaSiting: ChromaSiting?
    public var allowSDRFallback: Bool

    public init(inputProfile: ColorSpaceProfile? = nil, inputNormalization: InputNormalization = InputNormalization(),
                inputChromaSiting: ChromaSiting? = nil, allowSDRFallback: Bool = false) {
        self.inputProfile = inputProfile
        self.inputNormalization = inputNormalization
        self.inputChromaSiting = inputChromaSiting
        self.allowSDRFallback = allowSDRFallback
    }
}
