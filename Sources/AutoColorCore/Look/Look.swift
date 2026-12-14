import Foundation
import simd

/// Descriptive, non-rendering look metadata.
public struct LookMetadata: Sendable, Hashable, Codable {
    public var description: String?
    public var creator: String?
    public var tags: [String]
    /// Inclusive start / exclusive end frame range (HDR10+ scenes, per-shot looks).
    public var frameRange: FrameRange?
    /// Free-form string attributes (format-specific extras such as CDL `id`s).
    public var attributes: [String: String]

    public init(description: String? = nil, creator: String? = nil, tags: [String] = [], frameRange: FrameRange? = nil,
                attributes: [String: String] = [:]) {
        self.description = description
        self.creator = creator
        self.tags = tags
        self.frameRange = frameRange
        self.attributes = attributes
    }

    public struct FrameRange: Sendable, Hashable, Codable {
        public var start: Int
        public var end: Int
        public init(start: Int, end: Int) {
            self.start = start
            self.end = end
        }
    }
}

/// Canonical stateless look: an ordered list of per-pixel operations between two explicit color spaces
/// (Update Plan §3.1). A pure value; every method returns a new `Look`.
public struct Look: Sendable, Hashable, Codable {
    public static let schemaVersion = 1
    public static let supportedSchemaVersions: Set<Int> = [1]

    public var schemaVersion: Int
    public var id: String?
    public var name: String?
    public var inputSpace: ColorSpace
    public var outputSpace: ColorSpace
    public var operations: [ColorOperation]
    public var metadata: LookMetadata

    public init(id: String? = nil, name: String? = nil, inputSpace: ColorSpace, outputSpace: ColorSpace,
                operations: [ColorOperation], metadata: LookMetadata = LookMetadata()) {
        schemaVersion = Self.schemaVersion
        self.id = id
        self.name = name
        self.inputSpace = inputSpace
        self.outputSpace = outputSpace
        self.operations = operations
        self.metadata = metadata
    }

    /// The identity look in a space.
    public static func identity(_ space: ColorSpace) -> Look {
        Look(inputSpace: space, outputSpace: space, operations: [])
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, id, name, inputSpace, outputSpace, operations, metadata
    }

    public init(from decoder: Decoder) throws {
        try StrictKeys.check(decoder, allowed: CodingKeys.self)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let v = try c.decode(Int.self, forKey: .schemaVersion)
        guard Self.supportedSchemaVersions.contains(v) else { throw LookError.schemaVersion(v) }
        schemaVersion = Self.schemaVersion
        id = try c.decodeIfPresent(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        inputSpace = try c.decode(ColorSpace.self, forKey: .inputSpace)
        outputSpace = try c.decode(ColorSpace.self, forKey: .outputSpace)
        operations = try c.decode([ColorOperation].self, forKey: .operations)
        metadata = try c.decode(LookMetadata.self, forKey: .metadata)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .schemaVersion)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(inputSpace, forKey: .inputSpace)
        try c.encode(outputSpace, forKey: .outputSpace)
        try c.encode(operations, forKey: .operations)
        try c.encode(metadata, forKey: .metadata)
    }

    // MARK: Output-transform semantics (H.3)

    /// True when the look renders for a display: display-referred output or any non-bypass tone map.
    public var containsOutputTransform: Bool {
        outputSpace.referred == .display || Self.containsToneMap(operations)
    }

    static func containsToneMap(_ ops: [ColorOperation]) -> Bool {
        ops.contains {
            switch $0 {
            case .toneMap(let t): return t.isOutputTransform
            case .blend(let b): return containsToneMap(b.a) || containsToneMap(b.b)
            default: return false
            }
        }
    }

    // MARK: Evaluation

    /// Evaluates the look on one encoded RGB value (CPU Double reference; the GPU path matches it within F.1).
    public func evaluate(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        PreparedChain(operations).apply(SIMD3<Double>(rgb)).float
    }

    /// Evaluates many values, preparing the chain once.
    public func evaluate(_ rgb: [SIMD3<Float>]) -> [SIMD3<Float>] {
        let chain = PreparedChain(operations)
        return rgb.map { chain.apply(SIMD3<Double>($0)).float }
    }

    package func evaluateDouble(_ rgb: Vec3) -> Vec3 { PreparedChain(operations).apply(rgb) }

    package var prepared: PreparedChain { PreparedChain(operations) }

