import Foundation

/// Resolves LUT assets relative to a caller-supplied root and verifies hashes (G.2, B.4).
public struct LUTAssetStore: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    /// Writes the LUT as `luts/<id>.cube` and returns its portable reference.
    public func save(_ loaded: LoadedLUT) throws -> LUTAssetReference {
        let rel = "luts/\(loaded.descriptor.id.uuidString.lowercased()).cube"
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(CubeFile.write(loaded.lut).utf8)
        if FileManager.default.fileExists(atPath: url.path) {
            // H.4: identical bytes are idempotent; different bytes under the same ID are an error, never overwritten.
            let existing = try Data(contentsOf: url)
            guard existing == data else {
                throw AutoColorError.invalidConfiguration("LUT asset \(rel) already exists with different contents")
            }
        } else {
            try data.write(to: url, options: .withoutOverwriting)
        }
        return LUTAssetReference(id: loaded.descriptor.id, relativePath: rel, sha256: Hashing.sha256Hex(data),
                                 descriptor: loaded.descriptor)
    }

    /// Loads and verifies a referenced LUT.
    public func load(_ ref: LUTAssetReference) throws -> LoadedLUT {
        try ref.validatePath()
        let url = root.appendingPathComponent(ref.relativePath)
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw AutoColorError.invalidConfiguration("LUT asset missing at \(ref.relativePath)")
        }
        guard Hashing.sha256Hex(data) == ref.sha256 else {
            throw AutoColorError.invalidConfiguration("LUT asset hash mismatch for \(ref.relativePath)")
        }
        guard let text = String(data: data, encoding: .utf8) else { throw AutoColorError.unsupportedLUTFormat("not UTF-8") }
        return try LoadedLUT(descriptor: ref.descriptor, lut: CubeFile.parse(text))
    }
}
