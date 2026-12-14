import AutoColorCore
import Foundation
import simd

/// Op-type codes; mirrored by the `LK_*` constants in `Shaders/AutoColor.metal`.
package enum LookGPUOp: Int32, Sendable {
    case cdl = 1, matrix = 2, curves = 3, saturation = 6, contrast = 7, range = 8, clamp = 9, filmFade = 10, splitTone = 11
    case hueShaping = 12, primary = 13, transfer = 14, gamutDesaturate = 16, gamutSoft = 17, lut1D = 18, lut3D = 19
    case blendBegin = 20, blendMid = 21, blendEnd = 22, toneMapA6 = 23, bt2390 = 24, bt2446 = 25, hdr10Plus = 26, log = 27
}

/// A Look flattened for the uber-kernel: op-type sequence (function constants), uniform floats and sampled payloads.
package struct LookGPUProgram: Sendable {
    package static let maxSlots = 16
    package static let maxSampled = 2
    package static let headerFloats = 64

    package var opTypes: [Int32] = []
    package var uniforms: [Float] = Array(repeating: 0, count: headerFloats)
    package var lut3D: [LUT3D] = []
    package var lut1D: [LUT1D?] = []

    /// Payload identity used by `CompiledLook.updating(look:)` (sampled data must be unchanged).
    package var sampledKey: [Int] { lut3D.map(\.hashValue) + lut1D.map { $0?.hashValue ?? 0 } }
}

