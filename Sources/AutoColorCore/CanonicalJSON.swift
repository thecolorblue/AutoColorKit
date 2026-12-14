import Foundation

/// Typed JSON tree used by the canonical encoder (G.2, H.5).
package indirect enum JSONNode: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case float(Float)
    case double(Double)
    case string(String)
    case array([JSONNode])
    case object([String: JSONNode])
}

/// Canonical JSON encoder (G.2, H.5).
///
/// - Object keys are sorted by their UTF-8 bytes (so `"10"` sorts before `"2"`).
/// - Optionals are always written, as `null` when absent.
/// - Strings use the minimal G.2 escape set; `/` is never escaped.
/// - Numbers use Swift's shortest round-trip `description`, normalized: `-0` → `0`, a trailing `.0` is removed when
///   there is no exponent, and exponents lose `+` and leading zeros (`1e-05` → `1e-5`).
/// - `NaN` and infinities are rejected.
public struct CanonicalJSONEncoder: Sendable {
    public init() {}

    public func encode<T: Encodable>(_ value: T) throws -> Data {
        Data(try encodeToString(value).utf8)
    }

    public func encodeToString<T: Encodable>(_ value: T) throws -> String {
        let node = try tree(value)
        var out = ""
        Self.write(node, into: &out)
        return out
    }

    package func tree<T: Encodable>(_ value: T) throws -> JSONNode {
        let root = CanonicalEncoderStorage()
        let encoder = CanonicalTreeEncoder(storage: root, codingPath: [])
        try encoder.encodeValue(value)
        return root.resolve()
    }

    // MARK: Writing

    package static func write(_ node: JSONNode, into out: inout String) {
        switch node {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .uint(let u): out += String(u)
        case .float(let f): out += formatNumber(f.description)
        case .double(let d): out += formatNumber(d.description)
        case .string(let s): writeString(s, into: &out)
        case .array(let a):
            out += "["
            for (i, e) in a.enumerated() {
                if i > 0 { out += "," }
                write(e, into: &out)
            }
            out += "]"
        case .object(let o):
            out += "{"
            let keys = o.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            for (i, k) in keys.enumerated() {
                if i > 0 { out += "," }
                writeString(k, into: &out)
                out += ":"
                write(o[k]!, into: &out)
            }
            out += "}"
        }
    }

    /// Normalizes a Swift floating-point `description` to the canonical form.
    package static func formatNumber(_ s: String) -> String {
        var mantissa = s
        var exponent: String?
        if let e = s.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = String(s[..<e])
            exponent = String(s[s.index(after: e)...])
        }
        if exponent == nil, mantissa.hasSuffix(".0") { mantissa.removeLast(2) }
        if mantissa == "-0" { mantissa = "0" }
        guard var exp = exponent else { return mantissa }
        var negative = false
        if exp.hasPrefix("+") { exp.removeFirst() } else if exp.hasPrefix("-") { negative = true; exp.removeFirst() }
        while exp.count > 1, exp.hasPrefix("0") { exp.removeFirst() }
        if mantissa.hasSuffix(".0") { mantissa.removeLast(2) }
        return mantissa + "e" + (negative ? "-" : "") + exp
    }

    package static func writeString(_ s: String, into out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if u.value < 0x20 {
                    out += String(format: "\\u%04x", u.value)
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        out += "\""
    }
}

// MARK: - Encoder implementation

/// Reference cell that receives one encoded node.
final class CanonicalEncoderStorage {
    var node: JSONNode?
    var box: CanonicalContainerBox?
    init() {}

    /// Resolves the final node, recursing through container boxes.
    func resolve() -> JSONNode {
        if let box { return box.finalize() }
        return node ?? .null
    }
}

/// Collects the children of a container until it is finalized into its parent.
final class CanonicalContainerBox {
    enum Kind { case object, array }
    let kind: Kind
    var object: [String: CanonicalEncoderStorage] = [:]
    var objectOrder: [String] = []
    var array: [CanonicalEncoderStorage] = []
    init(kind: Kind) { self.kind = kind }

    func finalize() -> JSONNode {
        switch kind {
        case .object:
            var o = [String: JSONNode]()
            for (k, v) in object { o[k] = v.resolve() }
            return .object(o)
        case .array:
            return .array(array.map { $0.resolve() })
        }
    }
}

