import AutoColorCore
import Foundation

/// Store-relative proxy handle (G.2).
public struct ProxyReference: Sendable, Codable, Hashable {
    public var index: Int
    public var timestamp: MediaTimestamp
    public var shotID: Int
}

/// Bounded proxy storage with disk spill (D.2). Proxies are 256×144 RGBA Float16, interleaved row-major.
public actor ProxyStore {
    public static let proxyByteCount = 256 * 144 * 4 * 2
    private let maxInRAM: Int
    private var live: [Int: [Float16]] = [:]
    private var order: [Int] = []
    private var spilled: Set<Int> = []
    private var count = 0
    private var directory: URL?
    private var handle: FileHandle?
    private var closed = false

    package init(maxInRAM: Int) {
        self.maxInRAM = max(1, maxInRAM)
    }

    package func store(pixels: [Float16], timestamp: MediaTimestamp, shotID: Int) throws -> ProxyReference {
        guard !closed else { throw AutoColorError.invalidConfiguration("proxy store closed") }
        guard pixels.count == 256 * 144 * 4 else { throw AutoColorError.invalidConfiguration("proxy must be 256×144 RGBA") }
        let idx = count
        count += 1
        live[idx] = pixels
        order.append(idx)
        while live.count > maxInRAM, let oldest = order.first {
            order.removeFirst()
            try spill(oldest)
        }
        return ProxyReference(index: idx, timestamp: timestamp, shotID: shotID)
    }

    private func spill(_ idx: Int) throws {
        guard let px = live.removeValue(forKey: idx) else { return }
        if handle == nil {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AutoColorKit-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("proxies.bin")
            FileManager.default.createFile(atPath: file.path, contents: nil)
            handle = try FileHandle(forUpdating: file)
            directory = dir
        }
        guard let handle else { return }
        try handle.seek(toOffset: UInt64(idx * Self.proxyByteCount))
        try px.withUnsafeBytes { try handle.write(contentsOf: Data($0)) }
        spilled.insert(idx)
    }

    public func load(_ reference: ProxyReference) throws -> [Float16] {
        guard !closed else { throw AutoColorError.invalidConfiguration("proxy store closed") }
        if let px = live[reference.index] { return px }
        guard spilled.contains(reference.index), let handle else {
            throw AutoColorError.invalidConfiguration("unknown proxy \(reference.index)")
        }
        try handle.seek(toOffset: UInt64(reference.index * Self.proxyByteCount))
        guard let data = try handle.read(upToCount: Self.proxyByteCount), data.count == Self.proxyByteCount else {
            throw AutoColorError.validationFailed("short proxy read")
        }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
    }

    package var spilledCount: Int { spilled.count }
    package var spillDirectory: URL? { directory }

    public func close() throws {
        guard !closed else { return }
        closed = true
        live.removeAll()
        try handle?.close()
        handle = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    deinit {
        try? handle?.close()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }
}

/// Keyframe statistics records by shot, paged by 64 (G.2). In-memory in this build (see README).
public actor AnalysisRecordStore {
    private var stats: [Int: [KeyframeStatistics]] = [:]
    private var proxies: [Int: [ProxyReference]] = [:]
    private var closed = false

    package init() {}

    package func append(_ s: KeyframeStatistics, proxy: ProxyReference) {
        stats[s.shotID, default: []].append(s)
        proxies[s.shotID, default: []].append(proxy)
    }

    public func statistics(shotID: Int, page: Int) throws -> [KeyframeStatistics] {
        guard !closed else { throw AutoColorError.invalidConfiguration("record store closed") }
        guard page >= 0 else { throw AutoColorError.invalidConfiguration("negative page") }
        return Array((stats[shotID] ?? []).dropFirst(page * 64).prefix(64))
    }

    public func proxies(shotID: Int, page: Int) throws -> [ProxyReference] {
        guard !closed else { throw AutoColorError.invalidConfiguration("record store closed") }
        guard page >= 0 else { throw AutoColorError.invalidConfiguration("negative page") }
        return Array((proxies[shotID] ?? []).dropFirst(page * 64).prefix(64))
    }

    /// All statistics of a shot across pages.
    package func allStatistics(shotID: Int) -> [KeyframeStatistics] { stats[shotID] ?? [] }
    package func allProxies(shotID: Int) -> [ProxyReference] { proxies[shotID] ?? [] }

    public func close() {
        closed = true
        stats.removeAll()
        proxies.removeAll()
    }
}

/// Whole-asset analysis result (G.2).
public struct AnalyzedScene: Sendable {
    public let assetURL: URL?
    public let sourceSHA256: String
    public let shots: [ShotRange]
    public let boundaries: [ShotBoundary]
    public let recordStore: AnalysisRecordStore
    public let proxyStore: ProxyStore
    public let inputProfile: ColorSpaceProfile
    public let inputNormalization: InputNormalization
    public let durationSeconds: Double
    public let flashRanges: [ClosedRange<Double>]
    public let diagnostics: [Diagnostic]

    package init(assetURL: URL?, sourceSHA256: String, shots: [ShotRange], boundaries: [ShotBoundary],
                 recordStore: AnalysisRecordStore, proxyStore: ProxyStore, inputProfile: ColorSpaceProfile,
                 inputNormalization: InputNormalization, durationSeconds: Double, flashRanges: [ClosedRange<Double>],
                 diagnostics: [Diagnostic]) {
        self.assetURL = assetURL
        self.sourceSHA256 = sourceSHA256
        self.shots = shots
        self.boundaries = boundaries
        self.recordStore = recordStore
        self.proxyStore = proxyStore
        self.inputProfile = inputProfile
        self.inputNormalization = inputNormalization
        self.durationSeconds = durationSeconds
        self.flashRanges = flashRanges
        self.diagnostics = diagnostics
    }

    /// Converts a stored Float16 RGBA proxy into linear DWG RGB.
    package static func rgb(fromProxy px: [Float16]) -> [SIMD3<Float>] {
        stride(from: 0, to: px.count, by: 4).map { SIMD3(Float(px[$0]), Float(px[$0 + 1]), Float(px[$0 + 2])) }
    }
}
