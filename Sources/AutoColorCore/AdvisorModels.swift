import Foundation

/// Advisor capability declaration (G.2).
public struct AdvisorCapabilities: Sendable, Codable, Hashable {
    public var supportsImages: Bool
    public init(supportsImages: Bool) { self.supportsImages = supportsImages }
}

/// The seven E.3 telemetry fields plus Vision priors.
public struct AdvisorTelemetry: Sendable, Codable, Hashable {
    public var p10DI: Float
    public var p50DI: Float
    public var p90DI: Float
    public var castOklab: [Float]
    public var shadowNoise: Float
    public var clipFraction: Float
    public var visionPriors: SceneSemanticPriors

    public init(p10DI: Float, p50DI: Float, p90DI: Float, castOklab: [Float], shadowNoise: Float, clipFraction: Float,
                visionPriors: SceneSemanticPriors) {
        self.p10DI = p10DI
        self.p50DI = p50DI
        self.p90DI = p90DI
        self.castOklab = castOklab
        self.shadowNoise = shadowNoise
        self.clipFraction = clipFraction
        self.visionPriors = visionPriors
    }

    public func validate() throws {
        let v = [p10DI, p50DI, p90DI, shadowNoise, clipFraction] + castOklab
        guard castOklab.count == 2, v.allSatisfy(\.isFinite) else {
            throw AutoColorError.validationFailed("advisor telemetry must be finite with a 2-element cast")
        }
    }
}

/// E.3 request.
public struct AdvisorRequest: Sendable, Codable, Hashable {
    public var schemaVersion: Int
    public var requestKind: String
    public var shotId: Int
    public var telemetry: AdvisorTelemetry
    public var baselineGrade: GradeParameters
    public var contactSheetJPEG: String?

    public init(schemaVersion: Int = 1, requestKind: String, shotId: Int, telemetry: AdvisorTelemetry,
                baselineGrade: GradeParameters, contactSheetJPEG: String? = nil) {
        self.schemaVersion = schemaVersion
        self.requestKind = requestKind
        self.shotId = shotId
        self.telemetry = telemetry
        self.baselineGrade = baselineGrade
        self.contactSheetJPEG = contactSheetJPEG
    }

    public func validate() throws {
        guard schemaVersion == 1 else { throw AutoColorError.validationFailed("advisor request schemaVersion must be 1") }
        guard requestKind == "initial" || requestKind == "critique" else {
            throw AutoColorError.validationFailed("requestKind must be initial or critique")
        }
        try telemetry.validate()
        try baselineGrade.validate()
    }
}

/// E.3 bounded suggestion deltas (all optional).
public struct AdvisorDeltas: Sendable, Codable, Hashable {
    public var exposure: Float?
    public var temperature: Float?
    public var tint: Float?
    public var contrast: Float?
    public var shadows: Float?
    public var highlights: Float?
    public var saturation: Float?

    public init(exposure: Float? = nil, temperature: Float? = nil, tint: Float? = nil, contrast: Float? = nil,
                shadows: Float? = nil, highlights: Float? = nil, saturation: Float? = nil) {
        self.exposure = exposure
        self.temperature = temperature
        self.tint = tint
        self.contrast = contrast
        self.shadows = shadows
        self.highlights = highlights
        self.saturation = saturation
    }

    package var all: [Float?] { [exposure, temperature, tint, contrast, shadows, highlights, saturation] }
}

/// E.3 response.
public struct AdvisorResponse: Sendable, Codable, Hashable {
    public static let maxRationaleScalars = 2048

    public var schemaVersion: Int
    public var sceneType: String
    public var darknessIntent: Float
    public var coloredLightIntent: Float
    public var highKeyIntent: Float
    public var exposureEvidenceConfidence: Float
    public var illuminantEvidenceConfidence: Float
    public var confidence: Float
    public var suggestedDeltas: AdvisorDeltas
    public var rationale: String

    public init(schemaVersion: Int = 1, sceneType: String, darknessIntent: Float, coloredLightIntent: Float,
                highKeyIntent: Float, exposureEvidenceConfidence: Float, illuminantEvidenceConfidence: Float,
                confidence: Float, suggestedDeltas: AdvisorDeltas = AdvisorDeltas(), rationale: String = "") {
        self.schemaVersion = schemaVersion
        self.sceneType = sceneType
        self.darknessIntent = darknessIntent
        self.coloredLightIntent = coloredLightIntent
        self.highKeyIntent = highKeyIntent
        self.exposureEvidenceConfidence = exposureEvidenceConfidence
        self.illuminantEvidenceConfidence = illuminantEvidenceConfidence
        self.confidence = confidence
        self.suggestedDeltas = suggestedDeltas
        self.rationale = rationale
    }

    /// E.3 validation: version, finite `[0,1]` fields, finite deltas, rationale length.
    public func validate() throws {
        let unit = [darknessIntent, coloredLightIntent, highKeyIntent, exposureEvidenceConfidence, illuminantEvidenceConfidence, confidence]
        guard schemaVersion == 1 else { throw AutoColorError.validationFailed("advisor response schemaVersion must be 1") }
        guard unit.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw AutoColorError.validationFailed("advisor response field out of [0,1]")
        }
        guard suggestedDeltas.all.allSatisfy({ $0?.isFinite ?? true }) else {
            throw AutoColorError.validationFailed("advisor deltas must be finite")
        }
        guard rationale.unicodeScalars.count <= Self.maxRationaleScalars else {
            throw AutoColorError.validationFailed("advisor rationale exceeds \(Self.maxRationaleScalars) scalars")
        }
    }

    /// Strict decode (unknown keys rejected) followed by `validate()`.
    public static func decodeStrict(_ data: Data) throws -> AdvisorResponse {
        let r = try StrictJSONDecoding.decode(AdvisorResponse.self, from: data, supportedSchemaVersions: [1])
        try r.validate()
        return r
    }

    /// Priors carried by this response.
    public var priors: SceneSemanticPriors {
        SceneSemanticPriors(darknessIntent: darknessIntent, coloredLightIntent: coloredLightIntent, highKeyIntent: highKeyIntent,
                            exposureEvidenceConfidence: exposureEvidenceConfidence,
                            illuminantEvidenceConfidence: illuminantEvidenceConfidence)
    }
}
