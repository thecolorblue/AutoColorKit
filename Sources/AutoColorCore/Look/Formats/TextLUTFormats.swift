import Foundation
import simd

// MARK: - Imageworks .spi1d / .spi3d

package struct SPIFormat: LookFormatReader, LookFormatWriter {
    let format: LookFormat

    package init(format: LookFormat) { self.format = format }

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        let lines = try TextLines(data)
        let op = format == .spi1d ? try Self.read1D(lines) : try Self.read3D(lines)
        let look = Look(inputSpace: options.inputSpace, outputSpace: options.resolvedOutputSpace, operations: [op])
        return ImportResult(value: LookSet(looks: [look]), format: format, warnings: [])
    }

    static func read1D(_ lines: TextLines) throws -> ColorOperation {
        var from: (Float, Float) = (0, 1)
        var length: Int?
        var components = 1
        var values = [SIMD3<Float>]()
        var inData = false
        for (n, text) in lines.lines {
            let t = TextLines.tokens(text)
            guard let k = t.first else { continue }
            if inData {
                if k == "}" { inData = false; continue }
                let v = try t.map { try TextLines.float($0, line: n) }
                guard v.count == components else { throw LookError.parse(line: n, message: "expected \(components) values") }
                values.append(components == 1 ? SIMD3(repeating: v[0]) : SIMD3(v[0], v[1], v[2]))
                continue
            }
            switch k {
            case "Version": continue
            case "From":
                guard t.count == 3 else { throw LookError.parse(line: n, message: "From needs two values") }
                from = (try TextLines.float(t[1], line: n), try TextLines.float(t[2], line: n))
            case "Length":
                guard t.count == 2, let v = Int(t[1]), LUT1D.sizeRange.contains(v) else { throw LookError.parse(line: n, message: "invalid Length") }
                length = v
            case "Components":
                guard t.count == 2, let v = Int(t[1]), v == 1 || v == 3 else { throw LookError.parse(line: n, message: "Components must be 1 or 3") }
                components = v
            case "{": inData = true
            default: throw LookError.parse(line: n, message: "unknown keyword '\(k)'")
            }
        }
        guard let len = length, values.count == len else { throw LookError.parse(line: nil, message: "Length does not match entries") }
        guard from.0 < from.1 else { throw LookError.parse(line: nil, message: "From min must be < max") }
        return .lut1D(try LUT1D(size: len, table: values, domainMin: SIMD3(repeating: from.0), domainMax: SIMD3(repeating: from.1)))
    }

    static func read3D(_ lines: TextLines) throws -> ColorOperation {
        var header = 0
        var size: Int?
        var table = [SIMD3<Float>?]()
        for (n, text) in lines.lines {
            let t = TextLines.tokens(text)
            if t.isEmpty { continue }
            header += 1
            if header == 1 {
                guard t.first == "SPILUT" else { throw LookError.parse(line: n, message: "missing SPILUT header") }
                continue
            }
            if header == 2 { continue }
            if header == 3 {
                guard t.count == 3, let a = Int(t[0]), Int(t[1]) == a, Int(t[2]) == a, LookLUT3D.sizeRange.contains(a) else {
                    throw LookError.parse(line: n, message: "size line must be 'N N N' with N in 2...129")
                }
                size = a
                table = Array(repeating: nil, count: a * a * a)
                continue
            }
            guard let s = size, t.count == 6, let r = Int(t[0]), let g = Int(t[1]), let b = Int(t[2]),
                  (0..<s).contains(r), (0..<s).contains(g), (0..<s).contains(b) else {
                throw LookError.parse(line: n, message: "expected 'r g b R G B' with valid indices")
            }
            table[r + s * (g + s * b)] = SIMD3(try TextLines.float(t[3], line: n), try TextLines.float(t[4], line: n), try TextLines.float(t[5], line: n))
        }
        guard let s = size, table.allSatisfy({ $0 != nil }) else { throw LookError.parse(line: nil, message: "missing lattice entries") }
        return .lut3D(try LookLUT3D(lut: try LUT3D(size: s, table: table.map { $0! })))
    }

    package func fidelity(of look: Look) -> ExportFidelity? {
        switch (format, ExportBaking.singleOp(look)) {
        case (.spi1d, .lut1D(let l)) where CubeFormat.uniform(l.domainMin) && CubeFormat.uniform(l.domainMax): return .exact
        case (.spi3d, .lut3D(let l)) where l.shaper == nil && l.lut.domainMin == .zero && l.lut.domainMax == .one: return .exact
        default: return .baked(maxError: .nan)
        }
    }

    package func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult {
        let look = set.looks[0]
        let f = ExportBaking.fmt
        var warnings = [LookWarning]()
        var fidelity = ExportFidelity.exact
        var out = ""
        if format == .spi1d {
            var lut: LUT1D
            if case .lut1D(let l) = ExportBaking.singleOp(look), CubeFormat.uniform(l.domainMin), CubeFormat.uniform(l.domainMax) {
                lut = l
            } else {
                let (l, e) = try ExportBaking.bake1D(look, size: options.lut1DSize)
                lut = l
                fidelity = .baked(maxError: e)
                warnings.append(LookWarning(code: "baked", message: "look baked to a per-channel 1D LUT (crosstalk is lost)"))
            }
            out = "Version 1\nFrom \(f(lut.domainMin.x)) \(f(lut.domainMax.x))\nLength \(lut.size)\nComponents 3\n{\n"
            for v in lut.table { out += "    \(f(v.x)) \(f(v.y)) \(f(v.z))\n" }
            out += "}\n"
        } else {
            var lut: LUT3D
            if case .lut3D(let l) = ExportBaking.singleOp(look), l.shaper == nil, l.lut.domainMin == .zero, l.lut.domainMax == .one {
                lut = l.lut
            } else {
                let (b, w) = try ExportBaking.bake3D(look, options: options, allowShaper: false)
                lut = b.lut.lut
                fidelity = .baked(maxError: b.maxError)
                warnings += w
            }
            let n = lut.size
            out = "SPILUT 1.0\n3 3\n\(n) \(n) \(n)\n"
            for r in 0..<n { for g in 0..<n { for b in 0..<n {
                let v = lut.table[r + n * (g + n * b)]
                out += "\(r) \(g) \(b) \(f(v.x)) \(f(v.y)) \(f(v.z))\n"
            } } }
        }
        return ExportResult(data: Data(out.utf8), fidelity: fidelity, warnings: warnings)
    }
}

