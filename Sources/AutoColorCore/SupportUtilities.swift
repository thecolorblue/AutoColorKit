import CryptoKit
import Foundation

/// Deterministic SplitMix64 PRNG (G.7).
package struct SplitMix64: Sendable {
    package private(set) var state: UInt64

    package init(seed: UInt64) { state = seed }

    package mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform double in the open interval (0,1).
    package mutating func nextUniform() -> Double { (Double(next() >> 12) + 0.5) / 4_503_599_627_370_496.0 }

    /// Box–Muller pair (cosine, sine).
    package mutating func nextNormalPair() -> (Double, Double) {
        let u1 = nextUniform(), u2 = nextUniform()
        let r = sqrt(-2 * log(u1))
        return (r * cos(2 * .pi * u2), r * sin(2 * .pi * u2))
    }

    /// Unit direction on S² from three normals (two pairs, fourth discarded).
    package mutating func nextDirection() -> SIMD3<Double> {
        let (a, b) = nextNormalPair()
        let (c, _) = nextNormalPair()
        let v = SIMD3(a, b, c)
        let len = (v * v).sum().squareRoot()
        return len > 0 ? v / len : SIMD3(1, 0, 0)
    }
}

/// SHA-256 helpers (lowercase 64-hex).
package enum Hashing {
    package static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Streams a file through SHA-256 without loading it into memory.
    package static func sha256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Canonical JSON entry point (G.2). Uses sorted keys and no escaped slashes; see README for deviations.
public struct CanonicalJSONEncoder: Sendable {
    public init() {}

    public func encode<T: Encodable>(_ value: T) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.nonConformingFloatEncodingStrategy = .throw
        return try e.encode(value)
    }
}

/// YCbCr conversion and quantization (C.2).
package enum YCbCr {
    package static func coefficients(_ m: YCbCrMatrix) -> (kr: Double, kg: Double, kb: Double) {
        switch m {
        case .bt709: return (0.2126, 0.7152, 0.0722)
        case .bt2020NCL: return (0.2627, 0.6780, 0.0593)
        }
    }

    /// Encoded RGB → (Y, Cb, Cr) with Y in [0,1], C in [-0.5,0.5].
    package static func fromRGB(_ rgb: Vec3, matrix: YCbCrMatrix) -> Vec3 {
        let k = coefficients(matrix)
        let y = k.kr * rgb.x + k.kg * rgb.y + k.kb * rgb.z
        return Vec3(y, 0.5 * (rgb.z - y) / (1 - k.kb), 0.5 * (rgb.x - y) / (1 - k.kr))
    }

    package static func toRGB(_ ycc: Vec3, matrix: YCbCrMatrix) -> Vec3 {
        let k = coefficients(matrix)
        let r = ycc.x + 2 * (1 - k.kr) * ycc.z
        let b = ycc.x + 2 * (1 - k.kb) * ycc.y
        let g = (ycc.x - k.kr * r - k.kb * b) / k.kg
        return Vec3(r, g, b)
    }

    /// Round to nearest, ties away from zero.
    package static func roundHalfAway(_ x: Double) -> Double { x.rounded(.toNearestOrAwayFromZero) }

    package static func quantize10(_ ycc: Vec3, range: SignalRange) -> SIMD3<Int> {
        func c(_ x: Double) -> Int { Int(min(max(roundHalfAway(x), 0), 1023)) }
        switch range {
        case .video: return SIMD3(c(64 + 876 * ycc.x), c(512 + 896 * ycc.y), c(512 + 896 * ycc.z))
        case .full: return SIMD3(c(1023 * ycc.x), c(512 + 1023 * ycc.y), c(512 + 1023 * ycc.z))
        }
    }

    package static func quantize8(_ ycc: Vec3, range: SignalRange) -> SIMD3<Int> {
        func c(_ x: Double) -> Int { Int(min(max(roundHalfAway(x), 0), 255)) }
        switch range {
        case .video: return SIMD3(c(16 + 219 * ycc.x), c(128 + 224 * ycc.y), c(128 + 224 * ycc.z))
        case .full: return SIMD3(c(255 * ycc.x), c(128 + 255 * ycc.y), c(128 + 255 * ycc.z))
        }
    }

    package static func dequantize10(_ code: SIMD3<Int>, range: SignalRange) -> Vec3 {
        let d = Vec3(Double(code.x), Double(code.y), Double(code.z))
        switch range {
        case .video: return Vec3((d.x - 64) / 876, (d.y - 512) / 896, (d.z - 512) / 896)
        case .full: return Vec3(d.x / 1023, (d.y - 512) / 1023, (d.z - 512) / 1023)
        }
    }
}
