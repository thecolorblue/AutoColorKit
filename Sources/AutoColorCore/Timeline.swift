import Foundation

public enum BoundaryKind: String, Sendable, Codable, Hashable { case hardCut, dissolve }

/// Half-open shot interval (G.2).
public struct ShotRange: Sendable, Codable, Hashable {
    public var id: Int
    public var startSeconds: Double
    public var endSeconds: Double

    public init(id: Int, startSeconds: Double, endSeconds: Double) {
        self.id = id
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

public struct ShotBoundary: Sendable, Codable, Hashable {
    public var kind: BoundaryKind
    public var startSeconds: Double
    public var endSeconds: Double
    public var outgoingShotID: Int
    public var incomingShotID: Int

    public init(kind: BoundaryKind, startSeconds: Double, endSeconds: Double, outgoingShotID: Int, incomingShotID: Int) {
        self.kind = kind
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.outgoingShotID = outgoingShotID
        self.incomingShotID = incomingShotID
    }
}

public struct GradeKeyframe: Sendable, Codable, Hashable {
    public var shotID: Int
    public var timeSeconds: Double
    public var parameters: GradeParameters

    public init(shotID: Int, timeSeconds: Double, parameters: GradeParameters) {
        self.shotID = shotID
        self.timeSeconds = timeSeconds
        self.parameters = parameters
    }
}

public struct FrameRenderState: Sendable, Codable, Hashable {
    public var parameters: GradeParameters
    public var leftResidualLUT: UUID?
    public var rightResidualLUT: UUID?
    public var residualMix: Float
    public var shotID: Int

    public init(parameters: GradeParameters, leftResidualLUT: UUID?, rightResidualLUT: UUID?, residualMix: Float, shotID: Int) {
        self.parameters = parameters
        self.leftResidualLUT = leftResidualLUT
        self.rightResidualLUT = rightResidualLUT
        self.residualMix = residualMix
        self.shotID = shotID
    }
}

/// Editable per-shot keyframed grade (B.2, G.3).
public struct GradeTimeline: Sendable, Codable, Hashable {
    public var schemaVersion: Int
    public var keyframes: [GradeKeyframe]
    public var shotBoundaries: [ShotBoundary]
    public var shots: [ShotRange]
    public var residualLUTs: [UUID: LUTAssetReference]
    public var shotResidualLUTMap: [Int: UUID]
    public var residualGradeFingerprints: [Int: String]
    public var provenance: TimelineProvenance
    public var residualProvenance: [Int: ResidualProvenance]

    /// H.2 resource caps.
    public static let maxShots = 100_000
    public static let maxKeyframes = 1_000_000

    public init(schemaVersion: Int = 1, keyframes: [GradeKeyframe], shotBoundaries: [ShotBoundary], shots: [ShotRange],
                residualLUTs: [UUID: LUTAssetReference] = [:], shotResidualLUTMap: [Int: UUID] = [:],
                residualGradeFingerprints: [Int: String] = [:], provenance: TimelineProvenance,
                residualProvenance: [Int: ResidualProvenance] = [:]) {
        self.schemaVersion = schemaVersion
        self.keyframes = keyframes
        self.shotBoundaries = shotBoundaries
        self.shots = shots
        self.residualLUTs = residualLUTs
        self.shotResidualLUTMap = shotResidualLUTMap
        self.residualGradeFingerprints = residualGradeFingerprints
        self.provenance = provenance
        self.residualProvenance = residualProvenance
    }

    public var durationSeconds: Double { provenance.durationSeconds }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, keyframes, shotBoundaries, shots, residualLUTs, shotResidualLUTMap, residualGradeFingerprints, provenance, residualProvenance
    }

    public init(from decoder: Decoder) throws {
        try StrictKeys.check(decoder, allowed: CodingKeys.self)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .schemaVersion)
        guard version == 1 else { throw AutoColorError.invalidConfiguration("unsupported timeline schemaVersion \(version)") }
        schemaVersion = version
        keyframes = try c.decode([GradeKeyframe].self, forKey: .keyframes)
        shotBoundaries = try c.decode([ShotBoundary].self, forKey: .shotBoundaries)
        shots = try c.decode([ShotRange].self, forKey: .shots)
        let luts = try c.decode([String: LUTAssetReference].self, forKey: .residualLUTs)
        residualLUTs = Dictionary(uniqueKeysWithValues: try luts.map { k, v in
            guard let id = UUID(uuidString: k) else { throw AutoColorError.invalidConfiguration("bad UUID key") }
            return (id, v)
        })
        let map = try c.decode([String: String].self, forKey: .shotResidualLUTMap)
        shotResidualLUTMap = Dictionary(uniqueKeysWithValues: try map.map { k, v in
            guard let s = Int(k), let id = UUID(uuidString: v) else { throw AutoColorError.invalidConfiguration("bad residual map") }
            return (s, id)
        })
        let fp = try c.decode([String: String].self, forKey: .residualGradeFingerprints)
        residualGradeFingerprints = Dictionary(uniqueKeysWithValues: try fp.map { k, v in
            guard let s = Int(k) else { throw AutoColorError.invalidConfiguration("bad fingerprint key") }
            return (s, v)
        })
        provenance = try c.decode(TimelineProvenance.self, forKey: .provenance)
        let rp = try c.decode([String: ResidualProvenance].self, forKey: .residualProvenance)
        residualProvenance = Dictionary(uniqueKeysWithValues: try rp.map { k, v in
            guard let s = Int(k) else { throw AutoColorError.invalidConfiguration("bad residual provenance key") }
            return (s, v)
        })
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(keyframes, forKey: .keyframes)
        try c.encode(shotBoundaries, forKey: .shotBoundaries)
        try c.encode(shots, forKey: .shots)
        try c.encode(Dictionary(uniqueKeysWithValues: residualLUTs.map { ($0.key.uuidString.lowercased(), $0.value) }), forKey: .residualLUTs)
        try c.encode(Dictionary(uniqueKeysWithValues: shotResidualLUTMap.map { (String($0.key), $0.value.uuidString.lowercased()) }), forKey: .shotResidualLUTMap)
        try c.encode(Dictionary(uniqueKeysWithValues: residualGradeFingerprints.map { (String($0.key), $0.value) }), forKey: .residualGradeFingerprints)
        try c.encode(provenance, forKey: .provenance)
        try c.encode(Dictionary(uniqueKeysWithValues: residualProvenance.map { (String($0.key), $0.value) }), forKey: .residualProvenance)
    }

