import AutoColorCore
import Foundation
import simd

/// Measurements of one candidate grade on a keyframe (G.5).
package struct CandidateMeasurement: Sendable {
    /// G.5 proxy order statistic of graded `Y_DI` (all proxy pixels).
    package var p50DI: Double
    /// Mean scene Oklab (a, b) of the graded image over the source midtone mask.
    package var sceneAB: SIMD2<Double>
    /// Mean output DI luminance over the midtone mask (intent validation).
    package var renderedMeanDI: Double
    /// Mean display Oklab (a, b) over the midtone mask (intent validation).
    package var displayAB: SIMD2<Double>
    /// Weighted RGB-sample clip fraction through the full pipeline.
    package var clipFraction: Double
    /// Predicted `gain_shadow_DI` (weighted RMS gradient norm ratio).
    package var noiseGain: Double
    /// Mean of `hueErr²/17² + chromaErr²/0.06²` over skin-mask pixels (before confidence), 0 when no mask.
    package var skinError: Double
    /// `mean(||Oklab(graded) − x_target||²) / 0.05²` on the reference-fitting samples, 0 without a reference.
    package var referenceError: Double
}

/// The 512 G.6 reference samples of one keyframe and their Monge–Kantorovich targets (scene Oklab).
package struct ReferenceTargets: Sendable {
    package var indices: [Int]
    package var targets: [SIMD3<Double>]

    package init(indices: [Int], targets: [SIMD3<Double>]) {
        self.indices = indices
        self.targets = targets
    }

    /// Builds targets for a keyframe from its source proxy and an MK transfer.
    package static func make(proxy: [SIMD3<Float>], transfer: MongeKantorovichTransfer, count: Int = ReferenceMatcher.sampleCount) -> ReferenceTargets {
        let idx = StratifiedSampler.indices(count: count, pixelCount: proxy.count)
        return ReferenceTargets(indices: idx, targets: idx.map { transfer.apply(Oklab.fromDWG(SIMD3<Double>(proxy[$0]))) })
    }
}

