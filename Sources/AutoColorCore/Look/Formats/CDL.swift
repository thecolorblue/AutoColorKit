import Foundation
import simd

/// ASC CDL XML family: `.cc` (one ColorCorrection), `.ccc` (ColorCorrectionCollection) and `.cdl`
/// (ColorDecisionList). Imports use ASC v1.2 clamping semantics (`CDL.Style.clamping`).
package struct CDLFormat: LookFormatReader, LookFormatWriter {
    let format: LookFormat

    package init(format: LookFormat) { self.format = format }

    // MARK: Reading

    struct Correction {
        var id: String?
        var description: String?
        var slope: SIMD3<Float>?
        var offset: SIMD3<Float>?
        var power: SIMD3<Float>?
        var saturation: Float?
    }

    final class Delegate: NSObject, XMLParserDelegate {
        var corrections = [Correction]()
        var current: Correction?
        var text = ""
        var error: LookError?
        var rootSeen = false
        weak var parser: XMLParser?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            rootSeen = true
            text = ""
            if name == "ColorCorrection" {
                current = Correction(id: attributes["id"])
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let line = parser.lineNumber
            func triple() -> SIMD3<Float>? {
                let t = text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { Float($0) }
                guard t.count == 3, t.allSatisfy(\.isFinite) else {
                    error = error ?? .parse(line: line, message: "\(name) needs three numbers")
                    return nil
                }
                return SIMD3(t[0], t[1], t[2])
            }
            switch name {
            case "Slope": current?.slope = triple()
            case "Offset": current?.offset = triple()
            case "Power": current?.power = triple()
            case "Saturation":
                guard let v = Float(text.trimmingCharacters(in: .whitespacesAndNewlines)), v.isFinite else {
                    error = error ?? .parse(line: line, message: "Saturation needs one number")
                    return
                }
                current?.saturation = v
            case "Description":
                if current != nil, current?.description == nil { current?.description = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            case "ColorCorrection":
                if let c = current { corrections.append(c) }
                current = nil
            default: break
            }
            text = ""
        }
    }

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        let parser = XMLParser(data: data)
        let d = Delegate()
        parser.delegate = d
        let ok = parser.parse()
        if let e = d.error { throw e }
        guard ok else {
            throw LookError.parse(line: parser.lineNumber, message: parser.parserError?.localizedDescription ?? "malformed XML")
        }
        guard !d.corrections.isEmpty else { throw LookError.parse(line: nil, message: "no ColorCorrection elements") }
        var warnings = [LookWarning]()
        let looks = try d.corrections.enumerated().map { i, c -> Look in
            if c.slope == nil && c.offset == nil && c.power == nil && c.saturation == nil {
                warnings.append(LookWarning(code: "emptyCorrection", message: "ColorCorrection \(c.id ?? "#\(i)") has no SOP or saturation"))
            }
            let cdl = CDL(slope: c.slope ?? .one, offset: c.offset ?? .zero, power: c.power ?? .one, saturation: c.saturation ?? 1, style: .clamping)
            do { try cdl.validate() } catch { throw LookError.parse(line: nil, message: "ColorCorrection \(c.id ?? "#\(i)"): \(error.localizedDescription)") }
            var meta = LookMetadata(description: c.description)
            if let id = c.id { meta.attributes["cdl.id"] = id }
            return Look(id: c.id, name: c.id, inputSpace: options.inputSpace, outputSpace: options.resolvedOutputSpace,
                        operations: [.cdl(cdl)], metadata: meta)
        }
        return ImportResult(value: LookSet(looks: looks), format: format, warnings: warnings)
    }

    // MARK: Writing

    package func fidelity(of look: Look) -> ExportFidelity? {
        if case .cdl = ExportBaking.singleOp(look) ?? .exposure(stops: 1) { return .exact }
        if look.simplified().operations.isEmpty { return .exact }
        return nil
    }

    package func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult {
        var warnings = [LookWarning]()
        var worst: Float = 0
        var fitted = false
        var entries = [(String, CDL, String?)]()
        let looks = format == .cc ? Array(set.looks.prefix(1)) : set.looks
        if format == .cc && set.looks.count > 1 {
            warnings.append(LookWarning(code: "multipleLooks", message: ".cc holds one correction; wrote the first"))
        }
        for (i, look) in looks.enumerated() {
            let id = look.id ?? look.metadata.attributes["cdl.id"] ?? "cc\(i + 1)"
            let ops = look.simplified().operations
            if ops.isEmpty {
                entries.append((id, .identity, look.metadata.description))
            } else if ops.count == 1, case .cdl(let c) = ops[0] {
                if c.style == .noClamp {
                    warnings.append(LookWarning(code: "clampStyle", message: "\(id): ASC CDL readers clamp to [0,1]; no-clamp style not stored"))
                }
                entries.append((id, c, look.metadata.description))
            } else if options.fitCDL {
                let (c, err) = Self.fit(look)
                worst = max(worst, err)
                fitted = true
                warnings.append(LookWarning(code: "fittedCDL", message: "\(id): fitted CDL (max error \(err))"))
                entries.append((id, c, look.metadata.description))
            } else {
                throw LookError.unsupportedExport("look '\(id)' is not a single CDL; enable fitCDL to approximate it")
            }
        }
        let xml = Self.xml(entries, format: format)
        return ExportResult(data: Data(xml.utf8), fidelity: fitted ? .fitted(maxError: worst) : .exact, warnings: warnings)
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func xml(_ entries: [(String, CDL, String?)], format: LookFormat) -> String {
        let f = ExportBaking.fmt
        func v(_ x: SIMD3<Float>) -> String { "\(f(x.x)) \(f(x.y)) \(f(x.z))" }
        func cc(_ e: (String, CDL, String?), indent: String) -> String {
            var s = "\(indent)<ColorCorrection id=\"\(escape(e.0))\">\n"
            if let d = e.2 { s += "\(indent)  <Description>\(escape(d))</Description>\n" }
            s += "\(indent)  <SOPNode>\n\(indent)    <Slope>\(v(e.1.slope))</Slope>\n\(indent)    <Offset>\(v(e.1.offset))</Offset>\n"
            s += "\(indent)    <Power>\(v(e.1.power))</Power>\n\(indent)  </SOPNode>\n"
            s += "\(indent)  <SatNode>\n\(indent)    <Saturation>\(f(e.1.saturation))</Saturation>\n\(indent)  </SatNode>\n"
            return s + "\(indent)</ColorCorrection>\n"
        }
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        switch format {
        case .cc:
            out += cc(entries[0], indent: "").replacingOccurrences(of: "<ColorCorrection id", with: "<ColorCorrection xmlns=\"urn:ASC:CDL:v1.01\" id")
        case .ccc:
            out += "<ColorCorrectionCollection xmlns=\"urn:ASC:CDL:v1.01\">\n"
            for e in entries { out += cc(e, indent: "  ") }
            out += "</ColorCorrectionCollection>\n"
        default:
            out += "<ColorDecisionList xmlns=\"urn:ASC:CDL:v1.01\">\n"
            for e in entries { out += "  <ColorDecision>\n" + cc(e, indent: "    ") + "  </ColorDecision>\n" }
            out += "</ColorDecisionList>\n"
        }
        return out
    }

    /// Fits a CDL to a look: per-channel power by grid search with least-squares slope/offset, then saturation.
    package static func fit(_ look: Look) -> (CDL, Float) {
        let chain = look.prepared
        let xs = (1...63).map { Double($0) / 64 }
        let greys = xs.map { chain.apply(Vec3(repeating: $0)) }
        var slope = Vec3.one, offset = Vec3.zero, power = Vec3.one
        for c in 0..<3 {
            var best = (Double.infinity, 1.0, 0.0, 1.0)
            for pi in 0...150 {
                let p = 0.5 + Double(pi) * 0.01
                let ys = greys.map { pow(max($0[c], 0), 1 / p) }
                let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
                let sxx = xs.reduce(0) { $0 + ($1 - mx) * ($1 - mx) }
                let sxy = zip(xs, ys).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) }
                let s = max(sxy / sxx, 0), o = my - s * mx
                let err = zip(xs, greys).reduce(0) { acc, e in
                    let pred = pow(min(max(s * e.0 + o, 0), 1), p)
                    return acc + (pred - e.1[c]) * (pred - e.1[c])
                }
                if err < best.0 { best = (err, s, o, p) }
            }
            slope[c] = best.1
            offset[c] = best.2
            power[c] = best.3
        }
        var cdl = CDL(slope: slope.float, offset: offset.float, power: power.float, saturation: 1, style: .clamping)
        var rng = SplitMix64(seed: 0xCD1_F17)
        let probes = (0..<512).map { _ in Vec3(rng.nextUniform(), rng.nextUniform(), rng.nextUniform()) }
        var bestSat = (Double.infinity, 1.0)
        for si in 0...200 {
            let s = Double(si) * 0.01
            cdl.saturation = Float(s)
            let err = probes.reduce(0) { $0 + simd_length_squared(LookMath.cdl($1, cdl) - chain.apply($1)) }
            if err < bestSat.0 { bestSat = (err, s) }
        }
        cdl.saturation = Float(bestSat.1)
        let maxErr = probes.map { simd_reduce_max(simd_abs(LookMath.cdl($0, cdl) - chain.apply($0))) }.max() ?? 0
        return (cdl, Float(maxErr))
    }
}