    /// Structural validation (G.2/G.3).
    public func validate() throws {
        guard schemaVersion == 1 else { throw AutoColorError.invalidConfiguration("unsupported schemaVersion") }
        guard shots.count <= Self.maxShots, keyframes.count <= Self.maxKeyframes else {
            throw AutoColorError.memoryBudgetExceeded("timeline exceeds \(Self.maxShots) shots or \(Self.maxKeyframes) keyframes")
        }
        guard !shots.isEmpty, durationSeconds > 0, durationSeconds.isFinite else {
            throw AutoColorError.invalidConfiguration("timeline must have shots and positive duration")
        }
        try provenance.validate()
        // Complete [0, duration) coverage by contiguous shots.
        guard shots[0].startSeconds == 0, abs(shots[shots.count - 1].endSeconds - durationSeconds) <= 1e-9 else {
            throw AutoColorError.invalidConfiguration("shots must cover [0, duration)")
        }
        for (a, b) in zip(shots, shots.dropFirst()) where abs(a.endSeconds - b.startSeconds) > 1e-9 {
            // A gap is allowed only when exactly covered by a baked dissolve between the two shots.
            let bridged = shotBoundaries.contains {
                $0.kind == .dissolve && $0.outgoingShotID == a.id && $0.incomingShotID == b.id
                    && abs($0.startSeconds - a.endSeconds) <= 1e-9 && abs($0.endSeconds - b.startSeconds) <= 1e-9
            }
            if bridged { continue }
            throw AutoColorError.invalidConfiguration("shots \(a.id) and \(b.id) leave a gap or overlap")
        }
        // Residual map, fingerprints and provenance are 1:1 (H.2).
        let mapShots = Set(shotResidualLUTMap.keys)
        guard mapShots == Set(residualGradeFingerprints.keys), mapShots == Set(residualProvenance.keys) else {
            throw AutoColorError.invalidConfiguration("residual map, fingerprints and provenance must cover the same shots")
        }
        for (_, rp) in residualProvenance {
            try rp.validate()
            guard rp.referenceSHA256 == provenance.referenceSHA256 else {
                throw AutoColorError.invalidConfiguration("residual reference hash differs from timeline provenance")
            }
        }
        for e in provenance.evidence where e.shotID < 0 || e.shotID >= shots.count {
            throw AutoColorError.invalidConfiguration("evidence references unknown shot")
        }
        for (i, s) in shots.enumerated() {
            guard s.id == i, s.startSeconds < s.endSeconds else { throw AutoColorError.invalidConfiguration("invalid shot \(i)") }
            let kfs = keyframes.filter { $0.shotID == s.id }
            guard !kfs.isEmpty else { throw AutoColorError.invalidConfiguration("shot \(i) has no keyframes") }
            for (a, b) in zip(kfs, kfs.dropFirst()) where !(a.timeSeconds < b.timeSeconds) {
                throw AutoColorError.invalidConfiguration("keyframe times in shot \(i) must be strictly increasing")
            }
        }
        for k in keyframes {
            guard k.shotID >= 0, k.shotID < shots.count else { throw AutoColorError.invalidConfiguration("keyframe references unknown shot") }
            try k.parameters.validate()
        }
        for (shot, id) in shotResidualLUTMap where residualLUTs[id] == nil || shot >= shots.count {
            throw AutoColorError.invalidConfiguration("residual map references missing LUT or shot")
        }
    }