// MARK: - Autodesk .3dl

/// Lustre/Nuke `.3dl`: an integer input mesh line, then N³ integer RGB triples (blue fastest). Output bit depth is
/// auto-detected from the maximum integer value (10/12/14/16-bit).
package struct ThreeDLFormat: LookFormatReader, LookFormatWriter {
    package init() {}

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        let lines = try TextLines(data)
        var mesh: [Int]?
        var rows = [(Int, [Int])]()
        for (n, text) in lines.lines {
            let t = TextLines.tokens(text)
            guard let k = t.first else { continue }
            if k.hasPrefix("3DMESH") || k.hasPrefix("Mesh") || k.hasPrefix("LUT8") || k.hasPrefix("gamma") { continue }
            let ints = t.map { Int($0) }
            guard ints.allSatisfy({ $0 != nil }) else { throw LookError.parse(line: n, message: "expected integers") }
            if mesh == nil {
                guard ints.count >= 2 else { throw LookError.parse(line: n, message: "invalid input mesh") }
                mesh = ints.map { $0! }
            } else {
                guard ints.count == 3 else { throw LookError.parse(line: n, message: "expected three integers") }
                rows.append((n, ints.map { $0! }))
            }
        }
        guard let m = mesh else { throw LookError.parse(line: nil, message: "missing input mesh") }
        let size = m.count
        guard LookLUT3D.sizeRange.contains(size), rows.count == size * size * size else {
            throw LookError.parse(line: nil, message: "expected \(size * size * size) entries, found \(rows.count)")
        }
        var warnings = [LookWarning]()
        let step = Double(m[1] - m[0])
        if !m.enumerated().allSatisfy({ abs(Double($0.element - m[0]) - Double($0.offset) * step) <= 1 }) {
            warnings.append(LookWarning(code: "nonUniformMesh", message: "non-uniform input mesh treated as uniform"))
        }
        let maxOut = rows.flatMap(\.1).max() ?? 0
        let bits = maxOut <= 1023 ? 10 : (maxOut <= 4095 ? 12 : (maxOut <= 16383 ? 14 : 16))
        let scale = Float((1 << bits) - 1)
        let inMax = Float(m.last!)
        let inBits = m.last! <= 1023 ? 10 : (m.last! <= 4095 ? 12 : 16)
        warnings.append(LookWarning(code: "bitDepth", message: "detected \(bits)-bit output, \(inBits)-bit input"))
        var table = [SIMD3<Float>](repeating: .zero, count: rows.count)
        for (i, row) in rows.enumerated() {
            let r = i / (size * size), g = (i / size) % size, b = i % size
            table[r + size * (g + size * b)] = SIMD3(Float(row.1[0]), Float(row.1[1]), Float(row.1[2])) / scale
        }
        let domainMax = inMax / Float((1 << inBits) - 1)
        let lut = try LUT3D(size: size, domainMin: SIMD3(repeating: Float(m[0]) / Float((1 << inBits) - 1)), domainMax: SIMD3(repeating: domainMax), table: table)
        let look = Look(inputSpace: options.inputSpace, outputSpace: options.resolvedOutputSpace, operations: [.lut3D(try LookLUT3D(lut: lut))])
        return ImportResult(value: LookSet(looks: [look]), format: .threeDL, warnings: warnings)
    }

    package func fidelity(of look: Look) -> ExportFidelity? { .baked(maxError: .nan) }

    package func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult {
        let look = set.looks[0]
        var lut: LUT3D
        var warnings = [LookWarning]()
        var bakeErr: Float = 0
        if case .lut3D(let l) = ExportBaking.singleOp(look), l.shaper == nil, l.lut.domainMin == .zero, l.lut.domainMax == .one {
            lut = l.lut
        } else {
            let (b, w) = try ExportBaking.bake3D(look, options: options, allowShaper: false)
            lut = b.lut.lut
            bakeErr = b.maxError
            warnings += w
        }
        let n = lut.size
        let mesh = (0..<n).map { Int((Double($0) * 1023 / Double(n - 1)).rounded()) }
        var out = mesh.map(String.init).joined(separator: " ") + "\n"
        var qErr: Float = 0
        for r in 0..<n { for g in 0..<n { for b in 0..<n {
            let v = simd_clamp(lut.table[r + n * (g + n * b)], .zero, .one) * 4095
            let q = SIMD3<Float>(v.x.rounded(), v.y.rounded(), v.z.rounded())
            qErr = max(qErr, simd_reduce_max(simd_abs(q - v)) / 4095)
            out += "\(Int(q.x)) \(Int(q.y)) \(Int(q.z))\n"
        } } }
        warnings.append(LookWarning(code: "quantized", message: "12-bit integer output (max quantization error \(qErr))"))
        return ExportResult(data: Data(out.utf8), fidelity: .baked(maxError: max(bakeErr, qErr)), warnings: warnings)
    }
}

