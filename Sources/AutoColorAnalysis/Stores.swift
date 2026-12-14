import AutoColorCore
import Foundation

/// Bounded proxy storage with disk spill (D.2). Proxies are 256×144 RGBA Float16, interleaved row-major.
public actor ProxyStore {
    public static let proxyByteCount = 256 * 144 * 4 * 2
    private let maxInRAM: Int
    private var live: [Int: [Float16]] = [:]
    private var order: [Int] = []
    private var spilled: Set<Int> = []
    private var meta: [Int: ProxyReference] = [:]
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
        meta[idx] = ProxyReference(index: idx, timestamp: timestamp, shotID: shotID)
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
        try writeIndex()
    }

    /// D.2: `index.json` beside `proxies.bin` lists every spilled proxy (index, timestamp, shot, byte offset).
    private func writeIndex() throws {
        guard let directory else { return }
        struct Entry: Codable { var index: Int; var shotID: Int; var timestamp: MediaTimestamp; var byteOffset: Int }
        struct Index: Codable { var schemaVersion = 1; var proxyByteCount: Int; var entries: [Entry] }
        let entries = spilled.sorted().compactMap { i in meta[i].map { Entry(index: i, shotID: $0.shotID, timestamp: $0.timestamp, byteOffset: i * Self.proxyByteCount) } }
        let data = try CanonicalJSONEncoder().encode(Index(proxyByteCount: Self.proxyByteCount, entries: entries))
        try data.write(to: directory.appendingPathComponent("index.json"), options: .atomic)
    }

    public func load(_ reference: ProxyReference) throws -> [Float16] {
        guard !closed else { throw AutoColorError.invalidConfiguration("proxy store closed") }
        if let px = live[reference.index] { return px }
        guard spilled.contains(reference.index), let handle else {
            throw AutoColorError.invalidConfiguration("unknown proxy \(reference.index)")
        }
        try handle.seek(toOffset: UInt64(reference.index * Self.proxyByteCount))
        // `read(upToCount:)` returns an autoreleased buffer; copy out and drain it here so repeated loads in long async
        // solve loops do not accumulate (P5 footprint plateau).
        return try autoreleasepool {
            guard let data = try handle.read(upToCount: Self.proxyByteCount), data.count == Self.proxyByteCount else {
                throw AutoColorError.validationFailed("short proxy read")
            }
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
        }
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

/// Keyframe statistics records by shot, paged by 64 (G.2). Disk-backed from the first append: records are JSON Lines
/// in a temporary file with a fixed-width little-endian `UInt64` byte-offset index. At most two pages stay in RAM,
/// evicting the least recently used (lower page number breaks ties). `close()` is idempotent and deletes owned files.
public actor AnalysisRecordStore {
    public static let pageSize = 64
    static let maxPagesInRAM = 2

    private struct Line: Codable { var stats: KeyframeStatistics; var proxy: ProxyReference }
    private struct PageKey: Hashable { var shot: Int; var page: Int }

    private var directory: URL?
    private var data: FileHandle?
    private var index: FileHandle?
    private var recordCount = 0
    private var dataLength: UInt64 = 0
    /// Per shot: first global record number and count (records are appended in shot/time order).
    private var shotRanges: [Int: (first: Int, count: Int)] = [:]
    private var lastShot: Int?
    private var cache: [PageKey: [Line]] = [:]
    private var lru: [PageKey] = []
    private var closed = false
    private(set) package var pageLoads = 0

    package init() {}

    private func open() throws {
        guard data == nil else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AutoColorKit-records-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let d = dir.appendingPathComponent("records.jsonl"), i = dir.appendingPathComponent("records.idx")
        FileManager.default.createFile(atPath: d.path, contents: nil)
        FileManager.default.createFile(atPath: i.path, contents: nil)
        data = try FileHandle(forUpdating: d)
        index = try FileHandle(forUpdating: i)
        directory = dir
    }

    /// Appends one record (shot/time order). Throws `.memoryBudgetExceeded` past the H.2 caps.
    package func append(_ s: KeyframeStatistics, proxy: ProxyReference) throws {
        guard !closed else { throw AutoColorError.invalidConfiguration("record store closed") }
        if let last = lastShot, s.shotID < last { throw AutoColorError.invalidConfiguration("records must be appended in shot order") }
        guard recordCount < GradeTimeline.maxKeyframes else { throw AutoColorError.memoryBudgetExceeded("more than 1M keyframes") }
        if shotRanges[s.shotID] == nil && shotRanges.count >= GradeTimeline.maxShots {
            throw AutoColorError.memoryBudgetExceeded("more than 100k shots")
        }
        try open()
        guard let data, let index else { return }
        var line = try JSONEncoder().encode(Line(stats: s, proxy: proxy))
        line.append(0x0A)
        try data.seek(toOffset: dataLength)
        try data.write(contentsOf: line)
        var off = dataLength.littleEndian
        try index.seek(toOffset: UInt64(recordCount) * 8)
        try index.write(contentsOf: Data(bytes: &off, count: 8))
        dataLength += UInt64(line.count)
        let r = shotRanges[s.shotID] ?? (recordCount, 0)
        shotRanges[s.shotID] = (r.first, r.count + 1)
        lastShot = s.shotID
        recordCount += 1
        // The page this record lands in may be cached: invalidate it.
        let key = PageKey(shot: s.shotID, page: (r.count) / Self.pageSize)
        cache[key] = nil
        lru.removeAll { $0 == key }
    }

    private func offset(_ record: Int) throws -> UInt64 {
        guard let index else { throw AutoColorError.invalidConfiguration("empty store") }
        try index.seek(toOffset: UInt64(record) * 8)
        guard let d = try index.read(upToCount: 8), d.count == 8 else { throw AutoColorError.validationFailed("short index read") }
        return d.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
    }

    private func page(shot: Int, page: Int) throws -> [Line] {
        guard !closed else { throw AutoColorError.invalidConfiguration("record store closed") }
        guard page >= 0 else { throw AutoColorError.invalidConfiguration("negative page") }
        let key = PageKey(shot: shot, page: page)
        if let hit = cache[key] {
            lru.removeAll { $0 == key }
            lru.append(key)
            return hit
        }
        guard let r = shotRanges[shot], page * Self.pageSize < r.count, let data else { return [] }
        let first = r.first + page * Self.pageSize
        let last = min(r.first + r.count, first + Self.pageSize)
        var lines = [Line]()
        let decoder = JSONDecoder()
        for rec in first..<last {
            let start = try offset(rec)
            let end = rec + 1 < recordCount ? try offset(rec + 1) : dataLength
            try data.seek(toOffset: start)
            // Drain the autoreleased read buffer per record: ~300 KB each, and every solver pass reloads a shot's records.
            let line = try autoreleasepool { () throws -> Line in
                guard let bytes = try data.read(upToCount: Int(end - start)) else { throw AutoColorError.validationFailed("short record read") }
                return try decoder.decode(Line.self, from: bytes.dropLast())
            }
            lines.append(line)
        }
        pageLoads += 1
        cache[key] = lines
        lru.append(key)
        while cache.count > Self.maxPagesInRAM, let victim = lru.min(by: { a, b in
            let ia = lru.firstIndex(of: a)!, ib = lru.firstIndex(of: b)!
            return ia != ib ? ia < ib : a.page < b.page
        }) {
            cache[victim] = nil
            lru.removeAll { $0 == victim }
        }
        return lines
    }

    public func statistics(shotID: Int, page: Int) throws -> [KeyframeStatistics] { try self.page(shot: shotID, page: page).map(\.stats) }

    public func proxies(shotID: Int, page: Int) throws -> [ProxyReference] { try self.page(shot: shotID, page: page).map(\.proxy) }

    /// All statistics of a shot across pages.
    package func allStatistics(shotID: Int) throws -> [KeyframeStatistics] {
        let n = shotRanges[shotID]?.count ?? 0
        return try (0..<((n + Self.pageSize - 1) / Self.pageSize)).flatMap { try statistics(shotID: shotID, page: $0) }
    }

    package func allProxies(shotID: Int) throws -> [ProxyReference] {
        let n = shotRanges[shotID]?.count ?? 0
        return try (0..<((n + Self.pageSize - 1) / Self.pageSize)).flatMap { try proxies(shotID: shotID, page: $0) }
    }

    package var cachedPageCount: Int { cache.count }
    package var count: Int { recordCount }
    package var backingDirectory: URL? { directory }

    public func close() throws {
        guard !closed else { return }
        closed = true
        cache.removeAll()
        try data?.close()
        try index?.close()
        data = nil
        index = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    deinit {
        try? data?.close()
        try? index?.close()
        if let directory { try? FileManager.default.removeItem(at: directory) }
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
    /// Resolved chroma siting of the source (H.2).
    public let inputChromaSiting: ChromaSiting?
    /// Presentation timestamp of the first decoded frame; timeline time 0 (H.2).
    public let firstPTS: MediaTimestamp
    /// Vision request revision used during analysis (`nil` when Vision did not run).
    public let visionRevision: Int?

    package init(assetURL: URL?, sourceSHA256: String, shots: [ShotRange], boundaries: [ShotBoundary],
                 recordStore: AnalysisRecordStore, proxyStore: ProxyStore, inputProfile: ColorSpaceProfile,
                 inputNormalization: InputNormalization, durationSeconds: Double, flashRanges: [ClosedRange<Double>],
                 diagnostics: [Diagnostic], inputChromaSiting: ChromaSiting? = nil,
                 firstPTS: MediaTimestamp = MediaTimestamp(value: 0, timescale: 600), visionRevision: Int? = nil) {
        self.visionRevision = visionRevision
        self.inputChromaSiting = inputChromaSiting
        self.firstPTS = firstPTS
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
