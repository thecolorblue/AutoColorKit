import Foundation
import simd

/// Dynamic coding key for tagged objects.
struct LookKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// Binary LUT payload encoding: `{"encoding":"float32le"|"float16le","size":N,"data":"<base64>"}`.
enum LUTPayload {
    static func encode(_ values: [SIMD3<Float>], into c: inout KeyedEncodingContainer<LookKey>) throws {
        var bytes = [UInt8]()
        bytes.reserveCapacity(values.count * 12)
        for v in values {
            for f in [v.x, v.y, v.z] {
                guard f.isFinite else { throw LookError.invalidOperation("LUT contains non-finite values") }
                withUnsafeBytes(of: f.bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
            }
        }
        try c.encode("float32le", forKey: LookKey("encoding"))
        try c.encode(Data(bytes).base64EncodedString(), forKey: LookKey("data"))
    }

    static func decode(count: Int, from c: KeyedDecodingContainer<LookKey>) throws -> [SIMD3<Float>] {
        let encoding = try c.decode(String.self, forKey: LookKey("encoding"))
        guard let data = Data(base64Encoded: try c.decode(String.self, forKey: LookKey("data"))) else {
            throw LookError.parse(line: nil, message: "LUT data is not base64")
        }
        let width: Int
        switch encoding {
        case "float32le": width = 4
        case "float16le": width = 2
        default: throw LookError.parse(line: nil, message: "unknown LUT encoding '\(encoding)'")
        }
        guard data.count == count * 3 * width else {
            throw LookError.parse(line: nil, message: "LUT data holds \(data.count) bytes, expected \(count * 3 * width)")
        }
        let bytes = [UInt8](data)
        var out = [SIMD3<Float>]()
        out.reserveCapacity(count)
        func scalar(_ i: Int) -> Float {
            let o = i * width
            if width == 4 {
                let bits = UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24
                return Float(bitPattern: bits)
            }
            return Float(Float16(bitPattern: UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8))
        }
        for i in 0..<count {
            let v = SIMD3<Float>(scalar(3 * i), scalar(3 * i + 1), scalar(3 * i + 2))
            guard v.x.isFinite, v.y.isFinite, v.z.isFinite else { throw LookError.parse(line: nil, message: "LUT contains non-finite values") }
            out.append(v)
        }
        return out
    }
}

extension LUT1D: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: LookKey.self)
        let size = try c.decode(Int.self, forKey: LookKey("size"))
        guard LUT1D.sizeRange.contains(size) else { throw LookError.parse(line: nil, message: "1D LUT size \(size) out of range") }
        let table = try LUTPayload.decode(count: size, from: c)
        try self.init(size: size, table: table, domainMin: try c.decode(SIMD3<Float>.self, forKey: LookKey("domainMin")),
                      domainMax: try c.decode(SIMD3<Float>.self, forKey: LookKey("domainMax")))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: LookKey.self)
        try c.encode(size, forKey: LookKey("size"))
        try c.encode(domainMin, forKey: LookKey("domainMin"))
        try c.encode(domainMax, forKey: LookKey("domainMax"))
        try LUTPayload.encode(table, into: &c)
    }
}

extension LookLUT3D: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: LookKey.self)
        let size = try c.decode(Int.self, forKey: LookKey("size"))
        guard LookLUT3D.sizeRange.contains(size) else { throw LookError.parse(line: nil, message: "3D LUT size \(size) out of range") }
        let table = try LUTPayload.decode(count: size * size * size, from: c)
        let lut = try LUT3D(size: size, domainMin: try c.decode(SIMD3<Float>.self, forKey: LookKey("domainMin")),
                            domainMax: try c.decode(SIMD3<Float>.self, forKey: LookKey("domainMax")), table: table)
        try self.init(lut: lut, shaper: try c.decodeIfPresent(LUT1D.self, forKey: LookKey("shaper")),
                      interpolation: try c.decode(LUTInterpolation.self, forKey: LookKey("interpolation")),
                      outOfDomain: try c.decode(LUTDomainBehavior.self, forKey: LookKey("outOfDomain")))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: LookKey.self)
        try c.encode(size, forKey: LookKey("size"))
        try c.encode(lut.domainMin, forKey: LookKey("domainMin"))
        try c.encode(lut.domainMax, forKey: LookKey("domainMax"))
        try c.encodeIfPresent(shaper, forKey: LookKey("shaper"))
        try c.encode(interpolation, forKey: LookKey("interpolation"))
        try c.encode(outOfDomain, forKey: LookKey("outOfDomain"))
        try LUTPayload.encode(lut.table, into: &c)
    }
}