/// Lazily finalizes container boxes into the storage when the encoder finishes.
final class CanonicalTreeEncoder: Encoder {
    let storage: CanonicalEncoderStorage
    var codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] = [:]
    private var box: CanonicalContainerBox?

    init(storage: CanonicalEncoderStorage, codingPath: [CodingKey]) {
        self.storage = storage
        self.codingPath = codingPath
    }

    func encodeValue<T: Encodable>(_ value: T) throws {
        if let n = try Self.primitive(value, path: codingPath) {
            storage.box = nil
            storage.node = n
            return
        }
        try value.encode(to: self)
    }

    static func primitive<T: Encodable>(_ value: T, path: [CodingKey]) throws -> JSONNode? {
        switch value {
        case let v as Double:
            guard v.isFinite else { throw nonFinite(path) }
            return .double(v)
        case let v as Float:
            guard v.isFinite else { throw nonFinite(path) }
            return .float(v)
        case let v as Float16:
            guard v.isFinite else { throw nonFinite(path) }
            return .float(Float(v))
        case let v as String: return .string(v)
        case let v as Bool: return .bool(v)
        case let v as Int: return .int(Int64(v))
        case let v as Int8: return .int(Int64(v))
        case let v as Int16: return .int(Int64(v))
        case let v as Int32: return .int(Int64(v))
        case let v as Int64: return .int(v)
        case let v as UInt: return .uint(UInt64(v))
        case let v as UInt8: return .uint(UInt64(v))
        case let v as UInt16: return .uint(UInt64(v))
        case let v as UInt32: return .uint(UInt64(v))
        case let v as UInt64: return .uint(v)
        case let v as UUID: return .string(v.uuidString.lowercased())
        case let v as URL: return .string(v.absoluteString)
        case let v as Data: return .string(v.base64EncodedString())
        default: return nil
        }
    }

    static func nonFinite(_ path: [CodingKey]) -> EncodingError {
        EncodingError.invalidValue(Double.nan, .init(codingPath: path, debugDescription: "canonical JSON rejects NaN/Inf"))
    }

    private func makeBox(_ kind: CanonicalContainerBox.Kind) -> CanonicalContainerBox {
        if let box, box.kind == kind { return box }
        let b = CanonicalContainerBox(kind: kind)
        box = b
        storage.box = b
        storage.node = nil
        return b
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        let b = makeBox(.object)
        return KeyedEncodingContainer(CanonicalKeyedContainer<Key>(box: b, codingPath: codingPath, parent: self))
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        CanonicalUnkeyedContainer(box: makeBox(.array), codingPath: codingPath, parent: self)
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        CanonicalSingleValueContainer(storage: storage, codingPath: codingPath)
    }
}

/// Encodes a child value into a fresh storage cell, finalizing nested containers eagerly.
private func encodeChild<T: Encodable>(_ value: T, path: [CodingKey]) throws -> CanonicalEncoderStorage {
    let s = CanonicalEncoderStorage()
    let e = CanonicalTreeEncoder(storage: s, codingPath: path)
    try e.encodeValue(value)
    return s
}

struct CanonicalKeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let box: CanonicalContainerBox
    var codingPath: [CodingKey]
    let parent: CanonicalTreeEncoder

    private func set(_ key: Key, _ s: CanonicalEncoderStorage) {
        box.object[key.stringValue] = s
    }

    mutating func encodeNil(forKey key: Key) throws {
        let s = CanonicalEncoderStorage()
        s.node = .null
        set(key, s)
    }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        set(key, try encodeChild(value, path: codingPath + [key]))
    }

    // Optionals are always present in canonical JSON (written as null).
    mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws {
        if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
    }
    mutating func encodeIfPresent(_ value: Bool?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: String?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: Double?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: Float?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: Int?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: Int8?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: Int16?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: Int32?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: Int64?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: UInt?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: UInt8?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: UInt16?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: UInt32?, forKey key: Key) throws { try encodeOpt(value, key) }
    mutating func encodeIfPresent(_ value: UInt64?, forKey key: Key) throws { try encodeOpt(value, key) }

    private mutating func encodeOpt<T: Encodable>(_ value: T?, _ key: Key) throws {
        if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        let s = CanonicalEncoderStorage()
        let e = CanonicalTreeEncoder(storage: s, codingPath: codingPath + [key])
        set(key, s)
        return e.container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        let s = CanonicalEncoderStorage()
        let e = CanonicalTreeEncoder(storage: s, codingPath: codingPath + [key])
        set(key, s)
        return e.unkeyedContainer()
    }

    mutating func superEncoder() -> Encoder { superEncoder(forKey: Key(stringValue: "super")!) }

    mutating func superEncoder(forKey key: Key) -> Encoder {
        let s = CanonicalEncoderStorage()
        set(key, s)
        return CanonicalTreeEncoder(storage: s, codingPath: codingPath + [key])
    }
}