    private func keyframes(of shot: Int) -> [GradeKeyframe] {
        keyframes.filter { $0.shotID == shot }.sorted { $0.timeSeconds < $1.timeSeconds }
    }

    private func interpolate(in shot: Int, at t: Double) -> GradeParameters {
        let kfs = keyframes(of: shot)
        guard let first = kfs.first, let last = kfs.last else { return .identity }
        if t <= first.timeSeconds { return first.parameters }
        if t >= last.timeSeconds { return last.parameters }
        for (a, b) in zip(kfs, kfs.dropFirst()) where t >= a.timeSeconds && t <= b.timeSeconds {
            let u = Float((t - a.timeSeconds) / (b.timeSeconds - a.timeSeconds))
            return a.parameters.interpolated(to: b.parameters, t: u)
        }
        return last.parameters
    }

    /// Full per-frame render state (G.3).
    public func renderState(at t: Double) throws -> FrameRenderState {
        guard t.isFinite, t >= 0, t <= durationSeconds else {
            throw AutoColorError.invalidConfiguration("time \(t) outside [0, \(durationSeconds)]")
        }
        for b in shotBoundaries where b.kind == .dissolve && t >= b.startSeconds && t < b.endSeconds {
            let u = Float((t - b.startSeconds) / (b.endSeconds - b.startSeconds))
            let out = keyframes(of: b.outgoingShotID).last?.parameters ?? .identity
            let inc = keyframes(of: b.incomingShotID).first?.parameters ?? .identity
            return FrameRenderState(parameters: out.interpolated(to: inc, t: u),
                                    leftResidualLUT: shotResidualLUTMap[b.outgoingShotID],
                                    rightResidualLUT: shotResidualLUTMap[b.incomingShotID],
                                    residualMix: u, shotID: b.incomingShotID)
        }
        let shot = shots.last(where: { t >= $0.startSeconds && t < $0.endSeconds })
            ?? (t >= durationSeconds ? shots.last : shots.last(where: { $0.startSeconds <= t }) ?? shots.first)!
        let lut = shotResidualLUTMap[shot.id]
        return FrameRenderState(parameters: interpolate(in: shot.id, at: t), leftResidualLUT: lut,
                                rightResidualLUT: lut, residualMix: 0, shotID: shot.id)
    }

    /// Convenience inspection of primaries only.
    public func evaluate(at t: Double) throws -> GradeParameters { try renderState(at: t).parameters }

    /// Whether every primary and residual is constant (G.3 `exportLUT(at:nil)`).
    public var isStatic: Bool {
        guard let p = keyframes.first?.parameters else { return true }
        let constantParams = keyframes.allSatisfy { $0.parameters == p }
        let ids = Set(shots.map { shotResidualLUTMap[$0.id] })
        return constantParams && ids.count <= 1 && !shotBoundaries.contains { $0.kind == .dissolve }
    }

    /// Returns a single-shot timeline with the given grade (useful for manual or constant grades).
    public static func constant(_ p: GradeParameters, provenance: TimelineProvenance) -> GradeTimeline {
        GradeTimeline(keyframes: [GradeKeyframe(shotID: 0, timeSeconds: 0, parameters: p)], shotBoundaries: [],
                      shots: [ShotRange(id: 0, startSeconds: 0, endSeconds: provenance.durationSeconds)], provenance: provenance)
    }
}
