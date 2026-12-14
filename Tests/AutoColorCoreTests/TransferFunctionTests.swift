@testable import AutoColorCore
import Foundation
import Testing

/// A.2 transfer functions against the G.10 embedded anchors.
@Suite("A.2 Transfer functions")
struct TransferFunctionTests {
    @Test("DI anchors and breakpoints")
    func diAnchors() {
        #expect(abs(Transfer.encodeDI(0.18) - 0.336043) < 1e-5)
        #expect(abs(Transfer.encodeDI(1.0) - 0.513837) < 1e-5)
        #expect(abs(Transfer.encodeDI(Transfer.diLinCut) - Transfer.diLogCut) < 1e-6)
        for l in [-0.5, -0.001, 0, 0.001, 0.00262409, 0.18, 1, 10, 100] {
            #expect(abs(Transfer.decodeDI(Transfer.encodeDI(l)) - l) < 1e-9 * max(1, abs(l)))
        }
        #expect(Transfer.encodeDI(-0.01) < 0) // negative values preserved linearly
    }

    @Test("PQ anchors", arguments: [(100.0, 0.508078), (203.0, 0.580689), (1000.0, 0.751827), (10000.0, 1.0)])
    func pqAnchors(nits: Double, code: Double) {
        #expect(abs(Transfer.encodePQNits(nits) - code) < 1e-5)
        #expect(abs(Transfer.decodePQNits(code) - nits) / nits < 1e-4)
    }

    @Test("PQ clamps")
    func pqClamp() {
        #expect(Transfer.encodePQNits(-5) == Transfer.encodePQNits(0))
        #expect(Transfer.decodePQNits(-0.1) == 0)
    }

    @Test("HLG at 1000 nits, gamma 1.2", arguments: [(0.5, 50.697), (0.75, 203.152), (1.0, 1000.0)])
    func hlg1000(signal: Double, nits: Double) {
        let g = Transfer.resolvedHLGGamma(peakNits: 1000, override: nil)
        #expect(abs(g - 1.2) < 1e-12)
        let e = Transfer.decodeHLGInvOETF(signal)
        let d = Transfer.hlgOOTF(SIMD3(repeating: e), peakNits: 1000, gamma: g)
        #expect(abs(d.x - nits) < 1e-3)
        let back = Transfer.hlgInverseOOTF(d, peakNits: 1000, gamma: g)
        #expect(abs(Transfer.encodeHLGOETF(back.x) - signal) < 1e-9)
    }

    /// G.10 lists γ = 1.452906 at 4000 nits, but G.1's own formula gives 1.2 + 0.42·log10(4) = 1.4528652.
    /// The formula is normative (G.1); the anchor discrepancy is recorded in Docs/spec-defects.md (SD-1).
    /// Nits anchors were derived with the inconsistent γ, so they are checked to 0.1% instead of 1e-3 nits.
    @Test("HLG at 4000 nits", arguments: [(0.5, 108.182), (0.75, 580.798), (1.0, 4000.0)])
    func hlg4000(signal: Double, nits: Double) {
        let g = Transfer.resolvedHLGGamma(peakNits: 4000, override: nil)
        #expect(abs(g - (1.2 + 0.42 * log10(4.0))) < 1e-12)
        // SD-1: the G.10 γ anchor (1.452906) is a typo relative to G.1/BT.2100; the corrected anchor is asserted.
        #expect(abs(g - 1.4528652) < 1e-6)
        let d = Transfer.hlgOOTF(SIMD3(repeating: Transfer.decodeHLGInvOETF(signal)), peakNits: 4000, gamma: g)
        #expect(abs(d.x - nits) / nits < 1e-3)
    }

    @Test("HLG gamma override and negatives")
    func hlgMisc() {
        #expect(Transfer.resolvedHLGGamma(peakNits: 1000, override: 1.3) == 1.3)
        #expect(Transfer.decodeHLGInvOETF(-0.3) < 0)
        #expect(Transfer.hlgOOTF(.zero, peakNits: 1000, gamma: 1.2) == .zero)
        #expect(Transfer.hlgInverseOOTF(.zero, peakNits: 1000, gamma: 1.2) == .zero)
    }

    @Test("Camera log anchors")
    func cameraLogs() {
        #expect(abs(Transfer.encodeSLog3(0.18) - 420.0 / 1023.0) < 1e-5)
        #expect(abs(Transfer.encodeLogC3(0.18) - 0.391007) < 1e-5)
        #expect(abs(Transfer.encodeAppleLog(0.18) - 0.488272) < 1e-5)
        #expect(abs(Transfer.encodeCanonLog3(0.18) - 0.356607) < 1e-5)
        #expect(abs(Transfer.encodeCLog3IRE(0.18 / 0.9) - 0.343389) < 1e-5)
        #expect(abs(Transfer.alPt - 0.20855532) < 1e-7)
        for tf in [TransferFunction.sLog3, .arriLogC3, .appleLog, .canonLog3, .davinciIntermediate, .sRGB, .rec709Power24, .linear] {
            for l in [0.0, 0.005, 0.02, 0.18, 0.9, 4.0] {
                let rt = Transfer.decode(tf, Transfer.encode(tf, l))
                #expect(abs(rt - l) < 1e-6 * max(1, l), "\(tf) round trip at \(l)")
            }
        }
        #expect(Transfer.decodeAppleLog(-0.1) == Transfer.alR0)
        #expect(Transfer.encodeAppleLog(-1) == 0)
        #expect(abs(Transfer.decodeCanonLog3(Transfer.encodeCanonLog3(-0.05)) + 0.05) < 1e-6)
    }

    @Test("SDR transfers preserve negatives and BT.1886 clamps")
    func sdr() {
        #expect(Transfer.decodeSRGB(-0.5) < 0)
        #expect(abs(Transfer.decodeSRGB(Transfer.encodeSRGB(-0.2)) + 0.2) < 1e-9)
        #expect(Transfer.decodeSRGB(0.02) == 0.02 / 12.92)
        #expect(Transfer.decodePower24(-0.5) < 0)
        #expect(Transfer.decodeBT1886(-0.5) == 0)
        #expect(abs(Transfer.decode(.bt1886, Transfer.encode(.bt1886, 0.3)) - 0.3) < 1e-12)
        #expect(abs(Transfer.decode(.pq, Transfer.encode(.pq, 203)) - 203) < 1e-6)
        #expect(abs(Transfer.decode(.hlg, Transfer.encode(.hlg, 0.2)) - 0.2) < 1e-9)
    }
}
