import Foundation
import simd

/// Options for `Look.inverted`.
public struct InversionOptions: Sendable, Hashable {
    /// Allow numerical inversion (Newton lattice for 3D, search for 1D) when no analytic inverse exists.
    public var allowNumerical: Bool
    /// Lattice size for numerical 3D inversion.
    public var lutSize: Int

    public init(allowNumerical: Bool = true, lutSize: Int = 33) {
        self.allowNumerical = allowNumerical
        self.lutSize = lutSize
    }
}

/// Inversion result: the inverse look plus whether it is exact and its measured round-trip error.
public struct InversionResult: Sendable, Hashable {
    public let look: Look
    public let isExact: Bool
    /// Max `|f(f⁻¹(y)) − y|` over deterministic samples of the inverse's input domain.
    public let maxError: Float
}

/// Perceptual difference between two looks.
public struct LookDifference: Sendable, Hashable {
    public let meanDeltaEITP: Double
    public let maxDeltaEITP: Double
    public let meanDeltaE2000: Double
    public let maxDeltaE2000: Double
    public let sampleCount: Int
}

extension Look {
    // MARK: Intensity / mix

    /// Scales the look toward the identity. Parametric operations are interpolated; otherwise the chain is wrapped in a
    /// `.blend` with the identity (or with the plain space conversion when input and output spaces differ).
    public func intensity(_ amount: Float) throws -> Look {
        let k = min(max(amount, 0), 1)
        var l = self
        if inputSpace == outputSpace, let ops = try? operations.map({ op -> ColorOperation in
            guard let id = LookParametric.identity(like: op), let m = LookParametric.interpolate(id, op, k) else { throw LookError.invalidOperation("") }
            return m
        }) {
            l.operations = ops
            return l
        }
        let base = inputSpace == outputSpace ? [] : try ColorSpace.conversion(from: inputSpace, to: outputSpace)
        l.operations = [.blend(Blend(a: base, b: operations, amount: k))]
        return l
    }

    /// Mixes two looks. Same-structure parametric looks interpolate their parameters; anything else becomes a
    /// `.blend` (with `b` retargeted to `a`'s spaces).
    public static func mix(_ a: Look, _ b: Look, amount: Float, options: ConversionOptions = ConversionOptions()) throws -> Look {
        let k = min(max(amount, 0), 1)
        let bb = (a.inputSpace == b.inputSpace && a.outputSpace == b.outputSpace) ? b
            : try b.retargeted(input: a.inputSpace, output: a.outputSpace, options: options)
        var out = a
        out.name = [a.name, b.name].compactMap { $0 }.joined(separator: " × ").nilIfEmpty
        if a.operations.count == bb.operations.count {
            let pairs = zip(a.operations, bb.operations).map { LookParametric.interpolate($0, $1, k) }
            if pairs.allSatisfy({ $0 != nil }) {
                out.operations = pairs.map { $0! }
                return out
            }
        }
        out.operations = [.blend(Blend(a: a.operations, b: bb.operations, amount: k))]
        return out
    }

    // MARK: Functional editing

    /// Replaces the first `.cdl` operation, or appends one.
    public func withCDL(_ cdl: CDL) -> Look {
        var l = self
        if let i = operations.firstIndex(where: { if case .cdl = $0 { return true }; return false }) {
            l.operations[i] = .cdl(cdl)
        } else {
            l.operations.append(.cdl(cdl))
        }
        return l
    }

    /// Adds an exposure change (in stops) applied to scene-linear input before the look.
    public func adjusting(exposure stops: Float) -> Look {
        var l = self
        let t = inputSpace.transfer
        let pre: [ColorOperation] = t.isLinear ? [.exposure(stops: stops)] : [.transfer(t, .decode), .exposure(stops: stops), .transfer(t, .encode)]
        l.operations = Look.simplify(pre + operations)
        return l
    }