    // MARK: Composition

    /// `self` followed by `next`. Inserts `ColorSpace.conversion` when `outputSpace != next.inputSpace`, so it
    /// throws `.toneMappingRequired` under the same rule.
    public func then(_ next: Look, options: ConversionOptions = ConversionOptions()) throws -> Look {
        let bridge = outputSpace == next.inputSpace ? [] : try ColorSpace.conversion(from: outputSpace, to: next.inputSpace, options: options)
        var l = Look(id: nil, name: [name, next.name].compactMap { $0 }.joined(separator: " → ").nilIfEmpty,
                     inputSpace: inputSpace, outputSpace: next.outputSpace, operations: operations + bridge + next.operations)
        l.metadata.tags = metadata.tags + next.metadata.tags.filter { !metadata.tags.contains($0) }
        return l
    }

    /// Removes identity operations, collapses nested trivial blends, merges adjacent affine operations and cancels
    /// inverse transfer/gamut pairs. The result evaluates identically (up to Float rounding of merged matrices).
    public func simplified() -> Look {
        var l = self
        l.operations = Self.simplify(operations)
        return l
    }

    static func simplify(_ ops: [ColorOperation]) -> [ColorOperation] {
        var out = [ColorOperation]()
        for op in ops {
            var o = op
            if case .blend(var b) = op {
                b.a = simplify(b.a)
                b.b = simplify(b.b)
                if b.amount == 0 { out.append(contentsOf: b.a); continue }
                if b.amount == 1 { out.append(contentsOf: b.b); continue }
                if b.a == b.b { out.append(contentsOf: b.a); continue }
                o = .blend(b)
            }
            if o.isIdentity { continue }
            if let last = out.last, let merged = merge(last, o) {
                out.removeLast()
                if let m = merged.first, !m.isIdentity { out.append(m) }
                continue
            }
            out.append(o)
        }
        return out
    }

    /// Merges two adjacent ops. Returns `[]` when they cancel, `[merged]` when combined, `nil` when not mergeable.
    static func merge(_ a: ColorOperation, _ b: ColorOperation) -> [ColorOperation]? {
        switch (a, b) {
        case (.exposure(let x), .exposure(let y)): return [.exposure(stops: x + y)]
        case (.transfer(let c1, let d1), .transfer(let c2, let d2)) where c1.normalized == c2.normalized && d1 == .decode && d2 == .encode:
            return []
        case (.transfer(let c1, let d1), .transfer(let c2, let d2))
            where c1.normalized == c2.normalized && d1 == .encode && d2 == .decode && !c1.isHDR:
            return []
        case (.gamut(let f1, let t1, let a1), .gamut(let f2, let t2, let a2)) where a1 == a2 && t1 == f2:
            return f1 == t2 ? [] : [.gamut(from: f1, to: t2, adaptation: a1)]
        case (.matrix, .matrix), (.matrix, .exposure), (.exposure, .matrix):
            guard let (m1, o1) = affine(a), let (m2, o2) = affine(b) else { return nil }
            return [.matrix(Matrix3x4(linear: m2 * m1, offset: m2 * o1 + o2))]
        default: return nil
        }
    }

    static func affine(_ op: ColorOperation) -> (Mat3, Vec3)? {
        switch op {
        case .matrix(let m): return (m.linear, m.offset)
        case .exposure(let s): return (Mat3.identity3 * exp2(Double(s)), .zero)
        default: return nil
        }
    }

    // MARK: Validation

    /// Structural and semantic checks. Returns warnings instead of throwing so hosts can surface all of them.
    public func validate() -> [LookWarning] {
        var w = [LookWarning]()
        if schemaVersion != Self.schemaVersion { w.append(LookWarning(code: "schemaVersion", message: "unsupported schemaVersion \(schemaVersion)")) }
        do { try inputSpace.validate(); try outputSpace.validate() } catch {
            w.append(LookWarning(code: "invalidColorSpace", message: error.localizedDescription))
        }
        var space: (Primaries, TransferCurve)? = (inputSpace.primaries, inputSpace.transfer.normalized)
        validateChain(operations, space: &space, warnings: &w, path: "operations")
        if Self.containsToneMap(operations) && outputSpace.referred == .scene {
            w.append(LookWarning(code: "toneMapIntoSceneSpace", message: "tone mapping present but outputSpace is scene-referred"))
        }
        if let end = space, end.0 != outputSpace.primaries || end.1 != outputSpace.transfer.normalized {
            w.append(LookWarning(code: "outputSpaceMismatch", message: "operations do not end in the declared outputSpace encoding"))
        }
        let stats = Self.gpuStats(operations)
        if stats.analytic > 16 { w.append(LookWarning(code: "gpuBaked", message: "more than 16 operations; the GPU compiles a baked LUT")) }
        if stats.sampled > 2 { w.append(LookWarning(code: "gpuBaked", message: "more than 2 sampled operations; the GPU compiles a baked LUT")) }
        return w
    }

