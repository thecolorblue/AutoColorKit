import Foundation

/// Interchange formats (Update Plan §5 / §8).
public enum LookFormat: String, Sendable, Hashable, Codable, CaseIterable {
    // P0
    case lookJSON, cube, cdl, cc, ccc
    // P1
    case clf, ctf, spi1d, spi3d
    // P2
    case threeDL, csp, acv, haldCLUT
    // P3 (read-only)
    case hdr10PlusJSON

    /// File extensions (lowercase, without dot).
    public var fileExtensions: [String] {
        switch self {
        case .lookJSON: return ["look.json"]
        case .cube: return ["cube"]
        case .cdl: return ["cdl"]
        case .cc: return ["cc"]
        case .ccc: return ["ccc"]
        case .clf: return ["clf"]
        case .ctf: return ["ctf"]
        case .spi1d: return ["spi1d"]
        case .spi3d: return ["spi3d"]
        case .threeDL: return ["3dl"]
        case .csp: return ["csp"]
        case .acv: return ["acv"]
        case .haldCLUT: return ["png", "tif", "tiff"]
        case .hdr10PlusJSON: return ["json"]
        }
    }

    public var isWritable: Bool { self != .hdr10PlusJSON }
}

/// Result of an import: the value plus non-fatal warnings.
public struct ImportResult<Value: Sendable>: Sendable {
    public let value: Value
    public let format: LookFormat
    public let warnings: [LookWarning]

    public init(value: Value, format: LookFormat, warnings: [LookWarning]) {
        self.value = value
        self.format = format
        self.warnings = warnings
    }
}

/// How to interpret files that carry no color-space metadata (`.cube`, `.3dl`, CDL, …).
public struct LookImportOptions: Sendable, Hashable {
    public var inputSpace: ColorSpace
    /// `nil` = same as `inputSpace`.
    public var outputSpace: ColorSpace?

    public init(inputSpace: ColorSpace = .dwgDI, outputSpace: ColorSpace? = nil) {
        self.inputSpace = inputSpace
        self.outputSpace = outputSpace
    }

    public var resolvedOutputSpace: ColorSpace { outputSpace ?? inputSpace }
}

/// Internal reader protocol; each format reads into a `LookSet` (single-look formats return one look).
package protocol LookFormatReader: Sendable {
    func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet>
}

