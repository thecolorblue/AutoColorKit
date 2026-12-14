@testable import AutoColorCore
import Foundation
import Testing

@Suite("Streaming file hash")
struct StreamingHashTests {
    @Test("Chunked file SHA-256 equals the in-memory digest across chunk boundaries")
    func matchesInMemory() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hash-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        // 4 MiB chunks: cover an exact multiple plus a partial tail.
        let data = Data((0..<(8 << 20) + 12345).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        try data.write(to: url)
        #expect(try Hashing.sha256Hex(fileURL: url) == Hashing.sha256Hex(data))
        let empty = url.appendingPathExtension("empty")
        defer { try? FileManager.default.removeItem(at: empty) }
        try Data().write(to: empty)
        #expect(try Hashing.sha256Hex(fileURL: empty) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }
}