// MARK: - Cinespace .csp

/// Cinespace `.csp`: per-channel pre-LUT (arbitrary breakpoints) preserved as a `LUT1D` shaper, plus a 1D or 3D LUT.
package struct CSPFormat: LookFormatReader, LookFormatWriter {
    package init() {}

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        let lines = try TextLines(data)
        var rows = [(Int, [Substring])]()
        var inMeta = false
        var meta = [String]()
        for (n, text) in lines.lines {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed == "BEGIN METADATA" { inMeta = true; continue }
            if trimmed == "END METADATA" { inMeta = false; continue }
            if inMeta { meta.append(trimmed); continue }
            let t = TextLines.tokens(text, comment: nil)
            if !t.isEmpty { rows.append((n, t)) }
        }
        var i = 0
        func next() throws -> (Int, [Substring]) {
            guard i < rows.count else { throw LookError.parse(line: nil, message: "unexpected end of file") }
            defer { i += 1 }
            return rows[i]
        }
        let header = try next()
        guard header.1.first == "CSPLUTV100" else { throw LookError.parse(line: header.0, message: "missing CSPLUTV100") }
        let kind = try next()
        guard kind.1.first == "1D" || kind.1.first == "3D" else { throw LookError.parse(line: kind.0, message: "type must be 1D or 3D") }
        // Pre-LUTs.
        var pre = [(ins: [Float], outs: [Float])]()
        for _ in 0..<3 {
            let c = try next()
            guard c.1.count == 1, let count = Int(c.1[0]), count >= 2 else { throw LookError.parse(line: c.0, message: "invalid pre-LUT count") }
            let ins = try next(), outs = try next()
            let a = try ins.1.map { try TextLines.float($0, line: ins.0) }, b = try outs.1.map { try TextLines.float($0, line: outs.0) }
            guard a.count == count, b.count == count, zip(a, a.dropFirst()).allSatisfy({ $0 < $1 }) else {
                throw LookError.parse(line: ins.0, message: "pre-LUT needs \(count) increasing inputs and outputs")
            }
            pre.append((a, b))
        }
        let identityPre = pre.allSatisfy { $0.ins.count == 2 && $0.ins == [0, 1] && $0.outs == [0, 1] }
        var shaper: LUT1D?
        if !identityPre {
            let lo = SIMD3(pre[0].ins.first!, pre[1].ins.first!, pre[2].ins.first!)
            let hi = SIMD3(pre[0].ins.last!, pre[1].ins.last!, pre[2].ins.last!)
            shaper = try LUT1D.generate(size: 4096, domainMin: lo, domainMax: hi) { v in
                Vec3(Self.piecewise(pre[0].ins, pre[0].outs, v.x), Self.piecewise(pre[1].ins, pre[1].outs, v.y),
                     Self.piecewise(pre[2].ins, pre[2].outs, v.z))
            }
        }
        var warnings = [LookWarning]()
        if !identityPre && !pre.allSatisfy({ Self.isUniform($0.ins) }) {
            warnings.append(LookWarning(code: "resampledPreLUT", message: "non-uniform pre-LUT resampled to 4096 entries"))
        }
        let ops: [ColorOperation]
        if kind.1.first == "3D" {
            let s = try next()
            guard s.1.count == 3, let a = Int(s.1[0]), Int(s.1[1]) == a, Int(s.1[2]) == a, LookLUT3D.sizeRange.contains(a) else {
                throw LookError.parse(line: s.0, message: "3D size line must be 'N N N'")
            }
            var table = [SIMD3<Float>]()
            for _ in 0..<(a * a * a) {
                let r = try next()
                guard r.1.count == 3 else { throw LookError.parse(line: r.0, message: "expected three values") }
                table.append(SIMD3(try TextLines.float(r.1[0], line: r.0), try TextLines.float(r.1[1], line: r.0), try TextLines.float(r.1[2], line: r.0)))
            }
            ops = [.lut3D(try LookLUT3D(lut: try LUT3D(size: a, table: table), shaper: shaper))]
        } else {
            let s = try next()
            guard s.1.count == 1, let a = Int(s.1[0]), LUT1D.sizeRange.contains(a) else { throw LookError.parse(line: s.0, message: "invalid 1D size") }
            var table = [SIMD3<Float>]()
            for _ in 0..<a {
                let r = try next()
                guard r.1.count == 3 else { throw LookError.parse(line: r.0, message: "expected three values") }
                table.append(SIMD3(try TextLines.float(r.1[0], line: r.0), try TextLines.float(r.1[1], line: r.0), try TextLines.float(r.1[2], line: r.0)))
            }
            let lut1 = try LUT1D(size: a, table: table)
            ops = (shaper.map { [ColorOperation.lut1D($0)] } ?? []) + [.lut1D(lut1)]
        }
        var md = LookMetadata()
        if !meta.isEmpty { md.description = meta.joined(separator: "\n") }
        let look = Look(inputSpace: options.inputSpace, outputSpace: options.resolvedOutputSpace, operations: ops, metadata: md)
        return ImportResult(value: LookSet(looks: [look]), format: .csp, warnings: warnings)
    }

    static func piecewise(_ xs: [Float], _ ys: [Float], _ v: Double) -> Double {
        let x = Float(v)
        if x <= xs[0] { return Double(ys[0]) }
        if x >= xs[xs.count - 1] { return Double(ys[ys.count - 1]) }
        var i = 0
        while i < xs.count - 2 && x > xs[i + 1] { i += 1 }
        let t = Double((x - xs[i]) / (xs[i + 1] - xs[i]))
        return Double(ys[i]) + t * Double(ys[i + 1] - ys[i])
    }

    static func isUniform(_ xs: [Float]) -> Bool {
        guard xs.count > 2 else { return true }
        let step = xs[1] - xs[0]
        return zip(xs, xs.dropFirst()).allSatisfy { abs(($1 - $0) - step) <= 1e-5 * max(1, abs(step)) }
    }

    package func fidelity(of look: Look) -> ExportFidelity? {
        if case .lut3D = ExportBaking.singleOp(look) { return .exact }
        return .baked(maxError: .nan)
    }

    package func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult {
        let look = set.looks[0]
        let f = ExportBaking.fmt
        var warnings = [LookWarning]()
        var fidelity = ExportFidelity.exact
        var l3: LookLUT3D
        if case .lut3D(let l) = ExportBaking.singleOp(look) {
            l3 = l
        } else {
            let (b, w) = try ExportBaking.bake3D(look, options: options, allowShaper: true)
            l3 = b.lut
            fidelity = .baked(maxError: b.maxError)
            warnings += w
        }
        var out = "CSPLUTV100\n3D\n\n"
        if let d = look.metadata.description { out += "BEGIN METADATA\n\(d)\nEND METADATA\n\n" }
        for c in 0..<3 {
            if let s = l3.shaper {
                out += "\(s.size)\n"
                out += (0..<s.size).map { i in f(s.domainMin[c] + (s.domainMax[c] - s.domainMin[c]) * Float(i) / Float(s.size - 1)) }.joined(separator: " ") + "\n"
                out += s.table.map { f($0[c]) }.joined(separator: " ") + "\n"
            } else {
                // Encode the 3D domain as a linear pre-LUT.
                out += "2\n\(f(l3.lut.domainMin[c])) \(f(l3.lut.domainMax[c]))\n0 1\n"
            }
        }
        if l3.shaper != nil && (l3.lut.domainMin != .zero || l3.lut.domainMax != .one) {
            warnings.append(LookWarning(code: "domain", message: "3D domain after a shaper is assumed to be [0,1]"))
        }
        let n = l3.size
        out += "\n\(n) \(n) \(n)\n"
        for v in l3.lut.table { out += "\(f(v.x)) \(f(v.y)) \(f(v.z))\n" }
        return ExportResult(data: Data(out.utf8), fidelity: fidelity, warnings: warnings)
    }
}

