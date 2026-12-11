import AutoColorCore
import Foundation

/// Advisor capability declaration (G.2).
public struct AdvisorCapabilities: Sendable, Codable, Hashable {
    public var supportsImages: Bool
    public init(supportsImages: Bool) { self.supportsImages = supportsImages }
}

public struct AdvisorTelemetry: Sendable, Codable, Hashable {
    public var p10DI: Float, p50DI: Float, p90DI: Float
    public var castOklab: [Float]
    public var shadowNoise: Float, clipFraction: Float
    public var visionPriors: SceneSemanticPriors
}

public struct AdvisorRequest: Sendable, Codable, Hashable {
    public var schemaVersion: Int
    public var requestKind: String
    public var shotId: Int
    public var telemetry: AdvisorTelemetry
    public var baselineGrade: GradeParameters
    public var contactSheetJPEG: String?
}

public struct AdvisorDeltas: Sendable, Codable, Hashable {
    public var exposure: Float?, temperature: Float?, tint: Float?, contrast: Float?, shadows: Float?, highlights: Float?, saturation: Float?
}

public struct AdvisorResponse: Sendable, Codable, Hashable {
    public var schemaVersion: Int
    public var sceneType: String
    public var darknessIntent: Float, coloredLightIntent: Float, highKeyIntent: Float
    public var exposureEvidenceConfidence: Float, illuminantEvidenceConfidence: Float, confidence: Float
    public var suggestedDeltas: AdvisorDeltas
    public var rationale: String

    /// E.3 range validation.
    public func validate() throws {
        let unit = [darknessIntent, coloredLightIntent, highKeyIntent, exposureEvidenceConfidence, illuminantEvidenceConfidence, confidence]
        guard schemaVersion == 1, unit.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw AutoColorError.validationFailed("advisor response out of range")
        }
    }
}

/// Semantic advisor protocol (B.2, E.3). Advice is optional and never required for correction.
public protocol ColorAdvisorProvider: Sendable {
    var capabilities: AdvisorCapabilities { get }
    func advise(_ request: AdvisorRequest) async throws -> AdvisorResponse
}
