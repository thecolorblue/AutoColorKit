import Foundation
import simd

/// Piecewise cubic Hermite curve with per-segment tangents and linear extrapolation.
/// Monotone (Fritsch–Carlson), natural cubic spline and linear curves all reduce to this form, which the GPU
/// evaluates with the same coefficients.
package struct CurveSpline: Sendable, Hashable {
    package let xs: [Double]
    package let ys: [Double]
    /// Tangent at the start / end of each segment.
    package let m0: [Double]
    package let m1: [Double]

    package init?(points: [SIMD2<Float>], interpolation: CurveInterpolation) {
        guard points.count >= 2 else { return nil }
        let x = points.map { Double($0.x) }, y = points.map { Double($0.y) }
        let n = x.count
        let h = (0..<(n - 1)).map { x[$0 + 1] - x[$0] }
        let d = (0..<(n - 1)).map { (y[$0 + 1] - y[$0]) / h[$0] }
        var a = [Double](), b = [Double]()
        switch interpolation {
        case .linear:
            a = d
            b = d
        case .monotoneCubicHermite:
            var m = [Double](repeating: 0, count: n)
            m[0] = d[0]
            m[n - 1] = d[n - 2]
            for i in 1..<(n - 1) { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
            for i in 0..<(n - 1) {
                if d[i] == 0 { m[i] = 0; m[i + 1] = 0; continue }
                let al = m[i] / d[i], be = m[i + 1] / d[i]
                let s = al * al + be * be
                if s > 9 {
                    let t = 3 / s.squareRoot()
                    m[i] = t * al * d[i]
                    m[i + 1] = t * be * d[i]
                }
            }
            a = Array(m.dropLast())
            b = Array(m.dropFirst())
        case .naturalCubicSpline:
            // Second derivatives M with M0 = Mn-1 = 0 (tridiagonal solve).
            var mm = [Double](repeating: 0, count: n)
            if n > 2 {
                var sub = [Double](repeating: 0, count: n), diag = [Double](repeating: 1, count: n)
                var sup = [Double](repeating: 0, count: n), rhs = [Double](repeating: 0, count: n)
                for i in 1..<(n - 1) {
                    sub[i] = h[i - 1]
                    diag[i] = 2 * (h[i - 1] + h[i])
                    sup[i] = h[i]
                    rhs[i] = 6 * (d[i] - d[i - 1])
                }
                for i in 1..<n {
                    let w = sub[i] / diag[i - 1]
                    diag[i] -= w * sup[i - 1]
                    rhs[i] -= w * rhs[i - 1]
                }
                mm[n - 1] = rhs[n - 1] / diag[n - 1]
                for i in stride(from: n - 2, through: 0, by: -1) { mm[i] = (rhs[i] - sup[i] * mm[i + 1]) / diag[i] }
                mm[0] = 0
                mm[n - 1] = 0
            }
            for i in 0..<(n - 1) {
                a.append(d[i] - h[i] * (2 * mm[i] + mm[i + 1]) / 6)
                b.append(d[i] + h[i] * (mm[i] + 2 * mm[i + 1]) / 6)
            }
        }
        xs = x
        ys = y
        m0 = a
        m1 = b
    }

    package func evaluate(_ v: Double) -> Double {
        let n = xs.count
        if v <= xs[0] { return ys[0] + m0[0] * (v - xs[0]) }
        if v >= xs[n - 1] { return ys[n - 1] + m1[n - 2] * (v - xs[n - 1]) }
        var i = 0
        while i < n - 2 && v > xs[i + 1] { i += 1 }
        let h = xs[i + 1] - xs[i]
        let t = (v - xs[i]) / h
        let t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * ys[i] + (t3 - 2 * t2 + t) * h * m0[i] + (-2 * t3 + 3 * t2) * ys[i + 1] + (t3 - t2) * h * m1[i]
    }
}

/// Shared math for the Look layer's own operations. Pipeline math (A.1–A.6, G.7) is called, never duplicated.
package enum LookMath {
    package static let rec709Luma = Vec3(0.2126, 0.7152, 0.0722)

    package static func cdl(_ v: Vec3, _ c: CDL) -> Vec3 {
        var o = v * Vec3(c.slope) + Vec3(c.offset)
        let p = Vec3(c.power)
        switch c.style {
        case .clamping:
            o = simd_clamp(o, .zero, .one)
            o = Vec3(pow(o.x, p.x), pow(o.y, p.y), pow(o.z, p.z))
        case .noClamp:
            o = Vec3(o.x < 0 ? o.x : pow(o.x, p.x), o.y < 0 ? o.y : pow(o.y, p.y), o.z < 0 ? o.z : pow(o.z, p.z))
        }
        o = saturate(o, Double(c.saturation))
        return c.style == .clamping ? simd_clamp(o, .zero, .one) : o
    }

    package static func saturate(_ v: Vec3, _ s: Double) -> Vec3 {
        let y = (rec709Luma * v).sum()
        return Vec3(repeating: y) + (v - Vec3(repeating: y)) * s
    }

    package static func contrast(_ v: Vec3, _ c: ContrastOp) -> Vec3 {
        let p = Double(c.pivot), a = Double(c.amount), s = Double(c.softness)
        func f(_ x: Double) -> Double {
            let d = x - p
            return p + d * a / (1 + (a - 1) * min(abs(d) / 0.45, 1) * s)
        }
        return Vec3(f(v.x), f(v.y), f(v.z))
    }

    package static func range(_ v: Vec3, _ r: RangeOp) -> Vec3 {
        let scale = Double(r.maxOut - r.minOut) / Double(r.maxIn - r.minIn)
        var o = (v - Vec3(repeating: Double(r.minIn))) * scale + Vec3(repeating: Double(r.minOut))
        if r.clamp {
            let lo = Double(min(r.minOut, r.maxOut)), hi = Double(max(r.minOut, r.maxOut))
            o = simd_clamp(o, Vec3(repeating: lo), Vec3(repeating: hi))
        }
        return o
    }

    package static func clamp(_ v: Vec3, _ c: ClampOp) -> Vec3 {
        var o = v
        if let l = c.lower { o = simd_max(o, Vec3(repeating: Double(l))) }
        if let u = c.upper { o = simd_min(o, Vec3(repeating: Double(u))) }
        return o
    }

    // MARK: Creative (DWG/DI)

    /// S-curve + matte toe + highlight rolloff on DI luminance (`CinematicLook.toneDI` generalized).
    package static func filmTone(_ y: Double, _ f: FilmFade) -> Double {
        let c = Double(f.contrast)
        let p = Transfer.diMiddleGrey
        let d = y - p
        var s = p + d * c / (1 + (c - 1) * min(abs(d) / 0.45, 1) * 0.6)
        s += Double(f.amount) * (1 - ScalarMath.smoothstep(0.0, Double(f.toeWidth), s))
        let r = Double(f.highlightRolloff)
        if r > 0, s > 0.75 {
            let e = s - 0.75
            s = 0.75 + e / (1 + r * e / 0.25)
        }
        return s
    }

    package static func filmFade(_ v: Vec3, _ f: FilmFade) -> Vec3 {
        let lin = PrimaryGrade.decodeDI(v)
        let yLin = (ColorMatrices.dwgY * lin).sum()
        guard yLin > 1e-7 else { return v }
        let toned = lin * (Transfer.decodeDI(filmTone(Transfer.encodeDI(yLin), f)) / yLin)
        return PrimaryGrade.encodeDI(toned)
    }

    package static func bump(_ deg: Double, center: Double, width: Double) -> Double {
        var d = abs(deg - center).truncatingRemainder(dividingBy: 360)
        if d > 180 { d = 360 - d }
        return 1 - ScalarMath.smoothstep(0, width, d)
    }

    /// Neutral gating for hue bands: no effect on greys, full effect from Oklab chroma 0.02.
    package static func neutralGate(_ chroma: Double) -> Double { ScalarMath.smoothstep(0.0, 0.02, chroma) }

    package static func hueShaping(_ v: Vec3, _ bands: [HueBand]) -> Vec3 {
        let lin = PrimaryGrade.decodeDI(v)
        guard (ColorMatrices.dwgY * lin).sum() > 1e-7 else { return v }
        let lab = Oklab.fromDWG(lin)
        let ab = SIMD2(lab.y, lab.z)
        let chroma = simd_length(ab)
        guard chroma > 1e-5 else { return v }
        let deg = (atan2(ab.y, ab.x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        let gate = neutralGate(chroma)
        var shift = 0.0, sat = 1.0, dl = 0.0
        for b in bands {
            let w = bump(deg, center: Double(b.centerDegrees), width: Double(b.widthDegrees)) * gate
            shift += w * Double(b.hueShiftDegrees)
            sat *= 1 + w * (Double(b.saturationScale) - 1)
            dl += w * Double(b.luminanceOffset)
        }
        let r = (deg + shift) * .pi / 180
        let nab = SIMD2(cos(r), sin(r)) * chroma * max(sat, 0)
        return PrimaryGrade.encodeDI(Oklab.toDWG(Vec3(lab.x + dl, nab.x, nab.y)))
    }

    package static func splitTone(_ v: Vec3, _ s: SplitTone) -> Vec3 {
        let lin = PrimaryGrade.decodeDI(v)
        guard (ColorMatrices.dwgY * lin).sum() > 1e-7 else { return v }
        let lab = Oklab.fromDWG(lin)
        let l = lab.x
        var ab = SIMD2(lab.y, lab.z)
        let chroma = simd_length(ab)
        let k = Double(s.saturatedScale)
        ab *= (k + (1 - k) * (1 - ScalarMath.smoothstep(0.04, 0.16, chroma))) * Double(s.globalSaturation)
        let bal = Double(s.balance) * 0.1
        let ws = 1 - ScalarMath.smoothstep(0.25 + bal, 0.62 + bal, l)
        let wh = ScalarMath.smoothstep(0.55 + bal, 0.95 + bal, l)
        let wm = max(0, 1 - ws - wh)
        let tint = SIMD2<Double>(s.shadowTint) * ws + SIMD2<Double>(s.midtoneTint) * wm + SIMD2<Double>(s.highlightTint) * wh
        ab += tint * Double(s.amount)
        ab += SIMD2<Double>(s.globalTint) * ScalarMath.smoothstep(0.0, 0.3, l)
        return PrimaryGrade.encodeDI(Oklab.toDWG(Vec3(l, ab.x, ab.y)))
    }

    // MARK: Transfers

    package static func transfer(_ v: Vec3, _ curve: TransferCurve, _ dir: TransferDirection) -> Vec3 {
        switch curve.normalized {
        case .standard(let f):
            return dir == .decode ? Vec3(Transfer.decode(f, v.x), Transfer.decode(f, v.y), Transfer.decode(f, v.z))
                                  : Vec3(Transfer.encode(f, v.x), Transfer.encode(f, v.y), Transfer.encode(f, v.z))
        case .gamma(let g):
            let p = dir == .decode ? Double(g) : 1 / Double(g)
            return Vec3(ScalarMath.signedPow(v.x, p), ScalarMath.signedPow(v.y, p), ScalarMath.signedPow(v.z, p))
        case .pq(let w):
            let wd = Double(w)
            if dir == .decode { return Vec3(Transfer.decodePQNits(v.x), Transfer.decodePQNits(v.y), Transfer.decodePQNits(v.z)) / wd }
            return Vec3(Transfer.encodePQNits(v.x * wd), Transfer.encodePQNits(v.y * wd), Transfer.encodePQNits(v.z * wd))
        case .hlg(let w, let peak, let g):
            let gamma = Transfer.resolvedHLGGamma(peakNits: Double(peak), override: g.map(Double.init))
            if dir == .decode {
                let e = Vec3(Transfer.decodeHLGInvOETF(v.x), Transfer.decodeHLGInvOETF(v.y), Transfer.decodeHLGInvOETF(v.z))
                return Transfer.hlgOOTF(e, peakNits: Double(peak), gamma: gamma) / Double(w)
            }
            let e = Transfer.hlgInverseOOTF(v * Double(w), peakNits: Double(peak), gamma: gamma)
            return Vec3(Transfer.encodeHLGOETF(e.x), Transfer.encodeHLGOETF(e.y), Transfer.encodeHLGOETF(e.z))
        }
    }

    // MARK: Log

    package static func log(_ v: Vec3, _ p: LogParameters) -> Vec3 {
        let b = Double(p.base), ls = Double(p.logSideSlope), lo = Double(p.logSideOffset)
        let ms = Double(p.linSideSlope), mo = Double(p.linSideOffset)
        let lnb = Foundation.log(b)
        func enc(_ x: Double) -> Double {
            if let brk = p.linSideBreak.map(Double.init), x < brk {
                let yb = ls * Foundation.log(ms * brk + mo) / lnb + lo
                let slope = ls * ms / ((ms * brk + mo) * lnb)
                return yb + slope * (x - brk)
            }
            return ls * Foundation.log(max(ms * x + mo, 1e-30)) / lnb + lo
        }
        func dec(_ y: Double) -> Double {
            if let brk = p.linSideBreak.map(Double.init) {
                let yb = ls * Foundation.log(ms * brk + mo) / lnb + lo
                if y < yb {
                    let slope = ls * ms / ((ms * brk + mo) * lnb)
                    return brk + (y - yb) / slope
                }
            }
            return (pow(b, (y - lo) / ls) - mo) / ms
        }
        return p.direction == .encode ? Vec3(enc(v.x), enc(v.y), enc(v.z)) : Vec3(dec(v.x), dec(v.y), dec(v.z))
    }

    // MARK: Gamut mapping

    package static func softCompress(_ v: Vec3, threshold: Double, limit: Double, power: Double) -> Vec3 {
        let ach = max(v.x, v.y, v.z)
        guard ach != 0 else { return v }
        let scale = (limit - threshold) / pow(pow((1 - threshold) / (limit - threshold), -power) - 1, 1 / power)
        func comp(_ c: Double) -> Double {
            let d = (ach - c) / abs(ach)
            guard d > threshold else { return c }
            let x = (d - threshold) / scale
            let cd = threshold + scale * x / pow(1 + pow(x, power), 1 / power)
            return ach - cd * abs(ach)
        }
        return Vec3(comp(v.x), comp(v.y), comp(v.z))
    }
}

/// An operation resolved for repeated CPU evaluation (matrices, splines and grades precomputed).
package indirect enum PreparedOp: Sendable {
    case affine(Mat3, Vec3)
    case cdl(CDL)
    case curves(master: CurveSpline?, r: CurveSpline?, g: CurveSpline?, b: CurveSpline?)
    case saturation(Double)
    case contrast(ContrastOp)
    case range(RangeOp)
    case clamp(ClampOp)
    case filmFade(FilmFade)
    case splitTone(SplitTone)
    case hueShaping([HueBand])
    case primaryGrade(PrimaryGrade)
    case transfer(TransferCurve, TransferDirection)
    case gamutMap(GamutMapping, Vec3)
    case lut1D(LUT1D)
    case lut3D(LookLUT3D)
    case blend(PreparedChain, PreparedChain, Double)
    case toneMap(ToneMapOperator)
    case log(LogParameters)

    init(_ op: ColorOperation) {
        switch op {
        case .cdl(let c): self = .cdl(c)
        case .matrix(let m): self = .affine(m.linear, m.offset)
        case .curves(let c):
            self = .curves(master: CurveSpline(points: c.master, interpolation: c.interpolation),
                           r: CurveSpline(points: c.red, interpolation: c.interpolation),
                           g: CurveSpline(points: c.green, interpolation: c.interpolation),
                           b: CurveSpline(points: c.blue, interpolation: c.interpolation))
        case .exposure(let s): self = .affine(Mat3.identity3 * exp2(Double(s)), .zero)
        case .whiteBalance(let w): self = .affine(WhiteBalance.matrix(temperature: Double(w.temperature), tint: Double(w.tint)), .zero)
        case .saturation(let s): self = .saturation(Double(s))
        case .contrast(let c): self = .contrast(c)
        case .range(let r): self = .range(r)
        case .clamp(let c): self = .clamp(c)
        case .filmFade(let f): self = .filmFade(f)
        case .splitTone(let s): self = .splitTone(s)
        case .hueShaping(let b): self = .hueShaping(b)
        case .primaryGrade(let g): self = .primaryGrade(PrimaryGrade(g))
        case .transfer(let t, let d): self = .transfer(t, d)
        case .gamut(let a, let b, let ad): self = .affine(ColorMatrices.conversion(from: a, to: b, adaptation: ad), .zero)
        case .gamutMap(let m):
            if case .desaturateNegative(let p) = m { self = .gamutMap(m, p.luminanceWeights) } else { self = .gamutMap(m, .zero) }
        case .lut1D(let l): self = .lut1D(l)
        case .lut3D(let l): self = .lut3D(l)
        case .blend(let b): self = .blend(PreparedChain(b.a), PreparedChain(b.b), Double(b.amount))
        case .toneMap(let t): self = .toneMap(t)
        case .log(let p): self = .log(p)
        }
    }

    func apply(_ v: Vec3) -> Vec3 {
        switch self {
        case .affine(let m, let o): return m * v + o
        case .cdl(let c): return LookMath.cdl(v, c)
        case .curves(let m, let r, let g, let b):
            var o = Vec3(r?.evaluate(v.x) ?? v.x, g?.evaluate(v.y) ?? v.y, b?.evaluate(v.z) ?? v.z)
            if let m { o = Vec3(m.evaluate(o.x), m.evaluate(o.y), m.evaluate(o.z)) }
            return o
        case .saturation(let s): return LookMath.saturate(v, s)
        case .contrast(let c): return LookMath.contrast(v, c)
        case .range(let r): return LookMath.range(v, r)
        case .clamp(let c): return LookMath.clamp(v, c)
        case .filmFade(let f): return LookMath.filmFade(v, f)
        case .splitTone(let s): return LookMath.splitTone(v, s)
        case .hueShaping(let b): return LookMath.hueShaping(v, b)
        case .primaryGrade(let g): return g.applyToDI(PrimaryGrade.decodeDI(v))
        case .transfer(let t, let d): return LookMath.transfer(v, t, d)
        case .gamutMap(let m, let y):
            switch m {
            case .desaturateNegative: return OutputTransform.desaturateNegative(v, outY: y)
            case .softCompression(let t, let l, let p): return LookMath.softCompress(v, threshold: Double(t), limit: Double(l), power: Double(p))
            }
        case .lut1D(let l): return l.sample(v)
        case .lut3D(let l): return l.sample(v)
        case .blend(let a, let b, let k): return simd_mix(a.apply(v), b.apply(v), Vec3(repeating: k))
        case .toneMap(let t): return ToneMapping.apply(t, v)
        case .log(let p): return LookMath.log(v, p)
        }
    }
}

/// A prepared, immutable operation chain.
package struct PreparedChain: Sendable {
    package let ops: [PreparedOp]

    package init(_ ops: [ColorOperation]) { self.ops = ops.map(PreparedOp.init) }

    package func apply(_ v: Vec3) -> Vec3 {
        var x = v
        for op in ops { x = op.apply(x) }
        return x
    }
}
