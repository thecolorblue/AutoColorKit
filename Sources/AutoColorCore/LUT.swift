import Foundation
import simd

public enum LUTShaper: String, Sendable, Codable, Hashable { case none }
public enum LUTPlacement: String, Sendable, Codable, Hashable { case postPrimaryLook, completeOutputTransform }
public enum LUTOutOfDomainBehavior: String, Sendable, Codable, Hashable { case reject, clampWithDiagnostic, preserveInput }

/// LUT semantics (B.2 / A.3 contract).
public struct LUTDescriptor: Sendable, Codable, Hashable {
    public var id: UUID
    public var size: Int
    public var inputProfile: ColorSpaceProfile
    public var outputProfile: ColorSpaceProfile
    public var domainMin: SIMD3<Float>
    public var domainMax: SIMD3<Float>
    public var shaper: LUTShaper
    public var placement: LUTPlacement
    public var outOfDomainBehavior: LUTOutOfDomainBehavior
    public var intensity: Float

    public init(id: UUID, size: Int, inputProfile: ColorSpaceProfile, outputProfile: ColorSpaceProfile,
                domainMin: SIMD3<Float>, domainMax: SIMD3<Float>, shaper: LUTShaper, placement: LUTPlacement,
                outOfDomainBehavior: LUTOutOfDomainBehavior, intensity: Float) {
        self.id = id
        self.size = size
        self.inputProfile = inputProfile
        self.outputProfile = outputProfile
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.shaper = shaper
        self.placement = placement
        self.outOfDomainBehavior = outOfDomainBehavior
        self.intensity = intensity
    }

    package func validate() throws {
        guard size == 17 || size == 33 else { throw AutoColorError.unsupportedLUTFormat("LUT size must be 17 or 33") }
        guard all(domainMin .< domainMax) else { throw AutoColorError.unsupportedLUTFormat("domainMin must be < domainMax") }
        guard intensity.isFinite, (0...1).contains(intensity) else { throw AutoColorError.invalidConfiguration("LUT intensity out of [0,1]") }
        switch placement {
        case .postPrimaryLook:
            guard inputProfile == outputProfile else { throw AutoColorError.invalidConfiguration("look LUT input/output profiles must match") }
            try inputProfile.validate(role: .lookLUT)
        case .completeOutputTransform:
            try inputProfile.validate(role: .lookLUT)
            try outputProfile.validate(role: .output)
            guard intensity == 1 else { throw AutoColorError.duplicateOutputTransform }
        }
        if outOfDomainBehavior == .preserveInput && inputProfile != outputProfile {
            throw AutoColorError.invalidConfiguration(".preserveInput requires same input/output profile")
        }
    }
}

/// Portable LUT reference (B.4).
public struct LUTAssetReference: Sendable, Codable, Hashable {
    public var id: UUID
    public var relativePath: String
    public var sha256: String
    public var descriptor: LUTDescriptor

    public init(id: UUID, relativePath: String, sha256: String, descriptor: LUTDescriptor) {
        self.id = id
        self.relativePath = relativePath
        self.sha256 = sha256
        self.descriptor = descriptor
    }

    /// Rejects absolute paths and `..` segments (G.2).
    package func validatePath() throws {
        guard !relativePath.hasPrefix("/"), !relativePath.split(separator: "/").contains("..") else {
            throw AutoColorError.invalidConfiguration("LUT path must be relative without '..'")
        }
        guard sha256.count == 64 else { throw AutoColorError.invalidConfiguration("LUT sha256 must be 64 hex characters") }
    }
}

/// A 3D LUT table in `.cube` order (R fastest).
public struct LUT3D: Sendable, Hashable {
    public let size: Int
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>
    public let table: [SIMD3<Float>]
    public let title: String?

    public init(size: Int, domainMin: SIMD3<Float> = .zero, domainMax: SIMD3<Float> = .one,
                table: [SIMD3<Float>], title: String? = nil) throws {
        guard size >= 2, table.count == size * size * size else {
            throw AutoColorError.unsupportedLUTFormat("table must hold size³ entries")
        }
        guard all(domainMin .< domainMax) else { throw AutoColorError.unsupportedLUTFormat("domainMin must be < domainMax") }
        self.size = size
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.table = table
        self.title = title
    }