    private func validateChain(_ ops: [ColorOperation], space: inout (Primaries, TransferCurve)?, warnings w: inout [LookWarning], path: String) {
        let dwgDI: (Primaries, TransferCurve) = (.dwg, .standard(.davinciIntermediate))
        let dwgLin: (Primaries, TransferCurve) = (.dwg, .linear)
        for (i, op) in ops.enumerated() {
            let here = "\(path)[\(i)]"
            do { try op.validate() } catch {
                w.append(LookWarning(code: "invalidOperation", message: "\(here): \(error.localizedDescription)"))
            }
            switch op {
            case .transfer(let c, let d):
                if let s = space {
                    if d == .decode && s.1 != c.normalized {
                        w.append(LookWarning(code: "transferMismatch", message: "\(here): decoding \(c) from \(s.1)"))
                    }
                    if d == .encode && !s.1.isLinear {
                        w.append(LookWarning(code: "transferMismatch", message: "\(here): encoding non-linear values"))
                    }
                }
                space = space.map { ($0.0, d == .decode ? .linear : c.normalized) }
            case .gamut(let f, let t, _):
                if let s = space, s.0 != f { w.append(LookWarning(code: "gamutMismatch", message: "\(here): gamut from \(f) applied to \(s.0)")) }
                space = space.map { (t, $0.1) }
            case .primaryGrade, .filmFade, .splitTone, .hueShaping:
                if let s = space, !(s.0 == dwgDI.0 && s.1 == dwgDI.1) {
                    w.append(LookWarning(code: "requiresDWGDI", message: "\(here): \(op.tag) expects DWG/DI input"))
                }
            case .whiteBalance, .toneMap:
                if let s = space, !(s.0 == dwgLin.0 && s.1.isLinear) {
                    w.append(LookWarning(code: "requiresLinearDWG", message: "\(here): \(op.tag) expects linear DWG input"))
                }
            case .blend(let b):
                var sa = space, sb = space
                validateChain(b.a, space: &sa, warnings: &w, path: "\(here).a")
                validateChain(b.b, space: &sb, warnings: &w, path: "\(here).b")
                if sa.map({ "\($0)" }) != sb.map({ "\($0)" }) {
                    w.append(LookWarning(code: "blendSpaceMismatch", message: "\(here): blend branches end in different spaces"))
                }
                space = sa
            case .lut1D, .lut3D, .matrix, .log, .range:
                // Sampled and generic ops change the encoding in ways we cannot track; stop space tracking.
                if case .range = op { continue }
                space = nil
            default: continue
            }
        }
    }

    static func gpuStats(_ ops: [ColorOperation]) -> (analytic: Int, sampled: Int) {
        var a = 0, s = 0
        for op in ops {
            switch op {
            case .blend(let b):
                let x = gpuStats(b.a), y = gpuStats(b.b)
                a += 3 + x.analytic + y.analytic
                s += x.sampled + y.sampled
            case .lut1D, .lut3D:
                a += 1
                s += 1
            default: a += 1
            }
        }
        return (a, s)
    }

    // MARK: Baking

