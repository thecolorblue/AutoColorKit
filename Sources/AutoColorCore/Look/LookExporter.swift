import Foundation
import simd

/// How faithfully an export represents the look.
public enum ExportFidelity: Sendable, Hashable {
    /// Every operation is represented natively.
    case exact
    /// The chain was baked to sampled data; `maxError` against `Look.evaluate`.
    case baked(maxError: Float)
    /// Parameters were fitted (e.g. CDL from a non-CDL look); `maxError` against `Look.evaluate`.
    case fitted(maxError: Float)

    public var isExact: Bool { self == .exact }
}

/// Export result: bytes, fidelity and warnings.
public struct ExportResult: Sendable {
    public let data: Data
    public let fidelity: ExportFidelity
    public let warnings: [LookWarning]

    public init(data: Data, fidelity: ExportFidelity, warnings: [LookWarning]) {
        self.data = data
        self.fidelity = fidelity
        self.warnings = warnings
    }
}

public struct LookExportOptions: Sendable, Hashable {
    /// 3D LUT size used when baking.
    public var lutSize: Int
    /// 1D LUT size used when baking 1D formats.
    public var lut1DSize: Int
    /// Fit a CDL to non-CDL looks instead of throwing (CDL formats only).
    public var fitCDL: Bool
    /// Use a log shaper when baking looks whose input is linear or HDR.
    public var useShaperForWideInput: Bool
    public var title: String?

    public init(lutSize: Int = 33, lut1DSize: Int = 4096, fitCDL: Bool = false, useShaperForWideInput: Bool = true, title: String? = nil) {
        self.lutSize = lutSize
        self.lut1DSize = lut1DSize
        self.fitCDL = fitCDL
        self.useShaperForWideInput = useShaperForWideInput
        self.title = title
    }
}

package protocol LookFormatWriter: Sendable {
    func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult
    /// Predicted fidelity without producing bytes (`nil` = cannot export).
    func fidelity(of look: Look) -> ExportFidelity?
}

/// Stateless exporter facade (Update Plan §8).
public enum LookExporter {
    package static func writer(for format: LookFormat) throws -> any LookFormatWriter {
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
        case .hdr10PlusJSON: throw LookError.unsupportedExport("HDR10+ JSON is import-only")
        }
    }

    public static func export(_ look: Look, as format: LookFormat, options: LookExportOptions = LookExportOptions()) throws -> ExportResult {
        try writer(for: format).write(LookSet(looks: [look]), options: options)
    }

    /// Exports several looks into a container format (`.ccc`, `.look.json` set); single-look formats use the first.
    public static func export(_ set: LookSet, as format: LookFormat, options: LookExportOptions = LookExportOptions()) throws -> ExportResult {
        guard !set.looks.isEmpty else { throw LookError.unsupportedExport("empty look set") }
        return try writer(for: format).write(set, options: options)
    }

    /// Predicted fidelity of exporting `look` as `format` (`nil` = not exportable without options such as `fitCDL`).
    public static func fidelity(of look: Look, as format: LookFormat) -> ExportFidelity? {
        (try? writer(for: format))?.fidelity(of: look)
    }
}

// MARK: - Shared baking helpers for writers

package enum ExportBaking {
    /// Whether the look's input carries values outside `[0,1]` (linear or HDR), so a shaper is advisable.
    package static func needsShaper(_ look: Look) -> Bool {
        look.inputSpace.transfer.isLinear || look.inputSpace.isHDR
    }

    /// Bakes to a 3D LUT, with a log shaper for wide inputs when allowed. Returns warnings for lossy cases.
    package static func bake3D(_ look: Look, options: LookExportOptions, allowShaper: Bool) throws -> (BakeResult, [LookWarning]) {
        var warnings = [LookWarning]()
        var shaper: LUT1D?
        if needsShaper(look) {
            if allowShaper && options.useShaperForWideInput {
                shaper = try Look.logShaper(maxValue: look.inputSpace.isHDR ? 50 : 64)
            } else {
                warnings.append(LookWarning(code: "shaperRecommended",
                                            message: "input is linear/HDR; baking without a shaper clips values above 1"))
            }
        }
        let r = try look.baked(size: options.lutSize, shaper: shaper)
        warnings.append(LookWarning(code: "baked", message: "look baked to \(options.lutSize)³ (max error \(r.maxError))"))
        return (r, warnings)
    }

    /// Single sampled-op looks (ignoring identities) that a LUT format can store exactly.
    package static func singleOp(_ look: Look) -> ColorOperation? {
        let ops = look.simplified().operations
        return ops.count == 1 ? ops[0] : nil
    }

    /// Bakes a per-channel 1D LUT (valid only for looks without channel crosstalk; error is measured on 3D probes).
    package static func bake1D(_ look: Look, size: Int, domainMin: Float = 0, domainMax: Float = 1) throws -> (LUT1D, Float) {
        let chain = look.prepared
        let lut = try LUT1D.generate(size: size, domainMin: SIMD3(repeating: domainMin), domainMax: SIMD3(repeating: domainMax)) { v in
            Vec3(chain.apply(Vec3(repeating: v.x)).x, chain.apply(Vec3(repeating: v.y)).y, chain.apply(Vec3(repeating: v.z)).z)
        }
        var rng = SplitMix64(seed: 0x1D_BA4E)
        var maxErr = 0.0
        for _ in 0..<2048 {
            let x = Vec3(rng.nextUniform(), rng.nextUniform(), rng.nextUniform()) * Double(domainMax - domainMin) + Double(domainMin)
            maxErr = max(maxErr, simd_reduce_max(simd_abs(lut.sample(x) - chain.apply(x))))
        }
        return (lut, Float(maxErr))
    }

    /// Float formatting used by text writers (shortest round-trip, canonical).
    package static func fmt(_ x: Float) -> String { CanonicalJSONEncoder.formatNumber((x == 0 ? 0 : x).description) }
}

// MARK: - .look.json

package struct LookJSONFormat: LookFormatReader, LookFormatWriter {
    package init() {}

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if raw?["looks"] != nil {
            let set = try StrictJSONDecoding.decode(LookSet.self, from: data, supportedSchemaVersions: Look.supportedSchemaVersions)
            return ImportResult(value: set, format: .lookJSON, warnings: set.looks.flatMap { $0.validate() })
        }
        let look = try StrictJSONDecoding.decode(Look.self, from: data, supportedSchemaVersions: Look.supportedSchemaVersions)
        return ImportResult(value: LookSet(looks: [look]), format: .lookJSON, warnings: look.validate())
    }

    package func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult {
        let data = set.looks.count == 1 ? try CanonicalJSONEncoder().encode(set.looks[0]) : try CanonicalJSONEncoder().encode(set)
        return ExportResult(data: data, fidelity: .exact, warnings: [])
    }

    package func fidelity(of look: Look) -> ExportFidelity? { .exact }
}