    public func replacingOperation(at index: Int, with op: ColorOperation) throws -> Look {
        guard operations.indices.contains(index) else { throw LookError.invalidOperation("operation index \(index) out of range") }
        var l = self
        l.operations[index] = op
        return l
    }

    public func removingOperation(at index: Int) throws -> Look {
        guard operations.indices.contains(index) else { throw LookError.invalidOperation("operation index \(index) out of range") }
        var l = self
        l.operations.remove(at: index)
        return l
    }

    // MARK: Inversion

    /// Inverse look (output → input). Analytic where exact; numerical Newton/lattice inversion otherwise, with
    /// the measured round-trip error reported.
    public func inverted(options: InversionOptions = InversionOptions()) throws -> InversionResult {
        var inv = [ColorOperation]()
        var exact = true
        var analytic = true
        for op in operations.reversed() {
            if let r = try LookInversion.analytic(op) {
                inv += r.ops
                exact = exact && r.exact
            } else {
                analytic = false
                break
            }
        }
        var look = Look(id: id.map { "\($0).inverse" }, name: name.map { "\($0) (inverse)" }, inputSpace: outputSpace, outputSpace: inputSpace,
                        operations: inv, metadata: metadata)
        if !analytic {
            guard options.allowNumerical else { throw LookError.notInvertible("look contains operations without an analytic inverse") }
            look.operations = [.lut3D(try LookInversion.numerical3D(prepared, size: options.lutSize))]
            exact = false
        }
        let err = LookInversion.roundTripError(forward: prepared, inverse: look.prepared)
        return InversionResult(look: look, isExact: exact && err < 1e-4, maxError: err)
    }

    // MARK: Difference

    /// ΔE ITP (BT.2124) and ΔE 2000 between two looks over `samples` deterministic inputs in `[0,1]³` of `a.inputSpace`.
    public static func difference(_ a: Look, _ b: Look, samples: Int = 4096) throws -> LookDifference {
        let bb = a.inputSpace == b.inputSpace ? b : try b.retargeted(input: a.inputSpace, output: b.outputSpace)
        let pa = a.prepared, pb = bb.prepared
        var rng = SplitMix64(seed: 0xDE17A_E000_0001)
        var sumITP = 0.0, maxITP = 0.0, sum00 = 0.0, max00 = 0.0
        let n = max(1, samples)
        for i in 0..<n {
            let x = i < 64 ? Vec3(repeating: Double(i) / 63) : Vec3(rng.nextUniform(), rng.nextUniform(), rng.nextUniform())
            let xa = DeltaE.absoluteXYZ(pa.apply(x), space: a.outputSpace)
            let xb = DeltaE.absoluteXYZ(pb.apply(x), space: bb.outputSpace)
            let itp = DeltaE.itp(xa, xb), d00 = DeltaE.ciede2000(xa, xb)
            if itp.isFinite { sumITP += itp; maxITP = max(maxITP, itp) }
            if d00.isFinite { sum00 += d00; max00 = max(max00, d00) }
        }
        return LookDifference(meanDeltaEITP: sumITP / Double(n), maxDeltaEITP: maxITP, meanDeltaE2000: sum00 / Double(n),
                              maxDeltaE2000: max00, sampleCount: n)
    }
}

// MARK: - Parametric interpolation