extension GamutMapping {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: LookKey.self)
        switch try c.decode(String.self, forKey: LookKey("type")) {
        case "desaturateNegative": self = .desaturateNegative(luminance: try c.decode(Primaries.self, forKey: LookKey("luminance")))
        case "softCompression":
            self = .softCompression(threshold: try c.decode(Float.self, forKey: LookKey("threshold")),
                                    limit: try c.decode(Float.self, forKey: LookKey("limit")),
                                    power: try c.decode(Float.self, forKey: LookKey("power")))
        case let t: throw LookError.parse(line: nil, message: "unknown gamut mapping '\(t)'")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: LookKey.self)
        switch self {
        case .desaturateNegative(let p):
            try c.encode("desaturateNegative", forKey: LookKey("type"))
            try c.encode(p, forKey: LookKey("luminance"))
        case .softCompression(let t, let l, let p):
            try c.encode("softCompression", forKey: LookKey("type"))
            try c.encode(t, forKey: LookKey("threshold"))
            try c.encode(l, forKey: LookKey("limit"))
            try c.encode(p, forKey: LookKey("power"))
        }
    }
}

extension ToneMapOperator {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: LookKey.self)
        func f(_ k: String) throws -> Float { try c.decode(Float.self, forKey: LookKey(k)) }
        switch try c.decode(String.self, forKey: LookKey("type")) {
        case "bypass": self = .bypass
        case "filmicRolloff": self = .filmicRolloff(referenceWhiteNits: try f("referenceWhiteNits"), peakNits: try f("peakNits"))
        case "hdrToSDR": self = .hdrToSDR
        case "bt2390EETF":
            self = .bt2390EETF(targetPeakNits: try f("targetPeakNits"), sourcePeakNits: try f("sourcePeakNits"),
                               referenceWhiteNits: try f("referenceWhiteNits"))
        case "bt2446MethodA": self = .bt2446MethodA(targetPeakNits: try f("targetPeakNits"), referenceWhiteNits: try f("referenceWhiteNits"))
        case "hdr10PlusBezier": self = .hdr10PlusBezier(try c.decode(HDR10PlusCurve.self, forKey: LookKey("curve")))
        case let t: throw LookError.parse(line: nil, message: "unknown tone map operator '\(t)'")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: LookKey.self)
        func put(_ k: String, _ v: Float) throws { try c.encode(v, forKey: LookKey(k)) }
        switch self {
        case .bypass: try c.encode("bypass", forKey: LookKey("type"))
        case .filmicRolloff(let w, let p):
            try c.encode("filmicRolloff", forKey: LookKey("type"))
            try put("referenceWhiteNits", w)
            try put("peakNits", p)
        case .hdrToSDR: try c.encode("hdrToSDR", forKey: LookKey("type"))
        case .bt2390EETF(let t, let s, let w):
            try c.encode("bt2390EETF", forKey: LookKey("type"))
            try put("targetPeakNits", t)
            try put("sourcePeakNits", s)
            try put("referenceWhiteNits", w)
        case .bt2446MethodA(let t, let w):
            try c.encode("bt2446MethodA", forKey: LookKey("type"))
            try put("targetPeakNits", t)
            try put("referenceWhiteNits", w)
        case .hdr10PlusBezier(let curve):
            try c.encode("hdr10PlusBezier", forKey: LookKey("type"))
            try c.encode(curve, forKey: LookKey("curve"))
        }
    }
}