package enum LookGPUEncoder {
    /// Why a chain cannot run on the analytic uber-kernel.
    package enum Rejection: Error, Sendable { case tooManyOps, tooManySampled, nestedBlend, sampledInBlend }

    package static func encode(_ ops: [ColorOperation]) throws(Rejection) -> LookGPUProgram {
        var p = LookGPUProgram()
        writeOklabHeader(&p)
        try append(ops, to: &p, depth: 0)
        guard p.opTypes.count <= LookGPUProgram.maxSlots else { throw .tooManyOps }
        return p
    }

    static func writeOklabHeader(_ p: inout LookGPUProgram) {
        let mats = [Oklab.dwgToLMS, Oklab.lmsToDWG, Oklab.m2, Oklab.m2Inv]
        for (k, m) in mats.enumerated() {
            for (i, v) in m.rowMajorValues.enumerated() { p.uniforms[16 + 9 * k + i] = Float(v) }
        }
    }

    private static func slot(_ type: LookGPUOp, _ data: [Float], _ p: inout LookGPUProgram) throws(Rejection) {
        let index = p.opTypes.count
        guard index < LookGPUProgram.maxSlots else { throw .tooManyOps }
        p.uniforms[index] = Float(p.uniforms.count)
        p.uniforms += data
        p.opTypes.append(type.rawValue)
    }

    private static func m3(_ m: Mat3) -> [Float] { m.rowMajorValues.map(Float.init) }

    private static func append(_ ops: [ColorOperation], to p: inout LookGPUProgram, depth: Int) throws(Rejection) {
        for op in ops { try append(op, to: &p, depth: depth) }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private static func append(_ op: ColorOperation, to p: inout LookGPUProgram, depth: Int) throws(Rejection) {
        func matrix(_ m: Mat3, _ o: Vec3 = .zero) throws(Rejection) {
            try slot(.matrix, m3(m) + [Float(o.x), Float(o.y), Float(o.z)], &p)
        }
        switch op {
        case .matrix(let m): try matrix(m.linear, m.offset)
        case .exposure(let s): try matrix(Mat3.identity3 * exp2(Double(s)))
        case .whiteBalance(let w): try matrix(WhiteBalance.matrix(temperature: Double(w.temperature), tint: Double(w.tint)))
        case .gamut(let a, let b, let ad): try matrix(ColorMatrices.conversion(from: a, to: b, adaptation: ad))
        case .cdl(let c):
            try slot(.cdl, [c.slope.x, c.slope.y, c.slope.z, c.offset.x, c.offset.y, c.offset.z, c.power.x, c.power.y, c.power.z,
                            c.saturation, c.style == .clamping ? 0 : 1], &p)
        case .curves(let c):
            var data: [Float] = [c.master, c.red, c.green, c.blue].map { Float($0.count) }
            for pts in [c.master, c.red, c.green, c.blue] {
                var block = [Float](repeating: 0, count: 64)
                if let s = CurveSpline(points: pts, interpolation: c.interpolation) {
                    for i in s.xs.indices { block[i] = Float(s.xs[i]); block[16 + i] = Float(s.ys[i]) }
                    for i in s.m0.indices { block[32 + i] = Float(s.m0[i]); block[48 + i] = Float(s.m1[i]) }
                }
                data += block
            }
            try slot(.curves, data, &p)
        case .saturation(let s): try slot(.saturation, [s], &p)
        case .contrast(let c): try slot(.contrast, [c.amount, c.pivot, c.softness], &p)
        case .range(let r): try slot(.range, [r.minIn, r.maxIn, r.minOut, r.maxOut, r.clamp ? 1 : 0], &p)
        case .clamp(let c): try slot(.clamp, [c.lower == nil ? 0 : 1, c.lower ?? 0, c.upper == nil ? 0 : 1, c.upper ?? 0], &p)
        case .filmFade(let f): try slot(.filmFade, [f.amount, f.toeWidth, f.highlightRolloff, f.contrast], &p)
        case .splitTone(let s):
            try slot(.splitTone, [s.amount, s.shadowTint.x, s.shadowTint.y, s.midtoneTint.x, s.midtoneTint.y, s.highlightTint.x,
                                  s.highlightTint.y, s.balance, s.globalTint.x, s.globalTint.y, s.globalSaturation, s.saturatedScale], &p)
        case .hueShaping(let bands):
            var data: [Float] = [Float(bands.count)]
            for b in bands.prefix(HueBand.maxBands) {
                data += [b.centerDegrees, b.widthDegrees, b.hueShiftDegrees, b.saturationScale, b.luminanceOffset]
            }
            try slot(.hueShaping, data + Array(repeating: 0, count: 5 * (HueBand.maxBands - min(bands.count, HueBand.maxBands))), &p)
        case .primaryGrade(let g):
            let pg = PrimaryGrade(g)
            let v3 = { (v: Vec3) -> [Float] in [Float(v.x), Float(v.y), Float(v.z)] }
            try slot(.primary, m3(pg.linearMatrix) + [Float(pg.pivot), Float(pg.contrast)] + v3(pg.lift) + v3(pg.gammaPower) + v3(pg.gain)
                     + [Float(pg.shadows), Float(pg.highlights), Float(pg.saturation), Float(pg.vibrance)], &p)
        case .transfer(let t, let d):
            let dir: Float = d == .decode ? 0 : 1
            switch t.normalized {
            case .standard(let f): try slot(.transfer, [Float(TransferFunction.allCases.firstIndex(of: f)!), dir, 0, 0, 0], &p)
            case .gamma(let g): try slot(.transfer, [20, dir, g, 0, 0], &p)
            case .pq(let w): try slot(.transfer, [21, dir, w, 0, 0], &p)
            case .hlg(let w, let peak, let g):
                let gamma = Transfer.resolvedHLGGamma(peakNits: Double(peak), override: g.map(Double.init))
                try slot(.transfer, [22, dir, w, peak, Float(gamma)], &p)
            }
        case .gamutMap(.desaturateNegative(let prim)):
            let y = prim.luminanceWeights
            try slot(.gamutDesaturate, [Float(y.x), Float(y.y), Float(y.z)], &p)
        case .gamutMap(.softCompression(let t, let l, let pw)):
            let (td, ld, pd) = (Double(t), Double(l), Double(pw))
            let scale = (ld - td) / pow(pow((1 - td) / (ld - td), -pd) - 1, 1 / pd)
            try slot(.gamutSoft, [t, l, pw, Float(scale)], &p)
        case .lut1D(let l):
            let k = sampledIndex(p)
            guard k < LookGPUProgram.maxSampled else { throw .tooManySampled }
            setSampled(&p, k, lut3D: nil, lut1D: l)
            try slot(.lut1D, [Float(k), Float(l.size), l.domainMin.x, l.domainMin.y, l.domainMin.z, l.domainMax.x, l.domainMax.y, l.domainMax.z], &p)
        case .lut3D(let l):
            let k = sampledIndex(p)
            guard k < LookGPUProgram.maxSampled else { throw .tooManySampled }
            setSampled(&p, k, lut3D: l.lut, lut1D: l.shaper)
            let s = l.shaper
            try slot(.lut3D, [Float(k), Float(l.size), l.lut.domainMin.x, l.lut.domainMin.y, l.lut.domainMin.z,
                              l.lut.domainMax.x, l.lut.domainMax.y, l.lut.domainMax.z, s == nil ? 0 : 1, Float(s?.size ?? 0),
                              s?.domainMin.x ?? 0, s?.domainMin.y ?? 0, s?.domainMin.z ?? 0, s?.domainMax.x ?? 1, s?.domainMax.y ?? 1,
                              s?.domainMax.z ?? 1, l.interpolation == .trilinear ? 1 : 0, l.outOfDomain == .passThrough ? 1 : 0], &p)
        case .blend(let b):
            guard depth == 0 else { throw .nestedBlend }
            guard !(b.a + b.b).contains(where: \.isSampled) else { throw .sampledInBlend }
            try slot(.blendBegin, [], &p)
            try append(b.a, to: &p, depth: 1)
            try slot(.blendMid, [], &p)
            try append(b.b, to: &p, depth: 1)
            try slot(.blendEnd, [b.amount], &p)
        case .toneMap(let t):
            switch t {
            case .bypass: return
            case .filmicRolloff(let w, let peak): try slot(.toneMapA6, [peak / w, 0], &p)
            case .hdrToSDR: try slot(.toneMapA6, [1, 1], &p)
            case .bt2390EETF(let target, let source, let w): try slot(.bt2390, [source, target, w], &p)
            case .bt2446MethodA(let target, let w): try slot(.bt2446, [target, w], &p)
            case .hdr10PlusBezier(let c):
                let anchors = c.anchors + Array(repeating: 0, count: 15 - c.anchors.count)
                try slot(.hdr10Plus, [c.kneePointX, c.kneePointY, Float(c.anchors.count)] + anchors + [c.targetDisplayLuminance, c.sourceMaxLuminance], &p)
            }
        case .log(let l):
            try slot(.log, [l.base, l.logSideSlope, l.logSideOffset, l.linSideSlope, l.linSideOffset, l.linSideBreak == nil ? 0 : 1,
                            l.linSideBreak ?? 0, l.direction == .encode ? 0 : 1], &p)
        }
    }

    private static func sampledIndex(_ p: LookGPUProgram) -> Int { max(p.lut3D.count, p.lut1D.count) }

    private static func setSampled(_ p: inout LookGPUProgram, _ k: Int, lut3D: LUT3D?, lut1D: LUT1D?) {
        while p.lut3D.count <= k { p.lut3D.append(Self.placeholder3D) }
        while p.lut1D.count <= k { p.lut1D.append(nil) }
        if let lut3D { p.lut3D[k] = lut3D }
        p.lut1D[k] = lut1D
    }

    static let placeholder3D = try! LUT3D(size: 2, table: Array(repeating: .zero, count: 8))
}