package enum LookParametric {
    /// The identity operation of the same kind, when one exists.
    package static func identity(like op: ColorOperation) -> ColorOperation? {
        switch op {
        case .cdl(let c): return .cdl(CDL(style: c.style))
        case .matrix: return .matrix(.identity)
        case .exposure: return .exposure(stops: 0)
        case .whiteBalance: return .whiteBalance(WhiteBalanceOp(temperature: 0, tint: 0))
        case .saturation: return .saturation(1)
        case .contrast(let c): return .contrast(ContrastOp(amount: 1, pivot: c.pivot, softness: c.softness))
        case .filmFade(let f): return .filmFade(FilmFade(amount: 0, toeWidth: f.toeWidth, highlightRolloff: 0, contrast: 1))
        case .splitTone: return .splitTone(SplitTone(amount: 0))
        case .hueShaping(let bands): return .hueShaping(bands.map { HueBand(centerDegrees: $0.centerDegrees, widthDegrees: $0.widthDegrees) })
        case .primaryGrade: return .primaryGrade(.identity)
        case .blend(let b) where b.a.isEmpty: return .blend(Blend(a: [], b: b.b, amount: 0))
        case .curves(let c):
            func flat(_ p: [SIMD2<Float>]) -> [SIMD2<Float>] { p.map { SIMD2($0.x, $0.x) } }
            return .curves(Curves(master: flat(c.master), red: flat(c.red), green: flat(c.green), blue: flat(c.blue), interpolation: c.interpolation))
        default: return nil
        }
    }

    /// Parameter interpolation between two operations of the same kind and structure.
    package static func interpolate(_ a: ColorOperation, _ b: ColorOperation, _ t: Float) -> ColorOperation? {
        func m(_ x: Float, _ y: Float) -> Float { x + (y - x) * t }
        func m2(_ x: SIMD2<Float>, _ y: SIMD2<Float>) -> SIMD2<Float> { x + (y - x) * t }
        func m3(_ x: SIMD3<Float>, _ y: SIMD3<Float>) -> SIMD3<Float> { x + (y - x) * t }
        switch (a, b) {
        case (.cdl(let x), .cdl(let y)) where x.style == y.style:
            return .cdl(CDL(slope: m3(x.slope, y.slope), offset: m3(x.offset, y.offset), power: m3(x.power, y.power),
                            saturation: m(x.saturation, y.saturation), style: x.style))
        case (.matrix(let x), .matrix(let y)): return .matrix(Matrix3x4(values: zip(x.values, y.values).map { m($0, $1) }))
        case (.exposure(let x), .exposure(let y)): return .exposure(stops: m(x, y))
        case (.whiteBalance(let x), .whiteBalance(let y)): return .whiteBalance(WhiteBalanceOp(temperature: m(x.temperature, y.temperature), tint: m(x.tint, y.tint)))
        case (.saturation(let x), .saturation(let y)): return .saturation(m(x, y))
        case (.contrast(let x), .contrast(let y)) where x.pivot == y.pivot && x.softness == y.softness:
            return .contrast(ContrastOp(amount: m(x.amount, y.amount), pivot: x.pivot, softness: x.softness))
        case (.filmFade(let x), .filmFade(let y)) where x.toeWidth == y.toeWidth:
            return .filmFade(FilmFade(amount: m(x.amount, y.amount), toeWidth: x.toeWidth, highlightRolloff: m(x.highlightRolloff, y.highlightRolloff),
                                      contrast: m(x.contrast, y.contrast)))
        case (.splitTone(let x), .splitTone(let y)):
            // Interpolate the effective tints so that amount scaling stays linear.
            return .splitTone(SplitTone(amount: 1, shadowTint: m2(x.shadowTint * x.amount, y.shadowTint * y.amount),
                                        midtoneTint: m2(x.midtoneTint * x.amount, y.midtoneTint * y.amount),
                                        highlightTint: m2(x.highlightTint * x.amount, y.highlightTint * y.amount),
                                        balance: m(x.balance, y.balance), globalTint: m2(x.globalTint, y.globalTint),
                                        globalSaturation: m(x.globalSaturation, y.globalSaturation), saturatedScale: m(x.saturatedScale, y.saturatedScale)))
        case (.hueShaping(let x), .hueShaping(let y))
            where x.count == y.count && zip(x, y).allSatisfy({ $0.centerDegrees == $1.centerDegrees && $0.widthDegrees == $1.widthDegrees }):
            return .hueShaping(zip(x, y).map {
                HueBand(centerDegrees: $0.centerDegrees, widthDegrees: $0.widthDegrees, hueShiftDegrees: m($0.hueShiftDegrees, $1.hueShiftDegrees),
                        saturationScale: m($0.saturationScale, $1.saturationScale), luminanceOffset: m($0.luminanceOffset, $1.luminanceOffset))
            })
        case (.blend(let x), .blend(let y)) where x.a == y.a && x.b == y.b:
            return .blend(Blend(a: x.a, b: x.b, amount: m(x.amount, y.amount)))
        case (.primaryGrade(let x), .primaryGrade(let y)) where x.allFinite && y.allFinite:
            return .primaryGrade(x.interpolated(to: y, t: t))
        case (.curves(let x), .curves(let y)) where x.interpolation == y.interpolation:
            func pts(_ p: [SIMD2<Float>], _ q: [SIMD2<Float>]) -> [SIMD2<Float>]? {
                guard p.count == q.count, zip(p, q).allSatisfy({ $0.x == $1.x }) else { return nil }
                return zip(p, q).map { m2($0, $1) }
            }
            guard let ms = pts(x.master, y.master), let r = pts(x.red, y.red), let g = pts(x.green, y.green), let bl = pts(x.blue, y.blue) else { return nil }
            return .curves(Curves(master: ms, red: r, green: g, blue: bl, interpolation: x.interpolation))
        default: return a == b ? a : nil
        }
    }
}

