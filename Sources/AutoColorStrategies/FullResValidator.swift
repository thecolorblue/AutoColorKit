import AutoColorAnalysis
import AutoColorCore
import Foundation
import simd

/// A decoded full-resolution frame in linear DWG (identity input interpretation).
package struct FullResFrame: Sendable {
    package var pixels: [SIMD4<Float>]
    package var width: Int
    package var height: Int

    package init(pixels: [SIMD4<Float>], width: Int, height: Int) {
        self.pixels = pixels
        self.width = width
        self.height = height
    }
}

/// Exact measurements of one validation sample.
package struct FullResMetrics: Sendable, Equatable {
    package var timeSeconds: Double
    package var clipSource: Double
    package var clipGraded: Double
    package var noiseGain: Double
    package var noiseGainCap: Double
    package var deltaLuma: Double
    package var deltaChroma: Double
    package var lumaLimit: Double
    package var chromaLimit: Double

    package var passes: Bool {
        clipGraded <= clipSource + 0.01 && noiseGain <= noiseGainCap * 1.15 + 1e-9 && deltaLuma <= lumaLimit + 1e-9 && deltaChroma <= chromaLimit + 1e-9
    }
}

/// G.8 / H.2 validation-only full-resolution check used by export and playback preparation. It re-decodes every
/// evidence keyframe plus baked-transition endpoints and midpoints, measures exact clipping (all pixels), the D.3
/// Laplacian-MAD noise ratio over the source's fixed masks, intent drift with the frozen evidence confidences, and the
/// within-shot exposure slope. It never changes grades: failures throw `.validationFailed`.
package struct FullResValidator: Sendable {
    package let timeline: GradeTimeline
    package let output: OutputTransform
    package let userLook: LoadedLUT?
    package let residuals: [UUID: LUT3D]

    package init(timeline: GradeTimeline, output: OutputTransform, userLook: LoadedLUT?, residuals: [UUID: LUT3D]) {
        self.timeline = timeline
        self.output = output
        self.userLook = userLook?.descriptor.placement == .postPrimaryLook ? userLook : nil
        self.residuals = residuals
    }

    /// Validation samples: every evidence keyframe, then dissolve start/mid/end (confidences interpolated).
    package func samples() throws -> [(time: Double, cExp: Double, cWB: Double)] {
        let ev = timeline.provenance.evidence
        guard ev.count == timeline.keyframes.count,
              timeline.keyframes.allSatisfy({ k in ev.contains { $0.shotID == k.shotID && abs($0.timeSeconds - k.timeSeconds) < 1e-9 } }) else {
            throw AutoColorError.invalidConfiguration("timeline evidence does not cover every keyframe (H.2); re-run analysis")
        }
        var out = ev.map { ($0.timeSeconds, $0.exposureConfidence, $0.whiteBalanceConfidence) }
        for b in timeline.shotBoundaries where b.kind == .dissolve {
            let a = ev.filter { $0.shotID == b.outgoingShotID }.last, c = ev.filter { $0.shotID == b.incomingShotID }.first
            guard let a, let c else { continue }
            for u in [0.0, 0.5, 1.0] {
                let t = b.startSeconds + u * (b.endSeconds - b.startSeconds)
                out.append((min(t, timeline.durationSeconds), a.exposureConfidence + u * (c.exposureConfidence - a.exposureConfidence),
                            a.whiteBalanceConfidence + u * (c.whiteBalanceConfidence - a.whiteBalanceConfidence)))
            }
        }
        return out
    }

    /// Measures every validation sample (no throwing on failure). Used by the analysis-time G.8 fallback.
    package func measureAll(frame: (Double) async throws -> FullResFrame) async throws -> [(shotID: Int, metrics: FullResMetrics)] {
        var out = [(Int, FullResMetrics)]()
        for s in try samples() {
            try Task.checkCancellation()
            let m = try measure(try await frame(s.time), time: s.time, cExp: s.cExp, cWB: s.cWB)
            out.append((try timeline.renderState(at: s.time).shotID, m))
        }
        return out
    }

    /// Shots whose keyframes violate the 0.6 EV/s exposure slope.
    package func slopeFailures() -> Set<Int> {
        var bad = Set<Int>()
        for shot in timeline.shots {
            let k = timeline.keyframes.filter { $0.shotID == shot.id }.sorted { $0.timeSeconds < $1.timeSeconds }
            for (a, b) in zip(k, k.dropFirst()) where abs(Double(b.parameters.exposure - a.parameters.exposure)) / max(b.timeSeconds - a.timeSeconds, 1e-6) > 0.6 {
                bad.insert(shot.id)
            }
        }
        return bad
    }

    /// Runs validation. `frame(t)` returns the full-resolution source frame nearest to timeline time `t`.
    package func validate(frame: (Double) async throws -> FullResFrame) async throws -> [Diagnostic] {
        try timeline.validate()
        try exposureSlope()
        var failures = [String]()
        let list = try samples()
        for (_, m) in try await measureAll(frame: frame) {
            if !m.passes {
                failures.append(String(format: "t=%.3fs clip %.4f/%.4f noise %.3f/%.3f Δluma %.3f/%.3f Δchroma %.4f/%.4f", m.timeSeconds,
                                       m.clipGraded, m.clipSource + 0.01, m.noiseGain, m.noiseGainCap * 1.15, m.deltaLuma, m.lumaLimit,
                                       m.deltaChroma, m.chromaLimit))
            }
        }
        guard failures.isEmpty else { throw AutoColorError.validationFailed("full-resolution validation: " + failures.joined(separator: "; ")) }
        _ = list
        return [.make("validationCoverage", "full-resolution validation of \(list.count) samples (\(timeline.keyframes.count) keyframes + transitions); unsampled frames are not guaranteed")]
    }

    func exposureSlope() throws {
        for shot in timeline.shots {
            let k = timeline.keyframes.filter { $0.shotID == shot.id }.sorted { $0.timeSeconds < $1.timeSeconds }
            for (a, b) in zip(k, k.dropFirst()) where abs(Double(b.parameters.exposure - a.parameters.exposure)) / max(b.timeSeconds - a.timeSeconds, 1e-6) > 0.6 {
                throw AutoColorError.validationFailed("shot \(shot.id): exposure slope exceeds 0.6 EV/s between \(a.timeSeconds)s and \(b.timeSeconds)s")
            }
        }
    }

    package func measure(_ f: FullResFrame, time: Double, cExp: Double, cWB: Double) throws -> FullResMetrics {
        let state = try timeline.renderState(at: time)
        let res = { (id: UUID?) -> LUT3D? in id.flatMap { residuals[$0] } }
        let graded = CPURenderPipeline(parameters: state.parameters, output: output, userLook: userLook, residualLeft: res(state.leftResidualLUT),
                                       residualRight: res(state.rightResidualLUT), residualMix: Double(state.residualMix))
        let identity = CPURenderPipeline(parameters: .identity, output: output)
        let identityLook = CPURenderPipeline(parameters: .identity, output: output, userLook: userLook)
        let n = f.pixels.count
        let chunks = 16
        struct Part { var clipS = 0, clipG = 0, mid = 0; var lumaG = 0.0, lumaI = 0.0; var abG = SIMD2<Double>.zero, abI = SIMD2<Double>.zero }
        var parts = [Part](repeating: Part(), count: chunks)
        var srcY = [Float](repeating: 0, count: n), outY = [Float](repeating: 0, count: n)
        let toXYZ = ColorMatrices.rgbToXYZ(output.config.profile.primaries)
        let output = output
        parts.withUnsafeMutableBufferPointer { pb in
            srcY.withUnsafeMutableBufferPointer { sb in
                outY.withUnsafeMutableBufferPointer { ob in
                    let pOut = DisjointWritePointer(pb.baseAddress!), sOut = DisjointWritePointer(sb.baseAddress!)
                    let oOut = DisjointWritePointer(ob.baseAddress!)
                    DispatchQueue.concurrentPerform(iterations: chunks) { k in
                        let sBase = sOut.base, oBase = oOut.base
                        var part = Part()
                        for i in (k * n / chunks)..<((k + 1) * n / chunks) {
                            let p = f.pixels[i]
                            let rgb = SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z))
                            let ri = identity.render(rgb), rg = graded.render(rgb)
                            if ri.clipped { part.clipS += 1 }
                            if rg.clipped { part.clipG += 1 }
                            sBase[i] = Float(PrimaryGrade.lumaDI(rgb))
                            let yg = PrimaryGrade.lumaDI(output.outputLinearToDWG(rg.linear))
                            oBase[i] = Float(yg)
                            let ySrc = Double(sBase[i])
                            guard ySrc >= 0.15, ySrc <= 0.85, !ri.clipped else { continue }
                            let rl = identityLook.render(rgb)
                            part.mid += 1
                            part.lumaG += yg
                            part.lumaI += PrimaryGrade.lumaDI(output.outputLinearToDWG(rl.linear))
                            let lg = Oklab.fromXYZ(toXYZ * rg.linear), li = Oklab.fromXYZ(toXYZ * rl.linear)
                            part.abG += SIMD2(lg.y, lg.z)
                            part.abI += SIMD2(li.y, li.z)
                        }
                        (pOut.base + k).initialize(to: part)
                    }
                }
            }
        }
        var t = Part()
        for p in parts {
            t.clipS += p.clipS; t.clipG += p.clipG; t.mid += p.mid
            t.lumaG += p.lumaG; t.lumaI += p.lumaI; t.abG += p.abG; t.abI += p.abI
        }
        let k = Double(max(t.mid, 1))
        let srcNoise = StatisticsCalculator.noiseProfile(lumaDI: srcY, width: f.width, height: f.height)
        let outNoise = StatisticsCalculator.noiseProfile(lumaDI: outY, width: f.width, height: f.height)
        let sigmaSrc = Double(srcNoise.shadowSigma)
        let gain = srcNoise.hasShadowEvidence ? Double(outNoise.shadowSigma) / max(sigmaSrc, 0.002) : 1
        let cap = min(max(0.035 / max(sigmaSrc, 0.002), 1.1), 4.0)
        let limits = (KeyframeEvaluator.intentLimits(cExp), KeyframeEvaluator.intentLimits(cWB))
        return FullResMetrics(timeSeconds: time, clipSource: Double(t.clipS) / Double(max(n, 1)), clipGraded: Double(t.clipG) / Double(max(n, 1)),
                              noiseGain: gain, noiseGainCap: cap, deltaLuma: abs(t.lumaG - t.lumaI) / k,
                              deltaChroma: simd_length((t.abG - t.abI) / k), lumaLimit: limits.0.luma, chromaLimit: limits.1.chroma)
    }
}
