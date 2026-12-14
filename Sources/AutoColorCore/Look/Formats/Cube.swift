import Foundation
import simd

/// General interchange `.cube` reader/writer (Adobe / Resolve dialects): 1D, 3D, combined 1D+3D,
/// `LUT_1D_INPUT_RANGE` / `LUT_3D_INPUT_RANGE`, `DOMAIN_MIN/MAX`, any 3D size 2...129. Separate from the pipeline's
/// 17³/33³ `CubeFile` parser; 3D sampling shares the G.7 tetrahedral code in `LUT3D`.
package struct CubeFormat: LookFormatReader, LookFormatWriter {
    package init() {}

    // MARK: Reading

    package struct Parsed {
        var title: String?
        var size1D: Int?
        var size3D: Int?
        var domainMin: SIMD3<Float>?
        var domainMax: SIMD3<Float>?
        var range1D: (Float, Float)?
        var range3D: (Float, Float)?
        var values: [SIMD3<Float>] = []
        var firstDataLine = 0
    }

    package static func parse(_ data: Data) throws -> Parsed {
        var p = Parsed()
        var buf = [CChar](repeating: 0, count: data.count + 1)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress { memcpy(&buf, base, data.count) }
        }
        try buf.withUnsafeMutableBufferPointer { b in
            let base = b.baseAddress!
            let n = data.count
            var i = 0
            var line = 0
            while i < n {
                line += 1
                var end = i
                while end < n && base[end] != 10 && base[end] != 13 { end += 1 }
                var s = i
                while s < end && (base[s] == 32 || base[s] == 9) { s += 1 }
                if s < end && base[s] != 35 {
                    let c = UInt8(bitPattern: base[s])
                    if (c >= 48 && c <= 57) || c == 45 || c == 43 || c == 46 {
                        if p.values.isEmpty { p.firstDataLine = line }
                        let saved = base[end]
                        base[end] = 0
                        var cur = base + s
                        var v = SIMD3<Float>()
                        for k in 0..<3 {
                            var next: UnsafeMutablePointer<CChar>?
                            let f = strtof(cur, &next)
                            guard let nx = next, nx != cur, f.isFinite else {
                                throw LookError.parse(line: line, message: "expected three numbers")
                            }
                            v[k] = f
                            cur = nx
                        }
                        while cur.pointee == 32 || cur.pointee == 9 { cur += 1 }
                        if cur.pointee != 0 && cur.pointee != 35 { throw LookError.parse(line: line, message: "unexpected trailing token") }
                        base[end] = saved
                        p.values.append(v)
                    } else {
                        let text = String(decoding: UnsafeRawBufferPointer(start: base + s, count: end - s), as: UTF8.self)
                        try keyword(text, line: line, into: &p)
                    }
                }
                i = end
                if i < n && base[i] == 13 { i += 1 }
                if i < n && base[i] == 10 { i += 1 }
            }
        }
        return p
    }

    private static func keyword(_ text: String, line: Int, into p: inout Parsed) throws {
        guard p.values.isEmpty else { throw LookError.parse(line: line, message: "keyword after LUT data") }
        if text.hasPrefix("TITLE") {
            guard p.title == nil else { throw LookError.parse(line: line, message: "duplicate TITLE") }
            p.title = text.dropFirst(5).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return
        }
        let t = TextLines.tokens(Substring(text))
        guard let key = t.first else { return }
        func ints() throws -> Int {
            guard t.count == 2, let v = Int(t[1]) else { throw LookError.parse(line: line, message: "invalid \(key)") }
            return v
        }
        func pair() throws -> (Float, Float) {
            guard t.count == 3 else { throw LookError.parse(line: line, message: "invalid \(key)") }
            let a = try TextLines.float(t[1], line: line), b = try TextLines.float(t[2], line: line)
            guard a < b else { throw LookError.parse(line: line, message: "\(key) min must be < max") }
            return (a, b)
        }
        func triple() throws -> SIMD3<Float> {
            guard t.count == 4 else { throw LookError.parse(line: line, message: "invalid \(key)") }
            return SIMD3(try TextLines.float(t[1], line: line), try TextLines.float(t[2], line: line), try TextLines.float(t[3], line: line))
        }
        switch key {
        case "LUT_1D_SIZE":
            let v = try ints()
            guard p.size1D == nil, LUT1D.sizeRange.contains(v) else { throw LookError.parse(line: line, message: "invalid LUT_1D_SIZE") }
            p.size1D = v
        case "LUT_3D_SIZE":
            let v = try ints()
            guard p.size3D == nil, LookLUT3D.sizeRange.contains(v) else { throw LookError.parse(line: line, message: "LUT_3D_SIZE must be 2...129") }
            p.size3D = v
        case "DOMAIN_MIN": p.domainMin = try triple()
        case "DOMAIN_MAX": p.domainMax = try triple()
        case "LUT_1D_INPUT_RANGE": p.range1D = try pair()
        case "LUT_3D_INPUT_RANGE": p.range3D = try pair()
        case "LUT_IN_VIDEO_RANGE", "LUT_OUT_VIDEO_RANGE": return
        default: throw LookError.parse(line: line, message: "unknown keyword '\(key)'")
        }
    }

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        let p = try Self.parse(data)
        var warnings = [LookWarning]()
        let n1 = p.size1D ?? 0, n3 = p.size3D.map { $0 * $0 * $0 } ?? 0
        guard n1 + n3 > 0 else { throw LookError.parse(line: nil, message: "missing LUT_1D_SIZE / LUT_3D_SIZE") }
        guard p.values.count == n1 + n3 else {
            throw LookError.parse(line: p.firstDataLine, message: "expected \(n1 + n3) entries, found \(p.values.count)")
        }
        let dMin = p.domainMin ?? .zero, dMax = p.domainMax ?? .one
        guard all(dMin .< dMax) else { throw LookError.parse(line: nil, message: "DOMAIN_MIN must be < DOMAIN_MAX") }
        var lut1: LUT1D?
        if let s1 = p.size1D {
            let r = p.range1D.map { (SIMD3<Float>(repeating: $0.0), SIMD3<Float>(repeating: $0.1)) } ?? (p.size3D == nil ? (dMin, dMax) : (.zero, .one))
            lut1 = try LUT1D(size: s1, table: Array(p.values[0..<s1]), domainMin: r.0, domainMax: r.1)
        }
        var op: ColorOperation
        if let s3 = p.size3D {
            let r = p.range3D.map { (SIMD3<Float>(repeating: $0.0), SIMD3<Float>(repeating: $0.1)) } ?? (p.size1D == nil ? (dMin, dMax) : (.zero, .one))
            let lut = try LUT3D(size: s3, domainMin: r.0, domainMax: r.1, table: Array(p.values[n1...]), title: p.title)
            op = .lut3D(try LookLUT3D(lut: lut, shaper: lut1))
        } else {
            op = .lut1D(lut1!)
        }
        if p.size3D != nil && p.size1D != nil && p.range3D == nil {
            warnings.append(LookWarning(code: "assumedRange", message: "combined cube without LUT_3D_INPUT_RANGE; assuming [0,1]"))
        }
        let look = Look(name: p.title, inputSpace: options.inputSpace, outputSpace: options.resolvedOutputSpace, operations: [op])
        return ImportResult(value: LookSet(looks: [look]), format: .cube, warnings: warnings)
    }

    // MARK: Writing

    package func fidelity(of look: Look) -> ExportFidelity? {
        switch ExportBaking.singleOp(look) {
        case .lut3D(let l): return Self.exactlyWritable(l) ? .exact : .baked(maxError: 0)
        case .lut1D: return .exact
        default: return .baked(maxError: .nan)
        }
    }

    static func exactlyWritable(_ l: LookLUT3D) -> Bool {
        guard let s = l.shaper else { return true }
        return Self.uniform(s.domainMin) && Self.uniform(s.domainMax) && Self.uniform(l.lut.domainMin) && Self.uniform(l.lut.domainMax)
    }

    static func uniform(_ v: SIMD3<Float>) -> Bool { v.x == v.y && v.y == v.z }

    package func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult {
        let look = set.looks[0]
        var warnings = set.looks.count > 1 ? [LookWarning(code: "multipleLooks", message: ".cube holds one look; wrote the first")] : []
        let title = options.title ?? look.name
        switch ExportBaking.singleOp(look) {
        case .lut1D(let l):
            return ExportResult(data: Data(Self.text(title: title, lut1D: l, lut3D: nil).utf8), fidelity: .exact, warnings: warnings)
        case .lut3D(let l) where Self.exactlyWritable(l):
            if l.interpolation == .trilinear {
                warnings.append(LookWarning(code: "interpolationHint", message: ".cube does not store the trilinear hint"))
            }
            if l.outOfDomain == .passThrough {
                warnings.append(LookWarning(code: "domainBehavior", message: ".cube cannot express pass-through out-of-domain inputs"))
            }
            return ExportResult(data: Data(Self.text(title: title, lut1D: l.shaper, lut3D: l.lut).utf8), fidelity: .exact, warnings: warnings)
        default:
            let (bake, w) = try ExportBaking.bake3D(look, options: options, allowShaper: true)
            return ExportResult(data: Data(Self.text(title: title, lut1D: bake.lut.shaper, lut3D: bake.lut.lut).utf8),
                                fidelity: .baked(maxError: bake.maxError), warnings: warnings + w)
        }
    }

    static func text(title: String?, lut1D: LUT1D?, lut3D: LUT3D?) -> String {
        let f = ExportBaking.fmt
        var out = ""
        if let t = title { out += "TITLE \"\(t.replacingOccurrences(of: "\"", with: "'"))\"\n" }
        if let l1 = lut1D {
            out += "LUT_1D_SIZE \(l1.size)\n"
            if lut3D == nil {
                out += "DOMAIN_MIN \(f(l1.domainMin.x)) \(f(l1.domainMin.y)) \(f(l1.domainMin.z))\n"
                out += "DOMAIN_MAX \(f(l1.domainMax.x)) \(f(l1.domainMax.y)) \(f(l1.domainMax.z))\n"
            } else {
                out += "LUT_1D_INPUT_RANGE \(f(l1.domainMin.x)) \(f(l1.domainMax.x))\n"
            }
        }
        if let l3 = lut3D {
            out += "LUT_3D_SIZE \(l3.size)\n"
            if lut1D == nil {
                out += "DOMAIN_MIN \(f(l3.domainMin.x)) \(f(l3.domainMin.y)) \(f(l3.domainMin.z))\n"
                out += "DOMAIN_MAX \(f(l3.domainMax.x)) \(f(l3.domainMax.y)) \(f(l3.domainMax.z))\n"
            } else {
                out += "LUT_3D_INPUT_RANGE \(f(l3.domainMin.x)) \(f(l3.domainMax.x))\n"
            }
        }
        out.reserveCapacity(out.count + ((lut1D?.size ?? 0) + (lut3D?.table.count ?? 0)) * 30)
        for v in lut1D?.table ?? [] { out += "\(f(v.x)) \(f(v.y)) \(f(v.z))\n" }
        for v in lut3D?.table ?? [] { out += "\(f(v.x)) \(f(v.y)) \(f(v.z))\n" }
        return out
    }
}