    /// Bakes the whole chain into one shaper + 3D LUT and reports the approximation error.
    ///
    /// `shaper` maps input values into `[0,1]` per channel before the 3D lattice (`nil` = the input range `[0,1]`).
    /// Use `Look.logShaper(maxValue:)` for linear or HDR inputs.
    public func baked(size: Int, shaper: LUT1D? = nil, interpolation: LUTInterpolation = .tetrahedral) throws -> BakeResult {
        guard LookLUT3D.sizeRange.contains(size) else { throw LookError.invalidOperation("bake size must be in 2...129") }
        let chain = prepared
        let inverse = shaper.map { s in { (u: Vec3) -> Vec3 in s.inverseSample(u) } }
        let lut = try LUT3D.generate(size: size, domainMin: .zero, domainMax: .one, title: name) { u in
            chain.apply(inverse?(u) ?? u)
        }
        let baked = try LookLUT3D(lut: lut, shaper: shaper, interpolation: interpolation)
        // Error: deterministic samples over the input domain.
        var rng = SplitMix64(seed: 0xBA4E_D100_0000_0001)
        let lo = shaper.map { Vec3($0.domainMin) } ?? .zero
        let hi = shaper.map { Vec3($0.domainMax) } ?? .one
        var maxErr = 0.0, sum = 0.0
        let n = 4096
        for i in 0..<n {
            var u = Vec3(rng.nextUniform(), rng.nextUniform(), rng.nextUniform())
            if i < 512 { u = Vec3(repeating: Double(i) / 511) }
            let x: Vec3
            if shaper != nil, let inv = inverse { x = inv(u) } else { x = lo + u * (hi - lo) }
            let e = simd_reduce_max(simd_abs(baked.sample(x) - chain.apply(x)))
            if e.isFinite {
                maxErr = max(maxErr, e)
                sum += e
            }
        }
        return BakeResult(lut: baked, maxError: Float(maxErr), meanError: Float(sum / Double(n)), sampleCount: n)
    }

    /// A per-channel log2 shaper for scene-linear or HDR inputs: maps `[0, maxValue]` into `[0,1]` with ACEScct-style
    /// spacing (linear toe near black), sampled at 4096 points.
    public static func logShaper(maxValue: Float = 64, size: Int = 4096) throws -> LUT1D {
        let top = Transfer.encodeACEScct(Double(maxValue))
        let bottom = Transfer.encodeACEScct(0)
        return try LUT1D.generate(size: size, domainMin: .zero, domainMax: SIMD3(repeating: maxValue)) { v in
            Vec3(Transfer.encodeACEScct(v.x), Transfer.encodeACEScct(v.y), Transfer.encodeACEScct(v.z)) - Vec3(repeating: bottom)
        }.scaledOutput(1 / (top - bottom))
    }
}

/// Result of baking a look to a 3D LUT.
public struct BakeResult: Sendable, Hashable {
    public let lut: LookLUT3D
    /// Maximum absolute per-channel error against `Look.evaluate` over deterministic samples.
    public let maxError: Float
    public let meanError: Float
    public let sampleCount: Int
}

/// A collection of looks addressed by `id` (CDL `.ccc`, HDR10+ scenes).
public struct LookSet: Sendable, Hashable, Codable {
    public var looks: [Look]

    public init(looks: [Look]) { self.looks = looks }

    public subscript(id: String) -> Look? { looks.first { $0.id == id } }

    private enum CodingKeys: String, CodingKey, CaseIterable { case schemaVersion, looks }

    public init(from decoder: Decoder) throws {
        try StrictKeys.check(decoder, allowed: CodingKeys.self)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let v = try c.decode(Int.self, forKey: .schemaVersion)
        guard Look.supportedSchemaVersions.contains(v) else { throw LookError.schemaVersion(v) }
        looks = try c.decode([Look].self, forKey: .looks)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Look.schemaVersion, forKey: .schemaVersion)
        try c.encode(looks, forKey: .looks)
    }
}

extension LUT1D {
    /// Inverse of a monotone non-decreasing 1D LUT (per channel, binary search + linear interpolation).
    package func inverseSample(_ y: Vec3) -> Vec3 {
        var out = Vec3.zero
        for c in 0..<3 {
            let target = y[c]
            var lo = 0, hi = size - 1
            if target <= Double(table[0][c]) { out[c] = Double(domainMin[c]); continue }
            if target >= Double(table[size - 1][c]) { out[c] = Double(domainMax[c]); continue }
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if Double(table[mid][c]) <= target { lo = mid } else { hi = mid }
            }
            let a = Double(table[lo][c]), b = Double(table[hi][c])
            let f = b > a ? (target - a) / (b - a) : 0
            let t = (Double(lo) + f) / Double(size - 1)
            out[c] = Double(domainMin[c]) + t * Double(domainMax[c] - domainMin[c])
        }
        return out
    }

    /// Copy with every output multiplied by `k`.
    package func scaledOutput(_ k: Double) throws -> LUT1D {
        try LUT1D(size: size, table: table.map { ($0 * Float(k)) }, domainMin: domainMin, domainMax: domainMax)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
