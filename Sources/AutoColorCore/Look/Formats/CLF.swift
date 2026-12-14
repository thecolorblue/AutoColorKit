import Foundation
import simd

/// Academy Common LUT Format (`.clf`, S-2014-006 v3) and the CLF-compatible subset of Autodesk `.ctf`.
/// Nodes: `Matrix`, `LUT1D`, `LUT3D`, `Range`, `Log`, `Exponent`, `ASC_CDL`. Operations without a CLF node
/// (creative ops, blends, tone mapping, curves, …) are baked into an embedded `LUT3D`.
package struct CLFFormat: LookFormatReader, LookFormatWriter {
    let format: LookFormat

    package init(format: LookFormat) { self.format = format }

    // MARK: XML tree

    final class Node {
        let name: String
        let attributes: [String: String]
        let line: Int
        var children: [Node] = []
        var text = ""
        init(name: String, attributes: [String: String], line: Int) {
            self.name = name
            self.attributes = attributes
            self.line = line
        }
        func child(_ n: String) -> Node? { children.first { $0.name == n } }
    }

    final class TreeBuilder: NSObject, XMLParserDelegate {
        var stack: [Node] = []
        var root: Node?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            let n = Node(name: name, attributes: attributes, line: parser.lineNumber)
            stack.last?.children.append(n)
            if root == nil { root = n }
            stack.append(n)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            _ = stack.popLast()
        }
    }

    static func tree(_ data: Data) throws -> Node {
        let p = XMLParser(data: data)
        let b = TreeBuilder()
        p.delegate = b
        guard p.parse(), let root = b.root else {
            throw LookError.parse(line: p.lineNumber, message: p.parserError?.localizedDescription ?? "malformed XML")
        }
        return root
    }

    // MARK: Reading

    static func bitDepthScale(_ s: String?, line: Int) throws -> Float {
        switch s ?? "32f" {
        case "8i": return 255
        case "10i": return 1023
        case "12i": return 4095
        case "16i": return 65535
        case "16f", "32f": return 1
        case let other: throw LookError.parse(line: line, message: "unknown bit depth '\(other)'")
        }
    }

    static func numbers(_ n: Node) throws -> [Float] {
        let v = n.text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map { Float($0) }
        guard v.allSatisfy({ $0?.isFinite == true }) else { throw LookError.parse(line: n.line, message: "invalid number in \(n.name)") }
        return v.map { $0! }
    }

    static func floatAttr(_ n: Node, _ k: String) throws -> Float? {
        guard let s = n.attributes[k] else { return nil }
        guard let v = Float(s), v.isFinite else { throw LookError.parse(line: n.line, message: "invalid \(k)") }
        return v
    }

    package func read(_ data: Data, options: LookImportOptions) throws -> ImportResult<LookSet> {
        let root = try Self.tree(data)
        guard root.name == "ProcessList" else { throw LookError.parse(line: root.line, message: "root element must be ProcessList") }
        var ops = [ColorOperation]()
        var warnings = [LookWarning]()
        for node in root.children {
            ops += try Self.operations(node, warnings: &warnings)
        }
        var meta = LookMetadata(description: root.child("Description")?.text.trimmingCharacters(in: .whitespacesAndNewlines))
        for k in ["InputDescriptor", "OutputDescriptor"] {
            if let t = root.child(k)?.text.trimmingCharacters(in: .whitespacesAndNewlines) { meta.attributes["clf.\(k)"] = t }
        }
        let look = Look(id: root.attributes["id"], name: root.attributes["name"], inputSpace: options.inputSpace,
                        outputSpace: options.resolvedOutputSpace, operations: ops, metadata: meta)
        return ImportResult(value: LookSet(looks: [look]), format: format, warnings: warnings)
    }

    static func operations(_ node: Node, warnings: inout [LookWarning]) throws -> [ColorOperation] {
        let inScale = try bitDepthScale(node.attributes["inBitDepth"], line: node.line)
        let outScale = try bitDepthScale(node.attributes["outBitDepth"], line: node.line)
        switch node.name {
        case "Description", "InputDescriptor", "OutputDescriptor", "Info": return []
        case "Matrix":
            guard let arr = node.child("Array") else { throw LookError.parse(line: node.line, message: "Matrix needs Array") }
            let v = try numbers(arr)
            let dim = arr.attributes["dim"] ?? ""
            let k = inScale / outScale
            let vals: [Float]
            if v.count == 9 {
                vals = [v[0] * k, v[1] * k, v[2] * k, 0, v[3] * k, v[4] * k, v[5] * k, 0, v[6] * k, v[7] * k, v[8] * k, 0]
            } else if v.count == 12 {
                vals = [v[0] * k, v[1] * k, v[2] * k, v[3] / outScale, v[4] * k, v[5] * k, v[6] * k, v[7] / outScale,
                        v[8] * k, v[9] * k, v[10] * k, v[11] / outScale]
            } else {
                throw LookError.parse(line: arr.line, message: "Matrix Array dim '\(dim)' must hold 9 or 12 values")
            }
            return [.matrix(Matrix3x4(values: vals))]
        case "LUT1D":
            guard let arr = node.child("Array") else { throw LookError.parse(line: node.line, message: "LUT1D needs Array") }
            if node.attributes["halfDomain"] == "true" { throw LookError.parse(line: node.line, message: "halfDomain LUT1D is not supported") }
            let dims = (arr.attributes["dim"] ?? "").split(separator: " ").compactMap { Int($0) }
            let v = try numbers(arr)
            guard dims.count == 2, dims[0] >= 2, dims[1] == 1 || dims[1] == 3, v.count == dims[0] * dims[1] else {
                throw LookError.parse(line: arr.line, message: "LUT1D Array dim must be 'N 1' or 'N 3' matching its values")
            }
            let n = dims[0], c = dims[1]
            let table = (0..<n).map { i -> SIMD3<Float> in
                c == 1 ? SIMD3(repeating: v[i] / outScale) : SIMD3(v[3 * i], v[3 * i + 1], v[3 * i + 2]) / outScale
            }
            var ops: [ColorOperation] = []
            if inScale != 1 { ops.append(.matrix(Matrix3x4(matrix3x3: [1 / inScale, 0, 0, 0, 1 / inScale, 0, 0, 0, 1 / inScale]))) }
            ops.append(.lut1D(try LUT1D(size: n, table: table)))
            return ops
        case "LUT3D":
            guard let arr = node.child("Array") else { throw LookError.parse(line: node.line, message: "LUT3D needs Array") }
            let dims = (arr.attributes["dim"] ?? "").split(separator: " ").compactMap { Int($0) }
            let v = try numbers(arr)
            guard dims.count == 4, dims[0] == dims[1], dims[1] == dims[2], dims[3] == 3, LookLUT3D.sizeRange.contains(dims[0]),
                  v.count == dims[0] * dims[0] * dims[0] * 3 else {
                throw LookError.parse(line: arr.line, message: "LUT3D Array dim must be 'N N N 3' with N in 2...129")
            }
            let n = dims[0]
            // CLF order: blue fastest. Convert to `.cube` order (red fastest).
            var table = [SIMD3<Float>](repeating: .zero, count: n * n * n)
            for r in 0..<n { for g in 0..<n { for b in 0..<n {
                let src = ((r * n + g) * n + b) * 3
                table[r + n * (g + n * b)] = SIMD3(v[src], v[src + 1], v[src + 2]) / outScale
            } } }
            let interp: LUTInterpolation = node.attributes["interpolation"] == "trilinear" ? .trilinear : .tetrahedral
            var ops: [ColorOperation] = []
            if inScale != 1 { ops.append(.matrix(Matrix3x4(matrix3x3: [1 / inScale, 0, 0, 0, 1 / inScale, 0, 0, 0, 1 / inScale]))) }
            ops.append(.lut3D(try LookLUT3D(lut: try LUT3D(size: n, table: table), interpolation: interp)))
            return ops
        case "Range":
            func val(_ k: String) throws -> Float? {
                guard let n = node.child(k) else { return nil }
                let v = try numbers(n)
                guard v.count == 1 else { throw LookError.parse(line: n.line, message: "\(k) needs one value") }
                return v[0]
            }
            let minIn = try val("minInValue").map { $0 / inScale }, maxIn = try val("maxInValue").map { $0 / inScale }
            let minOut = try val("minOutValue").map { $0 / outScale }, maxOut = try val("maxOutValue").map { $0 / outScale }
            let clamp = node.attributes["style"] != "noClamp"
            if let a = minIn, let b = maxIn, let c = minOut, let d = maxOut {
                guard a != b else { throw LookError.parse(line: node.line, message: "Range minIn == maxIn") }
                return [.range(RangeOp(minIn: a, maxIn: b, minOut: c, maxOut: d, clamp: clamp))]
            }
            var ops = [ColorOperation]()
            let shift = (minOut ?? maxOut ?? 0) - (minIn ?? maxIn ?? 0)
            if shift != 0 { ops.append(.matrix(Matrix3x4(matrix3x3: [1, 0, 0, 0, 1, 0, 0, 0, 1], offset: SIMD3(repeating: shift)))) }
            if clamp { ops.append(.clamp(ClampOp(lower: minOut, upper: maxOut))) }
            return ops
        case "Log":
            return [.log(try logParameters(node, warnings: &warnings))]
        case "Exponent":
            return try exponent(node, warnings: &warnings)
        case "ASC_CDL":
            let sop = node.child("SOPNode"), sat = node.child("SatNode")
            func trip(_ k: String, _ d: SIMD3<Float>) throws -> SIMD3<Float> {
                guard let n = sop?.child(k) else { return d }
                let v = try numbers(n)
                guard v.count == 3 else { throw LookError.parse(line: n.line, message: "\(k) needs three values") }
                return SIMD3(v[0], v[1], v[2])
            }
            let s = try sat?.child("Saturation").map { try numbers($0) }?.first ?? 1
            let style = node.attributes["style"] ?? "Fwd"
            let cdl = CDL(slope: try trip("Slope", .one), offset: try trip("Offset", .zero), power: try trip("Power", .one), saturation: s,
                          style: style.contains("NoClamp") ? .noClamp : .clamping)
            try cdl.validate()
            if style.hasPrefix("Rev") { return try LookInversion.invertCDL(cdl) }
            guard style.hasPrefix("Fwd") else { throw LookError.parse(line: node.line, message: "unknown ASC_CDL style '\(style)'") }
            return [.cdl(cdl)]
        default:
            throw LookError.parse(line: node.line, message: "unsupported process node '\(node.name)'")
        }
    }

    static func logParameters(_ node: Node, warnings: inout [LookWarning]) throws -> LogParameters {
        let style = node.attributes["style"] ?? ""
        switch style {
        case "log2": return LogParameters(base: 2, direction: .encode)
        case "antiLog2": return LogParameters(base: 2, direction: .decode)
        case "log10": return LogParameters(base: 10, direction: .encode)
        case "antiLog10": return LogParameters(base: 10, direction: .decode)
        case "linToLog", "logToLin", "cameraLinToLog", "cameraLogToLin":
            let params = node.children.filter { $0.name == "LogParams" }
            guard let p = params.first else { throw LookError.parse(line: node.line, message: "Log \(style) needs LogParams") }
            if params.count > 1 { warnings.append(LookWarning(code: "perChannelLog", message: "per-channel LogParams; using the first")) }
            let lp = LogParameters(base: try floatAttr(p, "base") ?? 2, logSideSlope: try floatAttr(p, "logSideSlope") ?? 1,
                                   logSideOffset: try floatAttr(p, "logSideOffset") ?? 0, linSideSlope: try floatAttr(p, "linSideSlope") ?? 1,
                                   linSideOffset: try floatAttr(p, "linSideOffset") ?? 0,
                                   linSideBreak: style.hasPrefix("camera") ? try floatAttr(p, "linSideBreak") : nil,
                                   direction: style.contains("LinToLog") || style == "linToLog" ? .encode : .decode)
            try lp.validate()
            return lp
        default: throw LookError.parse(line: node.line, message: "unknown Log style '\(style)'")
        }
    }

    static func exponent(_ node: Node, warnings: inout [LookWarning]) throws -> [ColorOperation] {
        let style = node.attributes["style"] ?? "basicFwd"
        guard let p = node.children.first(where: { $0.name == "ExponentParams" }), let e = try floatAttr(p, "exponent"), e > 0 else {
            throw LookError.parse(line: node.line, message: "Exponent needs ExponentParams exponent > 0")
        }
        let offset = try floatAttr(p, "offset") ?? 0
        switch style {
        case "basicFwd": return [.clamp(ClampOp(lower: 0, upper: nil)), .transfer(.gamma(e), .decode)]
        case "basicRev": return [.clamp(ClampOp(lower: 0, upper: nil)), .transfer(.gamma(e), .encode)]
        case "basicMirrorFwd", "basicPassThruFwd": return [.transfer(.gamma(e), .decode)]
        case "basicMirrorRev", "basicPassThruRev": return [.transfer(.gamma(e), .encode)]
        case "monCurveFwd", "monCurveRev", "monCurveMirrorFwd", "monCurveMirrorRev":
            if abs(e - 2.4) < 1e-6 && abs(offset - 0.055) < 1e-6 {
                return [.transfer(.standard(.sRGB), style.contains("Fwd") ? .decode : .encode)]
            }
            // Generic moncurve: bake a 1D LUT of the exact function.
            let g = Double(e), o = Double(offset)
            let brk = o / (g - 1)
            let slope = o > 0 ? brk / pow(o * g / ((g - 1) * (1 + o)), g) : 1
            func fwd(_ x: Double) -> Double { x >= brk ? pow((x + o) / (1 + o), g) : x / slope }
            warnings.append(LookWarning(code: "bakedExponent", message: "monCurve exponent baked to a 4096-entry 1D LUT"))
            if style.contains("Fwd") {
                return [.lut1D(try LUT1D.generate(size: 4096) { Vec3(fwd($0.x), fwd($0.y), fwd($0.z)) })]
            }
            let fwdLUT = try LUT1D.generate(size: 4096) { Vec3(fwd($0.x), fwd($0.y), fwd($0.z)) }
            return [.lut1D(try LUT1D.generate(size: 4096) { fwdLUT.inverseSample($0) })]
        default: throw LookError.parse(line: node.line, message: "unknown Exponent style '\(style)'")
        }
    }

    // MARK: Writing

    package func fidelity(of look: Look) -> ExportFidelity? {
        look.simplified().operations.allSatisfy { Self.native($0) != nil } ? .exact : .baked(maxError: .nan)
    }

    /// Native CLF XML for an operation, or `nil` when it must be baked.
    static func native(_ op: ColorOperation) -> String? {
        let f = ExportBaking.fmt
        func matrix(_ m: Matrix3x4) -> String {
            "<Matrix inBitDepth=\"32f\" outBitDepth=\"32f\">\n<Array dim=\"3 4\">\n" + m.values.map(f).joined(separator: " ") + "\n</Array>\n</Matrix>\n"
        }
        switch op {
        case .matrix(let m): return matrix(m)
        case .exposure(let s):
            let k = Float(exp2(Double(s)))
            return matrix(Matrix3x4(matrix3x3: [k, 0, 0, 0, k, 0, 0, 0, k]))
        case .gamut(let a, let b, let ad): return matrix(Matrix3x4(linear: ColorMatrices.conversion(from: a, to: b, adaptation: ad)))
        case .whiteBalance(let w):
            return matrix(Matrix3x4(linear: WhiteBalance.matrix(temperature: Double(w.temperature), tint: Double(w.tint))))
        case .saturation(let s):
            let y = LookMath.rec709Luma, k = Double(s)
            let m = Mat3.identity3 * k + Mat3(rows: [y, y, y]) * (1 - k)
            return matrix(Matrix3x4(linear: m))
        case .contrast(let c) where c.softness == 0:
            let a = c.amount, p = c.pivot
            return matrix(Matrix3x4(matrix3x3: [a, 0, 0, 0, a, 0, 0, 0, a], offset: SIMD3(repeating: p - p * a)))
        case .range(let r):
            return "<Range inBitDepth=\"32f\" outBitDepth=\"32f\"\(r.clamp ? "" : " style=\"noClamp\"")>\n<minInValue>\(f(r.minIn))</minInValue>\n"
                + "<maxInValue>\(f(r.maxIn))</maxInValue>\n<minOutValue>\(f(r.minOut))</minOutValue>\n<maxOutValue>\(f(r.maxOut))</maxOutValue>\n</Range>\n"
        case .clamp(let c):
            var s = "<Range inBitDepth=\"32f\" outBitDepth=\"32f\" style=\"Clamp\">\n"
            if let l = c.lower { s += "<minInValue>\(f(l))</minInValue>\n<minOutValue>\(f(l))</minOutValue>\n" }
            if let u = c.upper { s += "<maxInValue>\(f(u))</maxInValue>\n<maxOutValue>\(f(u))</maxOutValue>\n" }
            return s + "</Range>\n"
        case .cdl(let c):
            return "<ASC_CDL inBitDepth=\"32f\" outBitDepth=\"32f\" style=\"\(c.style == .clamping ? "Fwd" : "FwdNoClamp")\">\n<SOPNode>\n"
                + "<Slope>\(f(c.slope.x)) \(f(c.slope.y)) \(f(c.slope.z))</Slope>\n<Offset>\(f(c.offset.x)) \(f(c.offset.y)) \(f(c.offset.z))</Offset>\n"
                + "<Power>\(f(c.power.x)) \(f(c.power.y)) \(f(c.power.z))</Power>\n</SOPNode>\n<SatNode>\n<Saturation>\(f(c.saturation))</Saturation>\n</SatNode>\n</ASC_CDL>\n"
        case .log(let p):
            let style = p.linSideBreak != nil ? (p.direction == .encode ? "cameraLinToLog" : "cameraLogToLin") : (p.direction == .encode ? "linToLog" : "logToLin")
            var params = "base=\"\(f(p.base))\" logSideSlope=\"\(f(p.logSideSlope))\" logSideOffset=\"\(f(p.logSideOffset))\" "
            params += "linSideSlope=\"\(f(p.linSideSlope))\" linSideOffset=\"\(f(p.linSideOffset))\""
            if let b = p.linSideBreak { params += " linSideBreak=\"\(f(b))\"" }
            return "<Log inBitDepth=\"32f\" outBitDepth=\"32f\" style=\"\(style)\">\n<LogParams \(params)/>\n</Log>\n"
        case .transfer(let t, let d):
            switch t.normalized {
            case .standard(.linear): return ""
            case .gamma(let g):
                return "<Exponent inBitDepth=\"32f\" outBitDepth=\"32f\" style=\"\(d == .decode ? "basicMirrorFwd" : "basicMirrorRev")\">\n"
                    + "<ExponentParams exponent=\"\(f(g))\"/>\n</Exponent>\n"
            case .standard(.sRGB):
                return "<Exponent inBitDepth=\"32f\" outBitDepth=\"32f\" style=\"\(d == .decode ? "monCurveFwd" : "monCurveRev")\">\n"
                    + "<ExponentParams exponent=\"2.4\" offset=\"0.055\"/>\n</Exponent>\n"
            default: return nil
            }
        case .lut1D(let l) where l.domainMin == .zero && l.domainMax == .one:
            return "<LUT1D inBitDepth=\"32f\" outBitDepth=\"32f\" interpolation=\"linear\">\n<Array dim=\"\(l.size) 3\">\n"
                + l.table.map { "\(f($0.x)) \(f($0.y)) \(f($0.z))" }.joined(separator: "\n") + "\n</Array>\n</LUT1D>\n"
        case .lut3D(let l) where l.shaper == nil && l.lut.domainMin == .zero && l.lut.domainMax == .one && l.outOfDomain == .clamp:
            return lut3DXML(l.lut, interpolation: l.interpolation)
        default: return nil
        }
    }

    static func lut3DXML(_ lut: LUT3D, interpolation: LUTInterpolation) -> String {
        let f = ExportBaking.fmt
        let n = lut.size
        var s = "<LUT3D inBitDepth=\"32f\" outBitDepth=\"32f\" interpolation=\"\(interpolation == .trilinear ? "trilinear" : "tetrahedral")\">\n"
        s += "<Array dim=\"\(n) \(n) \(n) 3\">\n"
        for r in 0..<n { for g in 0..<n { for b in 0..<n {
            let v = lut.table[r + n * (g + n * b)]
            s += "\(f(v.x)) \(f(v.y)) \(f(v.z))\n"
        } } }
        return s + "</Array>\n</LUT3D>\n"
    }

    package func write(_ set: LookSet, options: LookExportOptions) throws -> ExportResult {
        let look = set.looks[0]
        var warnings = set.looks.count > 1 ? [LookWarning(code: "multipleLooks", message: "CLF holds one look; wrote the first")] : []
        let ops = look.simplified().operations
        var body = ""
        var emitted = [ColorOperation]()
        var pending = [ColorOperation]()
        var baked = false
        func flush() throws {
            guard !pending.isEmpty else { return }
            let group = Look(inputSpace: look.inputSpace, outputSpace: look.outputSpace, operations: pending)
            let r = try group.baked(size: options.lutSize)
            body += Self.lut3DXML(r.lut.lut, interpolation: .tetrahedral)
            emitted.append(.lut3D(r.lut))
            warnings.append(LookWarning(code: "baked", message: "\(pending.map(\.tag).joined(separator: ", ")) baked into an embedded LUT3D"))
            pending = []
            baked = true
        }
        for op in ops {
            if let xml = Self.native(op) {
                try flush()
                body += xml
                emitted.append(op)
            } else {
                pending.append(op)
            }
        }
        try flush()
        let id = Self.escape(look.id ?? UUID().uuidString.lowercased())
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        if format == .ctf {
            xml += "<ProcessList version=\"1.3\" id=\"\(id)\"\(look.name.map { " name=\"\(Self.escape($0))\"" } ?? "")>\n"
        } else {
            xml += "<ProcessList compCLFversion=\"3\" id=\"\(id)\"\(look.name.map { " name=\"\(Self.escape($0))\"" } ?? "")>\n"
        }
        if let d = look.metadata.description { xml += "<Description>\(Self.escape(d))</Description>\n" }
        xml += body + "</ProcessList>\n"
        var fidelity = ExportFidelity.exact
        if baked {
            fidelity = .baked(maxError: ExportBaking.compare(look, emitted: emitted))
            if ExportBaking.needsShaper(look) {
                warnings.append(LookWarning(code: "shaperRecommended", message: "embedded LUT3D covers [0,1] inputs only"))
            }
        }
        return ExportResult(data: Data(xml.utf8), fidelity: fidelity, warnings: warnings)
    }

    static func escape(_ s: String) -> String { CDLFormat.escape(s) }
}

extension ExportBaking {
    /// Max error between the original look and an emitted operation list on `[0,1]³` probes.
    package static func compare(_ look: Look, emitted: [ColorOperation]) -> Float {
        let a = look.prepared, b = PreparedChain(emitted)
        var rng = SplitMix64(seed: 0xC0_4BA2E)
        var m = 0.0
        for i in 0..<4096 {
            let x = i < 256 ? Vec3(repeating: Double(i) / 255) : Vec3(rng.nextUniform(), rng.nextUniform(), rng.nextUniform())
            let e = simd_reduce_max(simd_abs(a.apply(x) - b.apply(x)))
            if e.isFinite { m = max(m, e) }
        }
        return Float(m)
    }
}