// MARK: - Photoshop .acv

/// Photoshop Curves (`.acv`): big-endian 16-bit version, curve count, then per curve a point count and
/// `(output, input)` pairs in 0…255. Curve order: composite (master), red, green, blue.
/// Imports as `.curves` with `.naturalCubicSpline` (Photoshop's interpolation).
package struct ACVFormat: LookFormatReader, LookFormatWriter {
    package init() {}

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        let b = [UInt8](data)
        var o = 0
        func u16() throws -> Int {
            guard o + 2 <= b.count else { throw LookError.parse(line: nil, message: "truncated .acv at byte \(o)") }
            defer { o += 2 }
            return Int(b[o]) << 8 | Int(b[o + 1])
        }
        let version = try u16()
        guard version == 1 || version == 4 else { throw LookError.parse(line: nil, message: "unsupported .acv version \(version)") }
        let count = try u16()
        guard (1...16).contains(count) else { throw LookError.parse(line: nil, message: "invalid curve count \(count)") }
        var curves = [[SIMD2<Float>]]()
        for _ in 0..<count {
            let n = try u16()
            guard (2...Curves.maxPoints).contains(n) else { throw LookError.parse(line: nil, message: "curve needs 2...\(Curves.maxPoints) points") }
            var pts = [SIMD2<Float>]()
            for _ in 0..<n {
                let y = try u16(), x = try u16()
                guard x <= 255, y <= 255 else { throw LookError.parse(line: nil, message: "curve point out of 0...255") }
                pts.append(SIMD2(Float(x) / 255, Float(y) / 255))
            }
            guard zip(pts, pts.dropFirst()).allSatisfy({ $0.x < $1.x }) else { throw LookError.parse(line: nil, message: "curve x must increase") }
            curves.append(pts)
        }
        func c(_ i: Int) -> [SIMD2<Float>] {
            guard i < curves.count else { return [] }
            let p = curves[i]
            return p.count == 2 && p[0] == SIMD2(0, 0) && p[1] == SIMD2(1, 1) ? [] : p
        }
        let cv = Curves(master: c(0), red: c(1), green: c(2), blue: c(3), interpolation: .naturalCubicSpline)
        let look = Look(inputSpace: options.inputSpace, outputSpace: options.resolvedOutputSpace, operations: [.curves(cv)])
        var w = [LookWarning]()
        if curves.count > 4 { w.append(LookWarning(code: "extraCurves", message: "ignored \(curves.count - 4) extra curves")) }
        return ImportResult(value: LookSet(looks: [look]), format: .acv, warnings: w)
    }

    package func fidelity(of look: Look) -> ExportFidelity? {
        if case .curves(let c) = ExportBaking.singleOp(look), c.interpolation == .naturalCubicSpline { return .exact }
        return .fitted(maxError: .nan)
    }

    package func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult {
        let look = set.looks[0]
        var warnings = [LookWarning]()
        var curves: Curves
        var fidelity = ExportFidelity.exact
        if case .curves(let c) = ExportBaking.singleOp(look) {
            curves = c
            if c.interpolation != .naturalCubicSpline {
                warnings.append(LookWarning(code: "interpolation", message: "Photoshop re-interpolates curves with natural cubic splines"))
                fidelity = .fitted(maxError: ExportBaking.compare(look, emitted: [.curves(Curves(master: c.master, red: c.red, green: c.green,
                                                                                                    blue: c.blue, interpolation: .naturalCubicSpline))]))
            }
        } else {
            // Fit 9-point per-channel curves to the look's per-channel response.
            let chain = look.prepared
            let xs = (0...8).map { Float($0) / 8 }
            func pts(_ c: Int) -> [SIMD2<Float>] { xs.map { x in SIMD2(x, Float(min(max(chain.apply(Vec3(repeating: Double(x)))[c], 0), 1))) } }
            curves = Curves(red: pts(0), green: pts(1), blue: pts(2), interpolation: .naturalCubicSpline)
            fidelity = .fitted(maxError: ExportBaking.compare(look, emitted: [.curves(curves)]))
            warnings.append(LookWarning(code: "fittedCurves", message: "look approximated by per-channel curves"))
        }
        var b = [UInt8]()
        func put(_ v: Int) { b.append(UInt8((v >> 8) & 0xFF)); b.append(UInt8(v & 0xFF)) }
        func q(_ x: Float) -> Int { Int((min(max(x, 0), 1) * 255).rounded()) }
        put(4)
        put(4)
        var quantized = false
        for p in [curves.master, curves.red, curves.green, curves.blue] {
            let pts = p.isEmpty ? [SIMD2<Float>(0, 0), SIMD2(1, 1)] : p
            put(pts.count)
            for pt in pts {
                if abs(Float(q(pt.x)) / 255 - pt.x) > 1e-6 || abs(Float(q(pt.y)) / 255 - pt.y) > 1e-6 { quantized = true }
                put(q(pt.y))
                put(q(pt.x))
            }
        }
        if quantized {
            warnings.append(LookWarning(code: "quantized", message: "curve points quantized to 1/255"))
            if fidelity == .exact { fidelity = .fitted(maxError: 1.0 / 255) }
        }
        return ExportResult(data: Data(b), fidelity: fidelity, warnings: warnings)
    }
}