// MARK: - Inversion

package enum LookInversion {
    /// ASC CDL inverse (CLF `Rev`): saturation⁻¹ → power⁻¹ → (x − offset) / slope.
    package static func invertCDL(_ c: CDL) throws -> [ColorOperation] {
        guard c.saturation > 0, c.slope.min() > 0 else { throw LookError.notInvertible("CDL with zero slope or saturation") }
        let inv = SIMD3<Float>(repeating: 1) / c.slope
        let sat: ColorOperation = c.style == .clamping
            ? .cdl(CDL(saturation: 1 / c.saturation, style: .clamping)) : .saturation(1 / c.saturation)
        return [sat, .cdl(CDL(power: SIMD3<Float>(repeating: 1) / c.power, style: c.style)),
                .matrix(Matrix3x4(matrix3x3: [inv.x, 0, 0, 0, inv.y, 0, 0, 0, inv.z], offset: -c.offset * inv))]
    }

    /// Analytic (or cheap 1D numerical) inverse of one operation; `nil` when none exists.
    package static func analytic(_ op: ColorOperation) throws -> (ops: [ColorOperation], exact: Bool)? {
        switch op {
        case .exposure(let s): return ([.exposure(stops: -s)], true)
        case .matrix(let m):
            let l = m.linear
            guard abs(l.determinant) > 1e-12 else { return nil }
            let li = l.inverse
            return ([.matrix(Matrix3x4(linear: li, offset: -(li * m.offset)))], true)
        case .whiteBalance(let w):
            return ([.matrix(Matrix3x4(linear: WhiteBalance.matrix(temperature: Double(w.temperature), tint: Double(w.tint)).inverse))], true)
        case .saturation(let s): return s > 0 ? ([.saturation(1 / s)], true) : nil
        case .contrast(let c) where c.softness == 0: return ([.contrast(ContrastOp(amount: 1 / c.amount, pivot: c.pivot))], true)
        case .range(let r): return r.minOut != r.maxOut ? ([.range(r.inverse)], !r.clamp) : nil
        case .clamp: return ([], false)
        case .transfer(let t, let d): return ([.transfer(t, d.inverse)], true)
        case .gamut(let a, let b, let ad): return ([.gamut(from: b, to: a, adaptation: ad)], true)
        case .log(var p):
            p.direction = p.direction.inverse
            return ([.log(p)], true)
        case .cdl(let c): return (try invertCDL(c), c.style == .noClamp)
        case .lut1D(let l) where l.isMonotonic:
            let lo = l.table.reduce(SIMD3<Float>(repeating: .infinity)) { simd_min($0, $1) }
            let hi = l.table.reduce(SIMD3<Float>(repeating: -.infinity)) { simd_max($0, $1) }
            guard all(lo .< hi) else { return nil }
            return ([.lut1D(try LUT1D.generate(size: max(l.size, 1024), domainMin: lo, domainMax: hi) { l.inverseSample($0) })], false)
        case .curves:
            let fwd = PreparedChain([op])
            let ramp = try LUT1D.generate(size: 4096, domainMin: .zero, domainMax: .one) { fwd.apply($0) }
            guard ramp.isMonotonic else { return nil }
            return try analytic(.lut1D(ramp)).map { ($0.ops, false) }
        default: return nil
        }
    }

    /// Newton lattice inversion of a forward chain on `[0,1]³` outputs.
    package static func numerical3D(_ f: PreparedChain, size: Int) throws -> LookLUT3D {
        let lut = try LUT3D.generate(size: size) { y in
            var x = y
            for _ in 0..<30 {
                let fx = f.apply(x) - y
                if simd_reduce_max(simd_abs(fx)) < 1e-7 { break }
                let h = 1e-4
                let j = Mat3(columns: ((f.apply(x + Vec3(h, 0, 0)) - f.apply(x)) / h,
                                       (f.apply(x + Vec3(0, h, 0)) - f.apply(x)) / h,
                                       (f.apply(x + Vec3(0, 0, h)) - f.apply(x)) / h))
                guard abs(j.determinant) > 1e-12 else { break }
                var step = j.inverse * fx
                let len = simd_length(step)
                if len > 0.25 { step *= 0.25 / len }
                x -= step
            }
            return x
        }
        return try LookLUT3D(lut: lut)
    }

    /// Max `|f(f⁻¹(y)) − y|` for `y = f(x)` over deterministic `x ∈ [0.05, 0.95]³` (points that have a preimage).
    package static func roundTripError(forward: PreparedChain, inverse: PreparedChain) -> Float {
        var rng = SplitMix64(seed: 0x1F_E44)
        var m = 0.0
        for _ in 0..<1024 {
            let x = Vec3(rng.nextUniform(), rng.nextUniform(), rng.nextUniform()) * 0.9 + Vec3(repeating: 0.05)
            let y = forward.apply(x)
            let e = simd_reduce_max(simd_abs(forward.apply(inverse.apply(y)) - y)) / max(1, simd_reduce_max(simd_abs(y)))
            if e.isFinite { m = max(m, e) }
        }
        return Float(m)
    }
}