/// Per-keyframe solver context (G.5): every proxy pixel, the fixed source masks, the weighted RGB samples, and the
/// identity reference measurements. All decisions use CPU Double through `CPURenderPipeline` (H.4), including the
/// user look and residual LUT when present. Evaluation is chunk-parallel with fixed-order reductions (deterministic).
package struct KeyframeEvaluator: Sendable {
    package static let chunkCount = 16

    package let stats: KeyframeStatistics
    package let output: OutputTransform
    package let userLook: LoadedLUT?
    package let residual: LUT3D?
    package let reference: ReferenceTargets?
    /// All proxy pixels (linear DWG), row-major.
    package let samples: [SIMD3<Double>]
    /// Per-pixel flags: bit 0 midtone, bit 1 skin.
    private let flags: [UInt8]
    private let midCount: Int
    private let skinCount: Int
    package let weighted: [RGBSample]
    package let shadowSamples: [(rgb: SIMD3<Double>, weight: Double)]
    private let outToXYZ: Mat3
    private var identityNoiseNorm: Double = 1
    /// Identity primaries with no user look or residual (G.5 `clipFrac_src`, intent and noise reference).
    package private(set) var identity: CandidateMeasurement!
    /// Identity primaries with the user look but no residual (intent reference when a creative look is attached).
    package private(set) var identityWithLooks: CandidateMeasurement!

    /// Which looks a measurement includes.
    package enum Looks: Sendable { case none, userOnly, all }

    package init(stats: KeyframeStatistics, proxy: [SIMD3<Float>], output: OutputTransform, userLook: LoadedLUT? = nil,
                 residual: LUT3D? = nil, reference: ReferenceTargets? = nil) {
        self.stats = stats
        self.output = output
        self.userLook = userLook?.descriptor.placement == .postPrimaryLook ? userLook : nil
        self.residual = residual
        self.reference = reference
        samples = proxy.map { SIMD3<Double>($0) }
        // Source-defined midtone mask: Y_DI ∈ [0.15, 0.85] and identity output not clipped; empty → all pixels.
        var mid = samples.map { p -> Bool in
            let y = PrimaryGrade.lumaDI(p)
            return y >= 0.15 && y <= 0.85 && !output.render(p).clipped
        }
        if !mid.contains(true) { mid = Array(repeating: true, count: mid.count) }
        let skin = stats.skinMaskConfidence > 0 && stats.skinMask.count == samples.count ? stats.skinMask.map { $0 != 0 } : Array(repeating: false, count: samples.count)
        flags = zip(mid, skin).map { (($0 ? 1 : 0) | ($1 ? 2 : 0)) }
        midCount = mid.filter { $0 }.count
        skinCount = skin.filter { $0 }.count
        weighted = stats.rgbSamples
        shadowSamples = stats.rgbSamples.compactMap { s in
            let v = SIMD3<Double>(s.linearDWG)
            return PrimaryGrade.lumaDI(v) < 0.25 ? (v, s.weight) : nil
        }
        outToXYZ = ColorMatrices.rgbToXYZ(output.config.profile.primaries)
        let identityPipe = CPURenderPipeline(parameters: .identity, output: output)
        identityNoiseNorm = max(gradientNorm(identityPipe), 1e-6)
        identity = measure(.identity, looks: .none)
        identityWithLooks = self.userLook == nil ? identity : measure(.identity, looks: .userOnly)
    }

    /// `noiseGainCap = clamp(0.035 / max(sigma_shadows, 0.002), 1.1, 4.0)` (E.2).
    package var noiseGainCap: Double {
        min(max(0.035 / max(Double(stats.noise.shadowSigma), 0.002), 1.1), 4.0)
    }

    private func pipeline(_ p: GradeParameters, looks: Looks) -> CPURenderPipeline {
        switch looks {
        case .none: return CPURenderPipeline(parameters: p, output: output)
        case .userOnly: return CPURenderPipeline(parameters: p, output: output, userLook: userLook)
        case .all: return CPURenderPipeline(parameters: p, output: output, userLook: userLook, residualLeft: residual, residualRight: residual)
        }
    }

    private func outputLumaDI(_ pipe: CPURenderPipeline, _ rgb: SIMD3<Double>) -> Double {
        PrimaryGrade.lumaDI(output.outputLinearToDWG(pipe.render(rgb).linear))
    }

    /// Weighted RMS central-difference gradient norm of output DI luminance over shadow samples (G.5 Noise).
    private func gradientNorm(_ pipe: CPURenderPipeline) -> Double {
        guard !shadowSamples.isEmpty else { return 0 }
        let eps = 1e-4
        var acc = 0.0, wsum = 0.0
        for s in shadowSamples {
            let v = PrimaryGrade.encodeDI(s.rgb)
            var g2 = 0.0
            for c in 0..<3 {
                var vp = v, vm = v
                vp[c] += eps
                vm[c] -= eps
                let d = (outputLumaDI(pipe, PrimaryGrade.decodeDI(vp)) - outputLumaDI(pipe, PrimaryGrade.decodeDI(vm))) / (2 * eps)
                g2 += d * d
            }
            acc += s.weight * g2
            wsum += s.weight
        }
        return wsum > 0 ? (acc / wsum).squareRoot() : 0
    }

    /// Skin error of one display Oklab value (G.5 Skin): hue outside [28°, 62°], chroma outside [0.03, 0.16].
    package static func skinError(_ lab: SIMD3<Double>) -> Double {
        let chroma = (lab.y * lab.y + lab.z * lab.z).squareRoot()
        var hueErr = 0.0
        if chroma > 0 {
            let h = (atan2(lab.z, lab.y) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
            func dist(_ a: Double, _ b: Double) -> Double { let d = abs(a - b).truncatingRemainder(dividingBy: 360); return min(d, 360 - d) }
            if !(h >= 28 && h <= 62) { hueErr = min(dist(h, 28), dist(h, 62)) }
        }
        let chromaErr = chroma < 0.03 ? 0.03 - chroma : (chroma > 0.16 ? chroma - 0.16 : 0)
        return hueErr * hueErr / (17 * 17) + chromaErr * chromaErr / (0.06 * 0.06)
    }

    private struct Partial {
        var lumas: [Double] = []
        var sceneAB = SIMD2<Double>.zero
        var dispAB = SIMD2<Double>.zero
        var renderedDI = 0.0
        var skin = 0.0
    }

    package func measure(_ p: GradeParameters) -> CandidateMeasurement { measure(p, looks: .all) }

    package func measure(_ p: GradeParameters, looks: Looks) -> CandidateMeasurement {
        let pipe = pipeline(p, looks: looks)
        let n = samples.count
        let chunks = Self.chunkCount
        var partials = [Partial](repeating: Partial(), count: chunks)
        let samples = samples, flags = flags, output = output, outToXYZ = outToXYZ
        partials.withUnsafeMutableBufferPointer { buf in
            let out = DisjointWritePointer(buf.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: chunks) { k in
                var part = Partial()
                let lo = k * n / chunks, hi = (k + 1) * n / chunks
                part.lumas.reserveCapacity(hi - lo)
                for i in lo..<hi {
                    let lin = pipe.gradedLinear(samples[i])
                    part.lumas.append(PrimaryGrade.lumaDI(lin))
                    let f = flags[i]
                    guard f != 0 else { continue }
                    let r = output.render(lin)
                    let dlab = Oklab.fromXYZ(outToXYZ * r.linear)
                    if f & 1 != 0 {
                        let lab = Oklab.fromDWG(lin)
                        part.sceneAB += SIMD2(lab.y, lab.z)
                        part.renderedDI += PrimaryGrade.lumaDI(output.outputLinearToDWG(r.linear))
                        part.dispAB += SIMD2(dlab.y, dlab.z)
                    }
                    if f & 2 != 0 { part.skin += Self.skinError(dlab) }
                }
                (out.base + k).initialize(to: part)
            }
        }
        var lumas = [Double]()
        lumas.reserveCapacity(n)
        var sum = Partial()
        for part in partials {
            lumas += part.lumas
            sum.sceneAB += part.sceneAB
            sum.dispAB += part.dispAB
            sum.renderedDI += part.renderedDI
            sum.skin += part.skin
        }
        lumas.sort()
        let k = Double(max(midCount, 1))
        var clipW = 0.0, totalW = 0.0
        for w in weighted {
            totalW += w.weight
            if pipe.render(SIMD3<Double>(w.linearDWG)).clipped { clipW += w.weight }
        }
        let gain = shadowSamples.isEmpty ? 1 : gradientNorm(pipe) / identityNoiseNorm
        var refErr = 0.0
        if let reference, looks == .all, !reference.indices.isEmpty {
            for (i, t) in zip(reference.indices, reference.targets) {
                refErr += simd_length_squared(Oklab.fromDWG(pipe.gradedLinear(samples[i])) - t)
            }
            refErr = refErr / Double(reference.indices.count) / (0.05 * 0.05)
        }
        return CandidateMeasurement(p50DI: ScalarMath.orderStatistic(sorted: lumas, q: 0.5) ?? 0, sceneAB: sum.sceneAB / k,
                                    renderedMeanDI: sum.renderedDI / k, displayAB: sum.dispAB / k,
                                    clipFraction: totalW > 0 ? clipW / totalW : 0, noiseGain: gain,
                                    skinError: skinCount > 0 ? sum.skin / Double(skinCount) : 0, referenceError: refErr)
    }

    /// E.2 intent-preservation limits by confidence tier.
    package static func intentLimits(_ conf: Double) -> (luma: Double, chroma: Double) {
        if conf < 0.35 { return (0.06, 0.015) }
        if conf < 0.70 { return (0.14, 0.035) }
        return (0.28, 0.070)
    }

    /// Intent check against identity primaries under the same output transform. When a user look is present the
    /// identity comparison carries the same look, so the caller's creative choice is not counted as automatic drift.
    package func intentOK(_ m: CandidateMeasurement, cExp: Double, cWB: Double) -> Bool {
        let ref = identityWithLooks!
        let dl = abs(m.renderedMeanDI - ref.renderedMeanDI)
        let dc = simd_length(m.displayAB - ref.displayAB)
        return dl <= Self.intentLimits(cExp).luma + 1e-9 && dc <= Self.intentLimits(cWB).chroma + 1e-9
    }

    /// A copy evaluating with a residual LUT (validation after synthesis).
    package func with(residual r: LUT3D?) -> KeyframeEvaluator {
        KeyframeEvaluator(stats: stats, proxy: samples.map(\.float), output: output, userLook: userLook, residual: r, reference: reference)
    }
}