/// `ColorOperation` encodes as a tagged object `{"op": "<case>", …fields}` (no synthesized enum coding, G.2).
extension ColorOperation: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: LookKey.self)
        let tag = try c.decode(String.self, forKey: LookKey("op"))
        func get<T: Decodable>(_ t: T.Type, _ k: String) throws -> T { try c.decode(T.self, forKey: LookKey(k)) }
        switch tag {
        case "cdl": self = .cdl(try CDL(from: decoder))
        case "matrix": self = .matrix(try get(Matrix3x4.self, "values"))
        case "curves": self = .curves(try Curves(from: decoder))
        case "exposure": self = .exposure(stops: try get(Float.self, "stops"))
        case "whiteBalance": self = .whiteBalance(try WhiteBalanceOp(from: decoder))
        case "saturation": self = .saturation(try get(Float.self, "amount"))
        case "contrast": self = .contrast(try ContrastOp(from: decoder))
        case "range": self = .range(try RangeOp(from: decoder))
        case "clamp": self = .clamp(try ClampOp(from: decoder))
        case "filmFade": self = .filmFade(try FilmFade(from: decoder))
        case "splitTone": self = .splitTone(try SplitTone(from: decoder))
        case "hueShaping": self = .hueShaping(try get([HueBand].self, "bands"))
        case "primaryGrade": self = .primaryGrade(try get(GradeParameters.self, "grade"))
        case "transfer": self = .transfer(try get(TransferCurve.self, "curve"), try get(TransferDirection.self, "direction"))
        case "gamut":
            self = .gamut(from: try get(Primaries.self, "from"), to: try get(Primaries.self, "to"),
                          adaptation: try get(ChromaticAdaptation.self, "adaptation"))
        case "gamutMap": self = .gamutMap(try get(GamutMapping.self, "mapping"))
        case "lut1D": self = .lut1D(try get(LUT1D.self, "lut"))
        case "lut3D": self = .lut3D(try get(LookLUT3D.self, "lut"))
        case "blend": self = .blend(try Blend(from: decoder))
        case "toneMap": self = .toneMap(try get(ToneMapOperator.self, "operator"))
        case "log": self = .log(try LogParameters(from: decoder))
        default: throw LookError.parse(line: nil, message: "unknown op '\(tag)'")
        }
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: LookKey.self)
        try c.encode(tag, forKey: LookKey("op"))
        func put<T: Encodable>(_ v: T, _ k: String) throws { try c.encode(v, forKey: LookKey(k)) }
        switch self {
        case .cdl(let v): try v.encode(to: encoder)
        case .matrix(let m): try put(m, "values")
        case .curves(let v): try v.encode(to: encoder)
        case .exposure(let s): try put(s, "stops")
        case .whiteBalance(let v): try v.encode(to: encoder)
        case .saturation(let s): try put(s, "amount")
        case .contrast(let v): try v.encode(to: encoder)
        case .range(let v): try v.encode(to: encoder)
        case .clamp(let v): try v.encode(to: encoder)
        case .filmFade(let v): try v.encode(to: encoder)
        case .splitTone(let v): try v.encode(to: encoder)
        case .hueShaping(let b): try put(b, "bands")
        case .primaryGrade(let g): try put(g, "grade")
        case .transfer(let t, let d):
            try put(t, "curve")
            try put(d, "direction")
        case .gamut(let a, let b, let ad):
            try put(a, "from")
            try put(b, "to")
            try put(ad, "adaptation")
        case .gamutMap(let m): try put(m, "mapping")
        case .lut1D(let l): try put(l, "lut")
        case .lut3D(let l): try put(l, "lut")
        case .blend(let v): try v.encode(to: encoder)
        case .toneMap(let t): try put(t, "operator")
        case .log(let v): try v.encode(to: encoder)
        }
    }

    /// Structural validation of this operation's parameters.
    public func validate() throws {
        switch self {
        case .cdl(let c): try c.validate()
        case .curves(let c): try c.validate()
        case .exposure(let s): guard s.isFinite, abs(s) <= 32 else { throw LookError.invalidOperation("exposure out of range") }
        case .saturation(let s): guard s.isFinite, s >= 0 else { throw LookError.invalidOperation("saturation must be >= 0") }
        case .contrast(let c):
            guard c.amount.isFinite, c.amount > 0, c.pivot.isFinite, c.softness.isFinite, (0...1).contains(c.softness) else {
                throw LookError.invalidOperation("contrast amount must be > 0, softness in [0,1]")
            }
        case .whiteBalance(let w):
            guard w.temperature.isFinite, w.tint.isFinite, (-1...1).contains(w.temperature), (-1...1).contains(w.tint) else {
                throw LookError.invalidOperation("white balance must be in [-1,1]")
            }
        case .range(let r):
            guard [r.minIn, r.maxIn, r.minOut, r.maxOut].allSatisfy(\.isFinite), r.minIn != r.maxIn else {
                throw LookError.invalidOperation("range needs finite values and minIn != maxIn")
            }
        case .clamp(let c):
            if let l = c.lower, let u = c.upper, !(l <= u) { throw LookError.invalidOperation("clamp lower > upper") }
        case .hueShaping(let bands):
            guard bands.count <= HueBand.maxBands,
                  bands.allSatisfy({ [$0.centerDegrees, $0.widthDegrees, $0.hueShiftDegrees, $0.saturationScale, $0.luminanceOffset].allSatisfy(\.isFinite)
                      && $0.widthDegrees > 0 && $0.widthDegrees <= 180 && $0.saturationScale >= 0 }) else {
                throw LookError.invalidOperation("hue bands must be finite, width in (0,180], at most \(HueBand.maxBands)")
            }
        case .primaryGrade(let g): try g.validate()
        case .transfer(let t, _): try t.validate()
        case .gamut(let a, let b, _):
            for p in [a, b] { if case .custom(let c) = p, !c.isValid { throw LookError.invalidOperation("degenerate chromaticities") } }
        case .gamutMap(.softCompression(let t, let l, let p)):
            guard t.isFinite, l.isFinite, p.isFinite, t >= 0, t < 1, l > 1, p >= 1 else {
                throw LookError.invalidOperation("soft compression needs 0 <= threshold < 1 < limit, power >= 1")
            }
        case .blend(let b):
            guard b.amount.isFinite else { throw LookError.invalidOperation("blend amount must be finite") }
            for op in b.a + b.b { try op.validate() }
        case .filmFade(let f):
            guard [f.amount, f.toeWidth, f.highlightRolloff, f.contrast].allSatisfy(\.isFinite), f.toeWidth > 0,
                  (0...1).contains(f.highlightRolloff), (0.5...2).contains(f.contrast) else {
                throw LookError.invalidOperation("film fade parameters out of range")
            }
        case .splitTone(let s):
            let v = [s.amount, s.balance, s.globalSaturation, s.saturatedScale, s.shadowTint.x, s.shadowTint.y, s.midtoneTint.x,
                     s.midtoneTint.y, s.highlightTint.x, s.highlightTint.y, s.globalTint.x, s.globalTint.y]
            guard v.allSatisfy(\.isFinite), s.globalSaturation >= 0, s.saturatedScale >= 0 else {
                throw LookError.invalidOperation("split tone parameters must be finite")
            }
        case .toneMap(let t): try t.validate()
        case .log(let l): try l.validate()
        case .matrix, .gamutMap, .lut1D, .lut3D: return
        }
    }
}

extension ToneMapOperator {
    package func validate() throws {
        func ok(_ v: Float...) -> Bool { v.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 10000 } }
        switch self {
        case .bypass, .hdrToSDR: return
        case .filmicRolloff(let w, let p):
            guard ok(w, p), p >= w else { throw LookError.invalidOperation("filmic rolloff needs peak >= reference white") }
        case .bt2390EETF(let t, let s, let w):
            guard ok(t, s, w), t <= s else { throw LookError.invalidOperation("BT.2390 needs target peak <= source peak") }
        case .bt2446MethodA(let t, let w):
            guard ok(t, w), t >= 100 else { throw LookError.invalidOperation("BT.2446 target peak must be >= 100 nits") }
        case .hdr10PlusBezier(let c):
            guard ok(c.targetDisplayLuminance, c.sourceMaxLuminance), c.anchors.count <= 15,
                  (c.anchors + [c.kneePointX, c.kneePointY]).allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
                throw LookError.invalidOperation("invalid HDR10+ curve")
            }
        }
    }
}