// MARK: - Color difference

package enum DeltaE {
    /// Absolute CIE XYZ (cd/m², D65) of an encoded value in `space`.
    package static func absoluteXYZ(_ v: Vec3, space: ColorSpace) -> Vec3 {
        var lin = space.transfer.isLinear ? v : LookMath.transfer(v, space.transfer, .decode)
        if space.range == .video { lin = LookMath.range(lin, .videoToFull(bitDepth: 10)) }
        let toD65 = ColorMatrices.adaptation(from: ColorMatrices.whiteXYZ(space.primaries), to: ColorMatrices.d65XYZ, method: .bradford)
        let xyz = toD65 * ColorMatrices.rgbToXYZ(of: space.primaries) * lin
        let white: Double
        switch space.transfer.normalized {
        case .pq(let w): white = Double(w)
        case .hlg(let w, _, _): white = Double(w)
        default: white = 100
        }
        return xyz * white
    }

    /// BT.2124 ΔE ITP from absolute XYZ.
    package static func itp(_ a: Vec3, _ b: Vec3) -> Double {
        func ictcp(_ xyz: Vec3) -> Vec3 {
            let rgb = simd_max(ColorMatrices.xyzToRGB(.rec2020) * xyz, .zero)
            let lms = Mat3(rowMajor: [[1688, 2146, 262], [683, 2951, 462], [99, 309, 3688]]) * rgb / 4096
            let p = Vec3(Transfer.encodePQNits(lms.x), Transfer.encodePQNits(lms.y), Transfer.encodePQNits(lms.z))
            return Vec3(0.5 * p.x + 0.5 * p.y, (6610 * p.x - 13613 * p.y + 7003 * p.z) / 4096, (17933 * p.x - 17390 * p.y - 543 * p.z) / 4096)
        }
        let x = ictcp(a), y = ictcp(b)
        let d = Vec3(x.x - y.x, 0.5 * (x.y - y.y), x.z - y.z)
        return 720 * simd_length(d)
    }

    package static func lab(_ xyz: Vec3, whiteY: Double = 100) -> Vec3 {
        let w = ColorMatrices.d65XYZ * whiteY
        func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
        let fx = f(xyz.x / w.x), fy = f(xyz.y / w.y), fz = f(xyz.z / w.z)
        return Vec3(116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    /// CIEDE2000 between absolute XYZ values (diffuse white = 100 cd/m²).
    package static func ciede2000(_ a: Vec3, _ b: Vec3) -> Double { ciede2000(lab: lab(a), lab(b)) }

    /// CIEDE2000 between two CIELAB values (Sharma, Wu & Dalal 2005).
    package static func ciede2000(lab l1: Vec3, _ l2: Vec3) -> Double {
        let c1 = hypot(l1.y, l1.z), c2 = hypot(l2.y, l2.z)
        let cbar = (c1 + c2) / 2
        let g = 0.5 * (1 - (pow(cbar, 7) / (pow(cbar, 7) + pow(25, 7))).squareRoot())
        let a1 = (1 + g) * l1.y, a2 = (1 + g) * l2.y
        let cp1 = hypot(a1, l1.z), cp2 = hypot(a2, l2.z)
        func hue(_ b: Double, _ a: Double) -> Double {
            if a == 0 && b == 0 { return 0 }
            let h = atan2(b, a) * 180 / .pi
            return h < 0 ? h + 360 : h
        }
        let h1 = hue(l1.z, a1), h2 = hue(l2.z, a2)
        let dl = l2.x - l1.x, dc = cp2 - cp1
        var dh = 0.0
        if cp1 * cp2 != 0 {
            dh = h2 - h1
            if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
        }
        let dH = 2 * (cp1 * cp2).squareRoot() * sin(dh * .pi / 360)
        let lbar = (l1.x + l2.x) / 2, cpbar = (cp1 + cp2) / 2
        var hbar = h1 + h2
        if cp1 * cp2 != 0 {
            if abs(h1 - h2) > 180 { hbar += hbar < 360 ? 360 : -360 }
            hbar /= 2
        }
        let t = 1 - 0.17 * cos((hbar - 30) * .pi / 180) + 0.24 * cos(2 * hbar * .pi / 180)
            + 0.32 * cos((3 * hbar + 6) * .pi / 180) - 0.20 * cos((4 * hbar - 63) * .pi / 180)
        let dtheta = 30 * exp(-pow((hbar - 275) / 25, 2))
        let rc = 2 * (pow(cpbar, 7) / (pow(cpbar, 7) + pow(25, 7))).squareRoot()
        let sl = 1 + 0.015 * pow(lbar - 50, 2) / (20 + pow(lbar - 50, 2)).squareRoot()
        let sc = 1 + 0.045 * cpbar, sh = 1 + 0.015 * cpbar * t
        let rt = -sin(2 * dtheta * .pi / 180) * rc
        return (pow(dl / sl, 2) + pow(dc / sc, 2) + pow(dH / sh, 2) + rt * (dc / sc) * (dH / sh)).squareRoot()
    }
}
