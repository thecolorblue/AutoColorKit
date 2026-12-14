import CryptoKit
import Foundation

/// Frozen per-keyframe validation evidence (H.2).
public struct ValidationEvidence: Sendable, Codable, Hashable {
    public var shotID: Int
    public var timeSeconds: Double
    public var sourcePTS: MediaTimestamp
    public var priors: SceneSemanticPriors
    public var exposureConfidence: Double
    public var whiteBalanceConfidence: Double

    public init(shotID: Int, timeSeconds: Double, sourcePTS: MediaTimestamp, priors: SceneSemanticPriors,
                exposureConfidence: Double, whiteBalanceConfidence: Double) {
        self.shotID = shotID
        self.timeSeconds = timeSeconds
        self.sourcePTS = sourcePTS
        self.priors = priors
        self.exposureConfidence = exposureConfidence
        self.whiteBalanceConfidence = whiteBalanceConfidence
    }
}

/// Per-shot residual LUT provenance (H.2).
public struct ResidualProvenance: Sendable, Codable, Hashable {
    public var schemaVersion: Int
    public var referenceSHA256: String
    public var lutSize: Int
    public var synthesisVersion: Int

    public init(schemaVersion: Int = 1, referenceSHA256: String, lutSize: Int, synthesisVersion: Int = 1) {
        self.schemaVersion = schemaVersion
        self.referenceSHA256 = referenceSHA256
        self.lutSize = lutSize
        self.synthesisVersion = synthesisVersion
    }

    package func validate() throws {
        guard schemaVersion == 1, synthesisVersion == 1 else {
            throw AutoColorError.invalidConfiguration("unsupported residual provenance version")
        }
        guard lutSize == 17 || lutSize == 33 else { throw AutoColorError.invalidConfiguration("residual lutSize must be 17 or 33") }
        guard Self.isHex64(referenceSHA256) else { throw AutoColorError.invalidConfiguration("residual referenceSHA256 must be 64 hex") }
    }

    package static func isHex64(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Provenance persisted with a timeline (H.2).
public struct TimelineProvenance: Sendable, Codable, Hashable {
    public var schemaVersion: Int
    public var sourceSHA256: String
    public var firstPTS: MediaTimestamp
    public var durationSeconds: Double
    public var inputProfile: ColorSpaceProfile
    public var inputNormalization: InputNormalization
    public var inputChromaSiting: ChromaSiting?
    public var referenceSHA256: String?
    public var referenceInterpretation: ReferenceInterpretation?
    public var evidence: [ValidationEvidence]

    public init(schemaVersion: Int = 1, sourceSHA256: String, firstPTS: MediaTimestamp = MediaTimestamp(value: 0, timescale: 600),
                durationSeconds: Double, inputProfile: ColorSpaceProfile, inputNormalization: InputNormalization,
                inputChromaSiting: ChromaSiting? = nil, referenceSHA256: String? = nil,
                referenceInterpretation: ReferenceInterpretation? = nil, evidence: [ValidationEvidence] = []) {
        self.schemaVersion = schemaVersion
        self.sourceSHA256 = sourceSHA256
        self.firstPTS = firstPTS
        self.durationSeconds = durationSeconds
        self.inputProfile = inputProfile
        self.inputNormalization = inputNormalization
        self.inputChromaSiting = inputChromaSiting
        self.referenceSHA256 = referenceSHA256
        self.referenceInterpretation = referenceInterpretation
        self.evidence = evidence
    }

    package func validate() throws {
        guard schemaVersion == 1 else { throw AutoColorError.invalidConfiguration("unsupported provenance schemaVersion \(schemaVersion)") }
        guard durationSeconds.isFinite, durationSeconds > 0 else { throw AutoColorError.invalidConfiguration("provenance duration must be positive") }
        guard firstPTS.timescale > 0 else { throw AutoColorError.invalidConfiguration("firstPTS timescale must be positive") }
        if (referenceSHA256 == nil) != (referenceInterpretation == nil) {
            throw AutoColorError.invalidConfiguration("referenceSHA256 and referenceInterpretation must be set together")
        }
        for e in evidence {
            guard e.timeSeconds.isFinite, e.exposureConfidence.isFinite, e.whiteBalanceConfidence.isFinite,
                  (0...1).contains(e.exposureConfidence), (0...1).contains(e.whiteBalanceConfidence) else {
                throw AutoColorError.invalidConfiguration("invalid validation evidence")
            }
        }
    }
}

/// G.3 residual fingerprint object and H.4 deterministic residual IDs.
public enum ResidualFingerprint {
    /// Literal G.7 synthesis constants included in the fingerprint.
    struct Synthesis: Codable {
        var lutSize: Int
        var seed = "5a17c0107e570001"
        var samples = 4096
        var iterations = 20
        var projections = 64
        var stepSize = 0.25
        var rbfSigma = 0.04
        var smoothingLambda = 0.15
        var smoothingPasses = 3
    }

    struct Object: Codable {
        var schemaVersion = 1
        var sourceSHA256: String
        var shotID: Int
        var keyframes: [GradeKeyframe]
        var inputProfile: ColorSpaceProfile
        var inputNormalization: InputNormalization
        var userLookLUT: LUTAssetReference?
        var referenceSHA256: String
        var referenceInterpretation: ReferenceInterpretation
        var synthesis: Synthesis
    }

    /// SHA-256 (lowercase hex) of the canonical JSON G.3 fingerprint object.
    public static func compute(sourceSHA256: String, shotID: Int, keyframes: [GradeKeyframe], inputProfile: ColorSpaceProfile,
                               inputNormalization: InputNormalization, userLookLUT: LUTAssetReference?,
                               referenceSHA256: String, referenceInterpretation: ReferenceInterpretation, lutSize: Int) throws -> String {
        let shotKFs = keyframes.filter { $0.shotID == shotID }.sorted { $0.timeSeconds < $1.timeSeconds }
        let o = Object(sourceSHA256: sourceSHA256, shotID: shotID, keyframes: shotKFs, inputProfile: inputProfile,
                       inputNormalization: inputNormalization, userLookLUT: userLookLUT, referenceSHA256: referenceSHA256,
                       referenceInterpretation: referenceInterpretation, synthesis: Synthesis(lutSize: lutSize))
        return Hashing.sha256Hex(try CanonicalJSONEncoder().encode(o))
    }

    /// Recomputes a shot's fingerprint from the timeline's persisted provenance.
    public static func compute(timeline: GradeTimeline, shotID: Int, userLookLUT: LUTAssetReference?) throws -> String {
        let p = timeline.provenance
        guard let rp = timeline.residualProvenance[shotID], let refInterp = p.referenceInterpretation else {
            throw AutoColorError.invalidConfiguration("shot \(shotID) has no residual provenance")
        }
        return try compute(sourceSHA256: p.sourceSHA256, shotID: shotID, keyframes: timeline.keyframes, inputProfile: p.inputProfile,
                           inputNormalization: p.inputNormalization, userLookLUT: userLookLUT, referenceSHA256: rp.referenceSHA256,
                           referenceInterpretation: refInterp, lutSize: rp.lutSize)
    }

    /// H.4 deterministic UUID (v8-like) from a 64-hex fingerprint.
    public static func residualID(fingerprint: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data("AutoColorKit/residual/v1/\(fingerprint)".utf8)))
        var b = Array(digest.prefix(16))
        b[6] = (b[6] & 0x0f) | 0x80
        b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