/// Stateless importer facade (Update Plan §5). All entry points take `Data`; `URL` overloads are thin conveniences.
public enum LookImporter {
    /// Detects a format from content, using the file extension as a tiebreaker.
    public static func detectFormat(_ data: Data, fileExtension: String? = nil) -> LookFormat? {
        let ext = fileExtension?.lowercased()
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        let trimmed = head.drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) || data.starts(with: [0x49, 0x49, 0x2A, 0x00]) || data.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) {
            return .haldCLUT
        }
        if ext == "acv" { return .acv }
        if trimmed.hasPrefix("{") {
            if head.contains("\"SceneInfo\"") || head.contains("\"JSONInfo\"") || head.contains("ToneMapping") { return .hdr10PlusJSON }
            return .lookJSON
        }
        if trimmed.hasPrefix("<") {
            if head.contains("<ProcessList") { return ext == "ctf" ? .ctf : .clf }
            if head.contains("<ColorCorrectionCollection") { return .ccc }
            if head.contains("<ColorDecisionList") { return .cdl }
            if head.contains("<ColorCorrection") { return .cc }
            return nil
        }
        if trimmed.hasPrefix("CSPLUTV100") { return .csp }
        if trimmed.hasPrefix("Version") && head.contains("From") { return ext == "spi3d" ? .spi3d : (head.contains("Components") ? .spi1d : .spi3d) }
        if let ext, let f = LookFormat.allCases.first(where: { $0.fileExtensions.contains(ext) }), f != .haldCLUT, f != .hdr10PlusJSON {
            return f
        }
        if head.contains("LUT_3D_SIZE") || head.contains("LUT_1D_SIZE") { return .cube }
        if data.count >= 4, data[data.startIndex] == 0, data[data.startIndex + 1] == 4 { return .acv }
        return nil
    }

    package static func reader(for format: LookFormat) -> any LookFormatReader {
        switch format {
        case .lookJSON: return LookJSONFormat()
        case .cube: return CubeFormat()
        case .cdl, .cc, .ccc: return CDLFormat(format: format)
        case .clf, .ctf: return CLFFormat(format: format)
        case .spi1d, .spi3d: return SPIFormat(format: format)
        case .threeDL: return ThreeDLFormat()
        case .csp: return CSPFormat()
        case .acv: return ACVFormat()
        case .haldCLUT: return HaldCLUTFormat()
        case .hdr10PlusJSON: return HDR10PlusFormat()
        }
    }

    private static func resolve(_ data: Data, _ format: LookFormat?, _ ext: String?) throws -> LookFormat {
        if let format { return format }
        guard let f = detectFormat(data, fileExtension: ext) else { throw LookError.unsupportedFormat("cannot detect look format") }
        return f
    }

    /// Imports every look in the data.
    public static func importLookSet(_ data: Data, format: LookFormat? = nil, fileExtension: String? = nil,
                                     options: LookImportOptions = LookImportOptions()) throws -> ImportResult<LookSet> {
        let f = try resolve(data, format, fileExtension)
        let r = try reader(for: f).read(data, options: options)
        guard !r.value.looks.isEmpty else { throw LookError.parse(line: nil, message: "no looks found") }
        return r
    }

    /// Imports a single look; multi-look files return the first with a `multipleLooks` warning.
    public static func importLook(_ data: Data, format: LookFormat? = nil, fileExtension: String? = nil,
                                  options: LookImportOptions = LookImportOptions()) throws -> ImportResult<Look> {
        let set = try importLookSet(data, format: format, fileExtension: fileExtension, options: options)
        var warnings = set.warnings
        if set.value.looks.count > 1 {
            warnings.append(LookWarning(code: "multipleLooks", message: "file holds \(set.value.looks.count) looks; using the first"))
        }
        return ImportResult(value: set.value.looks[0], format: set.format, warnings: warnings)
    }

    /// Imports several files and chains them in order with `Look.then`.
    public static func importChain(_ items: [(data: Data, fileExtension: String?)], options: LookImportOptions = LookImportOptions(),
                                   conversion: ConversionOptions = ConversionOptions()) throws -> ImportResult<Look> {
        guard let first = items.first else { throw LookError.invalidOperation("empty chain") }
        var r = try importLook(first.data, fileExtension: first.fileExtension, options: options)
        var look = r.value
        var warnings = r.warnings
        for item in items.dropFirst() {
            r = try importLook(item.data, fileExtension: item.fileExtension, options: options)
            look = try look.then(r.value, options: conversion)
            warnings += r.warnings
        }
        return ImportResult(value: look, format: r.format, warnings: warnings)
    }

    // MARK: URL conveniences

    static func ext(_ url: URL) -> String {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".look.json") ? "look.json" : url.pathExtension.lowercased()
    }

    public static func importLook(contentsOf url: URL, options: LookImportOptions = LookImportOptions()) throws -> ImportResult<Look> {
        try importLook(try Data(contentsOf: url), fileExtension: ext(url), options: options)
    }

    public static func importLookSet(contentsOf url: URL, options: LookImportOptions = LookImportOptions()) throws -> ImportResult<LookSet> {
        try importLookSet(try Data(contentsOf: url), fileExtension: ext(url), options: options)
    }
}

/// Line-oriented text helpers with 1-based line numbers for typed errors.
package struct TextLines {
    package let lines: [(number: Int, text: Substring)]

    package init(_ data: Data) throws {
        guard let s = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw LookError.parse(line: nil, message: "not text")
        }
        var out = [(Int, Substring)]()
        var n = 0
        for raw in s.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            n += 1
            out.append((n, raw))
        }
        lines = out
    }

    package static func tokens(_ s: Substring, comment: Character? = "#") -> [Substring] {
        var line = s
        if let c = comment, let i = line.firstIndex(of: c) { line = line[..<i] }
        return line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," })
    }

    package static func float(_ t: Substring, line: Int) throws -> Float {
        guard let v = Float(t), v.isFinite else { throw LookError.parse(line: line, message: "invalid number '\(t)'") }
        return v
    }
}

