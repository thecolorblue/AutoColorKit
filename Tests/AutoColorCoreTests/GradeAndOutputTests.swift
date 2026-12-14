@testable import AutoColorCore
import Foundation
import simd
import Testing

@Suite("A.4 grade and A.6 output")
struct GradeAndOutputTests {
    let sdr = try! OutputTransform(OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 100, toneMappingMode: .filmicRolloff))
    let hdr = try! OutputTransform(OutputConfiguration(profile: .rec2020HLG, referenceWhiteNits: 203, peakNits: 1000, toneMappingMode: .filmicRolloff))

    @Test("Identity grade is a DI no-op")
    func identityGrade() {
        let g = PrimaryGrade(.identity)
        for v in [SIMD3<Double>(0.18, 0.18, 0.18), SIMD3(0.5, 0.2, 0.05), SIMD3(-0.01, 0.3, 2.0)] {
            #expect(simd_length(g.applyToDI(v) - PrimaryGrade.encodeDI(v)) < 1e-6)
        }
    }

    @Test("Exposure, contrast, saturation semantics")
    func operations() {
        var p = GradeParameters.identity
        p.exposure = 1
        let lin = PrimaryGrade.decodeDI(PrimaryGrade(p).applyToDI(SIMD3(repeating: 0.18)))
        #expect(abs(lin.x - 0.36) < 1e-6)
        p = .identity
        p.contrast = 1.5
        let pivot = PrimaryGrade(p).applyToDI(SIMD3(repeating: 0.18))
        #expect(abs(pivot.x - Transfer.diMiddleGrey) < 1e-6, "pivot fixed under contrast")
        p = .identity
        p.saturation = 0
        let grey = PrimaryGrade(p).applyToDI(SIMD3(0.5, 0.1, 0.05))
        #expect(abs(grey.x - grey.y) < 1e-9 && abs(grey.y - grey.z) < 1e-9)
        p = .identity
        p.shadows = 1
        #expect(PrimaryGrade(p).applyToDI(SIMD3(repeating: 0.01)).x > PrimaryGrade(.identity).applyToDI(SIMD3(repeating: 0.01)).x)
        p = .identity
        p.gammaMaster = 0.2
        p.liftRGB = SIMD3(0.05, 0, 0)
        p.gainRGB = SIMD3(1, 1.1, 1)
        let lgg = PrimaryGrade(p).applyToDI(SIMD3(repeating: 0.18))
        #expect(lgg.x.isFinite && lgg.y > lgg.z)
        p.colorMatrix = [0, 1, 0, 1, 0, 0, 0, 0, 1]
        #expect(PrimaryGrade(p).linearMatrix.determinant < 0)
    }

    @Test("Parameters clamp and interpolate")
    func parameters() throws {
        var p = GradeParameters.identity
        p.exposure = 9
        p.saturation = -1
        p.liftRGB = SIMD3(1, -1, 0)
        let c = p.clamped()
        #expect(c.exposure == 4 && c.saturation == 0 && c.liftRGB == SIMD3(0.25, -0.25, 0))
        var q = GradeParameters.identity
        q.exposure = 2
        let m = GradeParameters.identity.interpolated(to: q, t: 0.25)
        #expect(m.exposure == 0.5)
        #expect(GradeParameters.identity.interpolated(to: q, t: 5).exposure == 2)
        var bad = GradeParameters.identity
        bad.colorMatrix = [1]
        #expect(throws: AutoColorError.self) { try bad.validate() }
        let data = try JSONEncoder().encode(q)
        #expect(try JSONDecoder().decode(GradeParameters.self, from: data) == q)
        for k in OptimizationCoordinate.allCases {
            let set = k.set(.identity, 0.1)
            #expect(abs(k.get(set) - 0.1) < 1e-6)
            #expect(k.bounds.contains(k.get(.identity)))
        }
    }

    @Test("SDR filmic normative vectors")
    func sdrVectors() {
        let w = sdr.render(SIMD3(repeating: 1.0))
        #expect(abs(w.linear.x - 0.8) < 1e-6)
        let g = sdr.render(SIMD3(repeating: 0.18))
        #expect(abs(g.linear.x - 0.18) < 1e-6)
        let hot = sdr.render(SIMD3(repeating: 1000))
        #expect(hot.linear.x < 1 && hot.linear.x > 0.99 && !hot.clipped)
        #expect(abs(sdr.render(SIMD3(repeating: 0.18)).encoded.x - pow(0.18, 1 / 2.4)) < 1e-6)
        // Monotone neutral axis.
        var last = -1.0
        for i in 0..<200 {
            let y = sdr.render(SIMD3(repeating: Double(i) * 0.05)).linear.x
            #expect(y >= last)
            last = y
        }
    }

    @Test("HDR preserves reference white and gamut-compresses negatives")
    func hdrAndGamut() {
        #expect(abs(hdr.render(SIMD3(repeating: 1)).linear.x - 1) < 1e-6)
        let neg = sdr.mapToOutputLinear(SIMD3(0.9, -0.2, 0.1))
        #expect(neg.x.isFinite)
        let r = sdr.render(SIMD3(0.0, 1.2, -0.4))
        #expect(min(r.linear.x, r.linear.y, r.linear.z) >= 0)
        let hlgWhite = hdr.render(SIMD3(repeating: 1)).encoded
        #expect(abs(hlgWhite.x - 0.75) < 2e-3)
        let pq = try! OutputTransform(OutputConfiguration(profile: .rec2020PQ, referenceWhiteNits: 203, peakNits: 1000, toneMappingMode: .filmicRolloff))
        #expect(abs(pq.render(SIMD3(repeating: 1)).encoded.x - 0.580689) < 1e-4)
    }

    @Test("Bypass counts encoding clamp as clipping")
    func bypass() throws {
        let b = try OutputTransform(.recommended(input: .rec709SDR, output: .rec709SDR))
        #expect(b.config.toneMappingMode == .bypass)
        #expect(b.render(SIMD3(repeating: 1.2)).clipped)
        #expect(!b.render(SIMD3(repeating: 0.5)).clipped)
        #expect(OutputConfiguration.recommended(input: .rec2020HLG, output: .rec709SDR).toneMappingMode == .hdrToSDR)
        #expect(OutputConfiguration.recommended(input: .rec2020PQ, output: .rec709SDR).toneMappingMode == .hdrToSDR)
        #expect(OutputConfiguration.recommended(input: .rec2020HLG, output: .rec2020HLG).toneMappingMode == .filmicRolloff)
        #expect(OutputConfiguration.recommended(input: .rec709SDR, output: .rec2020HLG).peakNits == 1000)
    }

    @Test("HDR→SDR mode matches Apple's measured HLG→SDR rendering and keeps highlight detail")
    func hdrToSDR() throws {
        let t = try OutputTransform(.recommended(input: .rec2020HLG, output: .rec709SDR))
        func code(_ y: Double) -> Double { t.render(SIMD3(repeating: y)).encoded.x }
        // Per-bin median luma code of AVAssetImageGenerator's SDR render of an iPhone HLG clip (IMG_0909, ~1M
        // near-neutral pixels over five frames), keyed by scene luminance relative to reference white.
        for (y, target) in [(0.0096, 0.098), (0.068, 0.211), (0.229, 0.336), (1.0, 0.577), (2.181, 0.756), (4.362, 0.949)] {
            #expect(abs(code(y) - target) < 0.015, "y=\(y): \(code(y)) vs \(target)")
        }
        // Reference white is not capped near half code, and the 1000-nit peak reaches near-white.
        #expect(code(1.0) > 0.56 && code(4.93) > 0.94)
        // The luminance mapping has an exact inverse (used by the exposure solver).
        for y in [0.001, 0.005, 0.05, 0.3, 1.0, 3.0, 8.0] {
            let back = OutputTransform.hdrToSDRLuminanceInverse(OutputTransform.hdrToSDRLuminance(y))
            #expect(abs(back - y) / y < 1e-9, "y=\(y) → \(back)")
        }
        #expect(code(0) == 0)
        // Monotonic, no hard clip below 2× the HLG 1000-nit peak.
        var prev = -1.0
        for i in 0...400 {
            let c = code(Double(i) * 0.025)
            #expect(c > prev)
            prev = c
        }
        #expect(!t.render(SIMD3(repeating: 9.0)).clipped)
        // Finite slope at black: no noise amplification from a pure power law.
        #expect(code(1e-4) < 0.03)
        // Only valid for SDR delivery.
        let bad = OutputConfiguration(profile: .rec2020HLG, referenceWhiteNits: 203, peakNits: 1000, toneMappingMode: .hdrToSDR)
        #expect(throws: AutoColorError.self) { try bad.validate() }
    }

    @Test("Full CPU render pipeline with look and residual")
    func cpuPipeline() throws {
        let look = try CinematicLook.tealOrange.makeLUT(size: 17)
        let residual = try LUT3D.generate(size: 17) { $0 }
        let pipe = CPURenderPipeline(parameters: .identity, output: sdr, userLook: look, residualLeft: residual,
                                     residualRight: residual, residualMix: 0.5)
        let out = pipe.render(SIMD3(0.18, 0.18, 0.18))
        #expect(out.encoded.x.isFinite)
        let plain = CPURenderPipeline(parameters: .identity, output: sdr)
        #expect(simd_length(plain.gradedLinear(SIMD3(0.3, 0.2, 0.1)) - SIMD3(0.3, 0.2, 0.1)) < 1e-6)
    }
}
