import Foundation

/// Transfer functions (Appendix B.2 / A.2).
public enum TransferFunction: String, Sendable, Codable, Hashable, CaseIterable {
    case linear, sRGB, rec709Power24, bt1886, pq, hlg, davinciIntermediate, appleLog, sLog3, arriLogC3, canonLog3
    /// ACEScc (S-2014-003), pure log with a linear-ish toe below 2^-15.
    case acesCC
    /// ACEScct (S-2016-001), log with a linear toe.
    case acesCCT
}

/// CPU Double reference implementations of A.2. Inputs are full-range normalized code values.
package enum Transfer {
    // MARK: DaVinci Intermediate
    package static let diA = 0.0075, diB = 7.0, diC = 0.07329248, diM = 10.44426855
    package static let diLinCut = 0.00262409, diLogCut = 0.02740668

    package static func encodeDI(_ l: Double) -> Double {
        l <= diLinCut ? l * diM : (log2(l + diA) + diB) * diC
    }

    package static func decodeDI(_ v: Double) -> Double {
        v <= diLogCut ? v / diM : pow(2.0, (v / diC) - diB) - diA
    }

    /// DI of linear 0.18 (A.4 pivot identity).
    package static let diMiddleGrey = 0.33604327

    // MARK: PQ
    package static let pqM1 = 2610.0 / 16384.0, pqM2 = 2523.0 / 4096.0 * 128.0
    package static let pqC1 = 3424.0 / 4096.0, pqC2 = 2413.0 / 4096.0 * 32.0, pqC3 = 2392.0 / 4096.0 * 32.0

    package static func decodePQNits(_ n: Double) -> Double {
        let p = pow(max(n, 0), 1 / pqM2)
        let num = max(p - pqC1, 0)
        let den = pqC2 - pqC3 * p
        return 10000.0 * pow(num / max(den, 1e-12), 1 / pqM1)
    }

    package static func encodePQNits(_ nits: Double) -> Double {
        let y = min(max(nits / 10000.0, 0), 1)
        let ym = pow(y, pqM1)
        return pow((pqC1 + pqC2 * ym) / (1.0 + pqC3 * ym), pqM2)
    }

    // MARK: HLG
    package static let hlgA = 0.17883277, hlgB = 0.28466892, hlgC = 0.55991073

    package static func encodeHLGOETF(_ e: Double) -> Double {
        e <= 1.0 / 12.0 ? sqrt(3 * max(e, 0)) : hlgA * log(12 * e - hlgB) + hlgC
    }

    package static func decodeHLGInvOETF(_ v: Double) -> Double {
        if v <= 0.5 { return v < 0 ? -(v * v) / 3.0 : (v * v) / 3.0 }
        return (exp((v - hlgC) / hlgA) + hlgB) / 12.0
    }

    /// G.1 `resolvedHLGGamma`.
    package static func resolvedHLGGamma(peakNits: Double, override: Double?) -> Double {
        if let override { return override }
        return min(max(1.2 + 0.42 * log10(peakNits / 1000.0), 1.0), 1.5)
    }

    /// Forward OOTF: scene-linear E (Rec.2020) → display-linear nits.
    package static func hlgOOTF(_ e: Vec3, peakNits: Double, gamma: Double) -> Vec3 {
        let ys = max((ColorMatrices.rec2020Y * e).sum(), 0)
        let scale = ys > 0 ? peakNits * pow(ys, gamma - 1.0) : 0
        return e * scale
    }

    /// Inverse OOTF: display nits → scene-linear E.
    package static func hlgInverseOOTF(_ d: Vec3, peakNits: Double, gamma: Double) -> Vec3 {
        let yd = max((ColorMatrices.rec2020Y * d).sum(), 0)
        let scale = yd > 0 ? pow(yd / peakNits, (1.0 - gamma) / gamma) : 0
        return scale * (d / peakNits)
    }

    // MARK: SDR
    package static func decodePower24(_ v: Double) -> Double { ScalarMath.signedPow(v, 2.4) }
    package static func encodePower24(_ l: Double) -> Double { ScalarMath.signedPow(l, 1.0 / 2.4) }
    package static func decodeBT1886(_ v: Double) -> Double { pow(max(v, 0), 2.4) }
    package static func encodeBT1886(_ l: Double) -> Double { pow(max(l, 0), 1.0 / 2.4) }

    package static func decodeSRGB(_ v: Double) -> Double {
        if abs(v) <= 0.04045 { return v / 12.92 }
        let m = pow((abs(v) + 0.055) / 1.055, 2.4)
        return v < 0 ? -m : m
    }

    package static func encodeSRGB(_ l: Double) -> Double {
        if abs(l) <= 0.0031308 { return 12.92 * l }
        let m = 1.055 * pow(abs(l), 1.0 / 2.4) - 0.055
        return l < 0 ? -m : m
    }

    // MARK: Apple Log
    package static let alR0 = -0.05641088, alRt = 0.01, alC = 47.28711236
    package static let alBeta = 0.00964052, alGamma = 0.08550479, alDelta = 0.69336945
    package static var alPt: Double { alC * (alRt - alR0) * (alRt - alR0) }

    package static func decodeAppleLog(_ p: Double) -> Double {
        if p < 0 { return alR0 }
        if p < alPt { return sqrt(p / alC) + alR0 }
        return pow(2.0, (p - alDelta) / alGamma) - alBeta
    }

    package static func encodeAppleLog(_ r: Double) -> Double {
        if r < alR0 { return 0 }
        if r < alRt { return alC * (r - alR0) * (r - alR0) }
        return alGamma * log2(r + alBeta) + alDelta
    }

    // MARK: S-Log3
    package static func decodeSLog3(_ v: Double) -> Double {
        if v >= 171.2102946929 / 1023.0 {
            return pow(10.0, (v * 1023.0 - 420.0) / 261.5) * (0.18 + 0.01) - 0.01
        }
        return (v * 1023.0 - 95.0) * 0.01125000 / (171.2102946929 - 95.0)
    }

    package static func encodeSLog3(_ l: Double) -> Double {
        if l >= 0.01125000 { return (420.0 + log10((l + 0.01) / (0.18 + 0.01)) * 261.5) / 1023.0 }
        return (l * (171.2102946929 - 95.0) / 0.01125000 + 95.0) / 1023.0
    }

    // MARK: ARRI LogC3 EI800
    package static let lcCut = 0.010591, lcA = 5.555556, lcB = 0.052272, lcC = 0.247190
    package static let lcD = 0.385537, lcE = 5.367655, lcF = 0.092809
    package static var lcECutF: Double { lcE * lcCut + lcF }

    package static func decodeLogC3(_ v: Double) -> Double {
        v > lcECutF ? (pow(10.0, (v - lcD) / lcC) - lcB) / lcA : (v - lcF) / lcE
    }

    package static func encodeLogC3(_ l: Double) -> Double {
        l > lcCut ? lcC * log10(lcA * l + lcB) + lcD : lcE * l + lcF
    }

    // MARK: Canon Log 3 (IRE equations wrapped to 10-bit normalized code values)
    package static func decodeCLog3IRE(_ v: Double) -> Double {
        if v < 0.097465473 { return -(pow(10.0, (0.12783901 - v) / 0.36726845) - 1.0) / 14.98325 }
        if v <= 0.15277891 { return (v - 0.12512219) / 1.9754798 }
        return (pow(10.0, (v - 0.12240537) / 0.36726845) - 1.0) / 14.98325
    }

    package static func encodeCLog3IRE(_ l: Double) -> Double {
        if l < -0.014 { return -0.36726845 * log10(1.0 - 14.98325 * l) + 0.12783901 }
        if l <= 0.014 { return 1.9754798 * l + 0.12512219 }
        return 0.36726845 * log10(14.98325 * l + 1.0) + 0.12240537
    }

    package static func encodeCanonLog3(_ l: Double) -> Double {
        let ire = encodeCLog3IRE(l / 0.9)
        return (ire * 876.0 + 64.0) / 1023.0
    }

    package static func decodeCanonLog3(_ v: Double) -> Double {
        let ire = (v * 1023.0 - 64.0) / 876.0
        return 0.9 * decodeCLog3IRE(ire)
    }

    // MARK: ACEScc / ACEScct

    package static func encodeACEScc(_ l: Double) -> Double {
        if l <= 0 { return (log2(0x1p-16) + 9.72) / 17.52 }
        if l < 0x1p-15 { return (log2(0x1p-16 + l * 0.5) + 9.72) / 17.52 }
        return (log2(l) + 9.72) / 17.52
    }

    package static func decodeACEScc(_ v: Double) -> Double {
        if v < (9.72 - 15) / 17.52 { return (pow(2, v * 17.52 - 9.72) - 0x1p-16) * 2 }
        if v < (log2(65504) + 9.72) / 17.52 { return pow(2, v * 17.52 - 9.72) }
        return 65504
    }

    package static let cctXBreak = 0.0078125, cctYBreak = 0.155251141552511
    package static let cctA = 10.5402377416545, cctB = 0.0729055341958355

    package static func encodeACEScct(_ l: Double) -> Double {
        l <= cctXBreak ? cctA * l + cctB : (log2(l) + 9.72) / 17.52
    }

    package static func decodeACEScct(_ v: Double) -> Double {
        v <= cctYBreak ? (v - cctB) / cctA : pow(2, v * 17.52 - 9.72)
    }

    // MARK: Range conversion (limited ↔ full)

    /// Video-range normalized code value → full-range normalized value for an integer bit depth.
    package static func videoToFull(_ v: Double, bitDepth: Int) -> Double {
        let (lo, hi) = videoRangeBounds(bitDepth: bitDepth)
        return (v - lo) / (hi - lo)
    }

    package static func fullToVideo(_ v: Double, bitDepth: Int) -> Double {
        let (lo, hi) = videoRangeBounds(bitDepth: bitDepth)
        return lo + v * (hi - lo)
    }

    /// Normalized `[black, white]` of video range at a bit depth (luma/RGB levels, e.g. 64/940 for 10-bit).
    package static func videoRangeBounds(bitDepth: Int) -> (Double, Double) {
        let scale = Double(1 << (bitDepth - 8))
        let maxCode = Double((1 << bitDepth) - 1)
        return (16 * scale / maxCode, 235 * scale / maxCode)
    }

    // MARK: Dispatch for per-channel (non-HDR-display) transfers

    /// Per-channel decode for scene-referred and SDR transfers. PQ/HLG need profile context and are handled in `InputTransform`.
    package static func decode(_ tf: TransferFunction, _ v: Double) -> Double {
        switch tf {
        case .linear: return v
        case .sRGB: return decodeSRGB(v)
        case .rec709Power24: return decodePower24(v)
        case .bt1886: return decodeBT1886(v)
        case .davinciIntermediate: return decodeDI(v)
        case .appleLog: return decodeAppleLog(v)
        case .sLog3: return decodeSLog3(v)
        case .arriLogC3: return decodeLogC3(v)
        case .canonLog3: return decodeCanonLog3(v)
        case .pq: return decodePQNits(v)
        case .hlg: return decodeHLGInvOETF(v)
        case .acesCC: return decodeACEScc(v)
        case .acesCCT: return decodeACEScct(v)
        }
    }

    package static func encode(_ tf: TransferFunction, _ l: Double) -> Double {
        switch tf {
        case .linear: return l
        case .sRGB: return encodeSRGB(l)
        case .rec709Power24: return encodePower24(l)
        case .bt1886: return encodeBT1886(l)
        case .davinciIntermediate: return encodeDI(l)
        case .appleLog: return encodeAppleLog(l)
        case .sLog3: return encodeSLog3(l)
        case .arriLogC3: return encodeLogC3(l)
        case .canonLog3: return encodeCanonLog3(l)
        case .pq: return encodePQNits(l)
        case .hlg: return encodeHLGOETF(l)
        case .acesCC: return encodeACEScc(l)
        case .acesCCT: return encodeACEScct(l)
        }
    }
}