struct CanonicalUnkeyedContainer: UnkeyedEncodingContainer {
    let box: CanonicalContainerBox
    var codingPath: [CodingKey]
    let parent: CanonicalTreeEncoder
    var count: Int { box.array.count }

    private struct IndexKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init(_ i: Int) { stringValue = "\(i)"; intValue = i }
        init?(stringValue: String) { return nil }
        init?(intValue: Int) { self.init(intValue) }
    }

    private func append(_ s: CanonicalEncoderStorage) {
        box.array.append(s)
    }

    mutating func encodeNil() throws {
        let s = CanonicalEncoderStorage()
        s.node = .null
        append(s)
    }

    mutating func encode<T: Encodable>(_ value: T) throws {
        append(try encodeChild(value, path: codingPath + [IndexKey(count)]))
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        let s = CanonicalEncoderStorage()
        let e = CanonicalTreeEncoder(storage: s, codingPath: codingPath + [IndexKey(count)])
        append(s)
        return e.container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        let s = CanonicalEncoderStorage()
        let e = CanonicalTreeEncoder(storage: s, codingPath: codingPath + [IndexKey(count)])
        append(s)
        return e.unkeyedContainer()
    }

    mutating func superEncoder() -> Encoder {
        let s = CanonicalEncoderStorage()
        append(s)
        return CanonicalTreeEncoder(storage: s, codingPath: codingPath)
    }
}

struct CanonicalSingleValueContainer: SingleValueEncodingContainer {
    let storage: CanonicalEncoderStorage
    var codingPath: [CodingKey]

    mutating func encodeNil() throws {
        storage.box = nil
        storage.node = .null
    }

    mutating func encode<T: Encodable>(_ value: T) throws {
        let s = try encodeChild(value, path: codingPath)
        storage.box = nil
        storage.node = s.resolve()
    }
}

// MARK: - Strict decoding

/// Strict decoding helper (G.2): rejects unknown keys and unsupported `schemaVersion`s.
///
/// Unknown-key detection works generically: the decoded value is re-encoded canonically (which always writes every
/// known key, including `null` optionals) and every key path in the input must exist in the re-encoded tree.
public enum StrictJSONDecoding {
    public static func decode<T: Codable>(_ type: T.Type, from data: Data, supportedSchemaVersions: Set<Int>? = nil) throws -> T {
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw AutoColorError.invalidConfiguration("malformed JSON: \(error.localizedDescription)")
        }
        if let versions = supportedSchemaVersions {
            guard let obj = raw as? [String: Any], let v = obj["schemaVersion"] as? Int else {
                throw AutoColorError.invalidConfiguration("missing schemaVersion")
            }
            guard versions.contains(v) else { throw AutoColorError.invalidConfiguration("unsupported schemaVersion \(v)") }
        }
        let value: T
        do {
            value = try JSONDecoder().decode(T.self, from: data)
        } catch let e as AutoColorError {
            throw e
        } catch {
            throw AutoColorError.invalidConfiguration("JSON does not match \(T.self): \(error)")
        }
        let reencoded = try CanonicalJSONEncoder().encode(value)
        let known = try JSONSerialization.jsonObject(with: reencoded, options: [.fragmentsAllowed])
        if let path = firstUnknownKey(input: raw, known: known, path: "$") {
            throw AutoColorError.invalidConfiguration("unknown key at \(path)")
        }
        return value
    }

    static func firstUnknownKey(input: Any, known: Any, path: String) -> String? {
        if let i = input as? [String: Any] {
            guard let k = known as? [String: Any] else { return nil }
            for key in i.keys.sorted() {
                guard let kv = k[key] else { return "\(path).\(key)" }
                if let p = firstUnknownKey(input: i[key]!, known: kv, path: "\(path).\(key)") { return p }
            }
        } else if let i = input as? [Any], let k = known as? [Any] {
            for (idx, (a, b)) in zip(i, k).enumerated() {
                if let p = firstUnknownKey(input: a, known: b, path: "\(path)[\(idx)]") { return p }
            }
        }
        return nil
    }
}

/// Rejects unknown keys in hand-written `init(from:)` implementations.
package enum StrictKeys {
    struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { stringValue = "\(intValue)"; self.intValue = intValue }
    }

    package static func check<K: CodingKey & CaseIterable>(_ decoder: Decoder, allowed: K.Type) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        let names = Set(K.allCases.map(\.stringValue))
        if let bad = c.allKeys.first(where: { !names.contains($0.stringValue) }) {
            throw AutoColorError.invalidConfiguration("unknown key '\(bad.stringValue)'")
        }
    }
}