    /// Builds a LUT by evaluating `f` at every node (domain coordinates).
    public static func generate(size: Int, domainMin: SIMD3<Float> = .zero, domainMax: SIMD3<Float> = .one,
                                title: String? = nil, _ f: (SIMD3<Double>) -> SIMD3<Double>) throws -> LUT3D {
        var t = [SIMD3<Float>]()
        t.reserveCapacity(size * size * size)
        let lo = SIMD3<Double>(domainMin), hi = SIMD3<Double>(domainMax)
        let n = Double(size - 1)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let c = lo + SIMD3<Double>(Double(r), Double(g), Double(b)) / n * (hi - lo)
                    t.append(f(c).float)
                }
            }
        }
        return try LUT3D(size: size, domainMin: domainMin, domainMax: domainMax, table: t, title: title)
    }

    @inline(__always)
    package func node(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Double> {
        SIMD3<Double>(table[r + size * (g + size * b)])
    }

    package func inDomain(_ v: SIMD3<Double>) -> Bool {
        let lo = SIMD3<Double>(domainMin), hi = SIMD3<Double>(domainMax)
        return all(v .>= lo) && all(v .<= hi)
    }

    /// Exact tetrahedral interpolation (G.7). Input is clamped to the domain.
    package func sample(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let lo = SIMD3<Double>(domainMin)
        let hi = SIMD3<Double>(domainMax)
        let n = Double(size - 1)
        let clamped: SIMD3<Double> = simd_clamp(v, lo, hi)
        let scaled: SIMD3<Double> = (clamped - lo) / (hi - lo) * n
        let coord: SIMD3<Double> = simd_clamp(scaled, SIMD3<Double>(repeating: 0), SIMD3<Double>(repeating: n))
        let bx = min(Int(coord.x), size - 2)
        let by = min(Int(coord.y), size - 2)
        let bz = min(Int(coord.z), size - 2)
        let f = SIMD3<Double>(coord.x - Double(bx), coord.y - Double(by), coord.z - Double(bz))
        // Sort fractional components descending; ties R before G before B.
        var order = [0, 1, 2]
        order.sort { a, b in f[a] != f[b] ? f[a] > f[b] : a < b }
        var p1 = SIMD3<Int>(bx, by, bz)
        p1[order[0]] += 1
        var p2 = p1
        p2[order[1]] += 1
        let v0 = node(bx, by, bz)
        let v1 = node(p1.x, p1.y, p1.z)
        let v2 = node(p2.x, p2.y, p2.z)
        let v3 = node(bx + 1, by + 1, bz + 1)
        let fa = f[order[0]], fb = f[order[1]], fc = f[order[2]]
        let t0: SIMD3<Double> = (1 - fa) * v0
        let t1: SIMD3<Double> = (fa - fb) * v1
        let t2: SIMD3<Double> = (fb - fc) * v2
        let t3: SIMD3<Double> = fc * v3
        return t0 + t1 + t2 + t3
    }
}

/// `.cube` parsing and writing (C.1, G.7).
public enum CubeFile {
    public static func parse(_ text: String) throws -> LUT3D {
        var size: Int?
        var title: String?
        var dmin: SIMD3<Float>?
        var dmax: SIMD3<Float>?
        var values = [SIMD3<Float>]()
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            var line = String(raw)
            if !line.trimmingCharacters(in: .whitespaces).hasPrefix("TITLE"), let hash = line.firstIndex(of: "#") {
                line = String(line[..<hash])
            }
            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let first = tokens.first else { continue }
            switch first {
            case "TITLE":
                guard title == nil, values.isEmpty else { throw AutoColorError.unsupportedLUTFormat("duplicate or misplaced TITLE") }
                let s = line.trimmingCharacters(in: .whitespaces).dropFirst(5).trimmingCharacters(in: .whitespaces)
                title = s.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            case "LUT_3D_SIZE":
                guard size == nil, values.isEmpty, tokens.count == 2, let n = Int(tokens[1]) else {
                    throw AutoColorError.unsupportedLUTFormat("invalid LUT_3D_SIZE")
                }
                guard n == 17 || n == 33 else { throw AutoColorError.unsupportedLUTFormat("unsupported size \(n)") }
                size = n
            case "DOMAIN_MIN", "DOMAIN_MAX":
                guard values.isEmpty, tokens.count == 4 else { throw AutoColorError.unsupportedLUTFormat("invalid \(first)") }
                let v = try triple(tokens[1...])
                if first == "DOMAIN_MIN" {
                    guard dmin == nil else { throw AutoColorError.unsupportedLUTFormat("duplicate DOMAIN_MIN") }
                    dmin = v
                } else {
                    guard dmax == nil else { throw AutoColorError.unsupportedLUTFormat("duplicate DOMAIN_MAX") }
                    dmax = v
                }
            case "LUT_1D_SIZE", "LUT_3D_INPUT_RANGE":
                throw AutoColorError.unsupportedLUTFormat("unsupported directive \(first)")
            default:
                guard tokens.count == 3 else { throw AutoColorError.unsupportedLUTFormat("unknown token '\(first)'") }
                values.append(try triple(tokens[0...]))
            }
        }
        guard let n = size else { throw AutoColorError.unsupportedLUTFormat("missing LUT_3D_SIZE") }
        guard values.count == n * n * n else { throw AutoColorError.unsupportedLUTFormat("expected \(n * n * n) entries, found \(values.count)") }
        return try LUT3D(size: n, domainMin: dmin ?? .zero, domainMax: dmax ?? .one, table: values, title: title)
    }

    private static func triple(_ s: ArraySlice<String>) throws -> SIMD3<Float> {
        let f = s.prefix(3).compactMap(Float.init)
        guard f.count == 3, f.allSatisfy(\.isFinite) else { throw AutoColorError.unsupportedLUTFormat("non-finite or malformed number") }
        return SIMD3(f[0], f[1], f[2])
    }

    /// Canonical writer: LF endings, domain always present, nine significant digits.
    public static func write(_ lut: LUT3D) -> String {
        func fmt(_ x: Float) -> String {
            let s = String(format: "%.9g", Double(x))
            return s == "-0" ? "0" : s
        }
        var out = ""
        if let t = lut.title { out += "TITLE \"\(t)\"\n" }
        out += "LUT_3D_SIZE \(lut.size)\n"
        out += "DOMAIN_MIN \(fmt(lut.domainMin.x)) \(fmt(lut.domainMin.y)) \(fmt(lut.domainMin.z))\n"
        out += "DOMAIN_MAX \(fmt(lut.domainMax.x)) \(fmt(lut.domainMax.y)) \(fmt(lut.domainMax.z))\n"
        for v in lut.table { out += "\(fmt(v.x)) \(fmt(v.y)) \(fmt(v.z))\n" }
        return out
    }
}
