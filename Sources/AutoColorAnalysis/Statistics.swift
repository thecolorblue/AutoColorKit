import AutoColorCore
import Foundation
import simd

/// Keyframe statistics computation (D.3, E.1, G.5). CPU Double, row-major reduction order.
package enum StatisticsCalculator {
    package static let proxyWidth = 256, proxyHeight = 144

    /// Midtone eligibility (G.10 scalar rules): source `Y_DI ∈ [0.15, 0.85]` and identity output not clipped.
    package static func midtoneMask(proxy: [SIMD3<Float>], output: OutputTransform) -> [Bool] {
        proxy.map { p in
            let rgb = SIMD3<Double>(p)
            let y = PrimaryGrade.lumaDI(rgb)
            return y >= 0.15 && y <= 0.85 && !output.render(rgb).clipped
        }
    }

    /// Ten D.3 order statistics of a sorted array.
    package static func summary(sorted s: [Double]) -> PercentileSummary {
        guard let lo = s.first, let hi = s.last else { return .empty }
        return PercentileSummary(minimum: lo, maximum: hi,
                                 values: PercentileSummary.quantiles.map { ScalarMath.orderStatistic(sorted: s, q: $0)! })
    }

    /// Streaming 256-bin histogram with exact min/max (D.3).
    package struct Histogram: Sendable {
        package let lower: Double, upper: Double
        package var bins = [Int](repeating: 0, count: 256)
        package var lo = Double.infinity, hi = -Double.infinity
        package var count = 0

        package init(lower: Double, upper: Double) {
            self.lower = lower
            self.upper = upper
        }

        package mutating func add(_ v: Double) {
            guard v.isFinite else { return }
            lo = min(lo, v)
            hi = max(hi, v)
            let b = Int(((v - lower) / (upper - lower) * 256).rounded(.down))
            bins[min(max(b, 0), 255)] += 1
            count += 1
        }

        package var summary: PercentileSummary {
            guard count > 0 else { return .empty }
            let width = (upper - lower) / 256
            let vals = PercentileSummary.quantiles.map { q -> Double in
                if q >= 1 { return hi }
                let target = max(1, Int((q * Double(count)).rounded(.up)))
                var cum = 0
                for (i, c) in bins.enumerated() {
                    cum += c
                    if cum >= target { return min(max(lower + (Double(i) + 0.5) * width, lo), hi) }
                }
                return hi
            }
            return PercentileSummary(minimum: lo, maximum: hi, values: vals)
        }
    }

    /// D.3 log2 headroom of a linear value relative to `R_max`, clamped to `[-16, 16]`.
    package static func headroom(_ v: Double, rMax: Double) -> Double {
        min(max(log2(max(v, 0x1p-24) / rMax), -16), 16)
    }

    /// G.5 histogram quantiles: 256 bins on [-0.25, 1.25], exact min/max at q = 0/1.
    package static func histogramSummary(_ values: [Double]) -> PercentileSummary {
        guard !values.isEmpty else { return .empty }
        var bins = [Int](repeating: 0, count: 256)
        var lo = Double.infinity, hi = -Double.infinity
        for v in values {
            lo = min(lo, v)
            hi = max(hi, v)
            let b = Int(((v + 0.25) / 1.5 * 256).rounded(.down))
            bins[min(max(b, 0), 255)] += 1
        }
        let n = values.count
        let vals = PercentileSummary.quantiles.map { q -> Double in
            if q >= 1 { return hi }
            let target = Int((q * Double(n)).rounded(.up))
            var cum = 0
            for (i, c) in bins.enumerated() {
                cum += c
                if cum >= target { return -0.25 + (Double(i) + 0.5) * 1.5 / 256 }
            }
            return hi
        }
        return PercentileSummary(minimum: lo, maximum: hi, values: vals)
    }

    /// Shades-of-Gray p = 6 illuminant over eligible pixels (E.1), normalized to mean 1.
    package static func shadesOfGray(_ pixels: [SIMD3<Double>]) -> SIMD3<Double> {
        guard pixels.count >= 16 else { return SIMD3(1, 1, 1) }
        var acc = SIMD3<Double>.zero
        for p in pixels {
            let m = simd_max(p, .zero)
            acc += m * m * m * m * m * m
        }
        let e = SIMD3(pow(acc.x / Double(pixels.count), 1.0 / 6), pow(acc.y / Double(pixels.count), 1.0 / 6), pow(acc.z / Double(pixels.count), 1.0 / 6))
        let mean = e.sum() / 3
        return mean > 0 ? e / mean : SIMD3(1, 1, 1)
    }

    /// D.3 noise estimator on a full-resolution Y_DI image.
    package static func noiseProfile(lumaDI y: [Float], width w: Int, height h: Int) -> NoiseProfile {
        var hist = [[Int]](repeating: [Int](repeating: 0, count: 256), count: 3)
        var counts = SIMD3<Int>.zero
        func at(_ x: Int, _ yy: Int) -> Float { y[min(max(yy, 0), h - 1) * w + min(max(x, 0), w - 1)] }
        let scale = 1.0 / Float(20).squareRoot()
        var yy = 0
        while yy < h {
            var x = 0
            while x < w {
                let c = at(x, yy)
                let lap = (at(x, yy - 1) + at(x - 1, yy) + at(x + 1, yy) + at(x, yy + 1) - 4 * c) * scale
                let gx = (at(x + 1, yy - 1) + 2 * at(x + 1, yy) + at(x + 1, yy + 1) - at(x - 1, yy - 1) - 2 * at(x - 1, yy) - at(x - 1, yy + 1)) / 8
                let gy = (at(x - 1, yy + 1) + 2 * at(x, yy + 1) + at(x + 1, yy + 1) - at(x - 1, yy - 1) - 2 * at(x, yy - 1) - at(x + 1, yy - 1)) / 8
                if (gx * gx + gy * gy).squareRoot() <= 0.05 {
                    let band = c < 0.25 ? 0 : (c < 0.65 ? 1 : 2)
                    let bin = min(255, Int(abs(lap) / 0.1 * 256))
                    hist[band][bin] += 1
                    counts[band] += 1
                }
                x += 2
            }
            yy += 2
        }
        var sigma = SIMD3<Float>.zero
        for b in 0..<3 where counts[b] > 0 {
            let target = Int((0.5 * Double(counts[b])).rounded(.up))
            var cum = 0
            for (i, c) in hist[b].enumerated() {
                cum += c
                if cum >= target {
                    sigma[b] = 1.4826 * (Float(i) + 0.5) * 0.1 / 256
                    break
                }
            }
        }
        return NoiseProfile(sigmaDI: sigma, sampleCount: counts)
    }

    /// G.5 weighted RGB samples: 64×64 grid, center + extreme pixel per cell.
    package static func weightedSamples(full: [SIMD4<Float>], width w: Int, height h: Int) -> [RGBSample] {
        var out = [Int: RGBSample]()
        let total = Double(w * h)
        for gy in 0..<64 {
            let y0 = gy * h / 64, y1 = (gy + 1) * h / 64
            guard y1 > y0 else { continue }
            for gx in 0..<64 {
                let x0 = gx * w / 64, x1 = (gx + 1) * w / 64
                guard x1 > x0 else { continue }
                let cellWeight = 0.5 * Double((x1 - x0) * (y1 - y0)) / total
                let center = ((y0 + y1) / 2) * w + (x0 + x1) / 2
                var best = y0 * w + x0
                var bestV = -Float.infinity
                for yy in y0..<y1 {
                    for xx in x0..<x1 {
                        let p = full[yy * w + xx]
                        let v = max(abs(p.x), abs(p.y), abs(p.z))
                        if v > bestV { bestV = v; best = yy * w + xx }
                    }
                }
                for idx in [center, best] {
                    let p = full[idx]
                    if var s = out[idx] { s.weight += cellWeight; out[idx] = s } else {
                        out[idx] = RGBSample(linearDWG: SIMD3(p.x, p.y, p.z), weight: cellWeight, pixelIndex: idx)
                    }
                }
            }
        }
        return out.values.sorted { $0.pixelIndex < $1.pixelIndex }
    }

    /// Computes all keyframe statistics from a proxy and the full-resolution linear frame.
    package static func compute(shotID: Int, timestamp: MediaTimestamp, proxy: [SIMD3<Float>], full: [SIMD4<Float>],
                                width: Int, height: Int, output: OutputTransform, vision: VisionAnalysisResult? = nil) -> KeyframeStatistics {
        let rgb = proxy.map { SIMD3<Double>($0) }
        let luma = rgb.map(PrimaryGrade.lumaDI)
        let sortedLuma = luma.sorted()
        let mask = midtoneMask(proxy: proxy, output: output)
        var labs = [SIMD3<Double>]()
        labs.reserveCapacity(rgb.count)
        var mean = SIMD3<Double>.zero
        for p in rgb {
            let l = Oklab.fromDWG(p)
            labs.append(l)
            mean += l
        }
        mean /= Double(max(rgb.count, 1))
        var cov = [Double](repeating: 0, count: 9)
        for l in labs {
            let d = l - mean
            for i in 0..<3 { for j in 0..<3 { cov[i * 3 + j] += d[i] * d[j] } }
        }
        cov = cov.map { $0 / Double(max(rgb.count, 1)) }
        let eligible = zip(rgb, mask).filter(\.1).map(\.0)
        let eligibleLabs = zip(labs, mask).filter(\.1).map(\.0)
        var chromaVar = 0.0
        if !eligibleLabs.isEmpty {
            let ma = eligibleLabs.reduce(0) { $0 + $1.y } / Double(eligibleLabs.count)
            let mb = eligibleLabs.reduce(0) { $0 + $1.z } / Double(eligibleLabs.count)
            chromaVar = eligibleLabs.reduce(0) { $0 + ($1.y - ma) * ($1.y - ma) + ($1.z - mb) * ($1.z - mb) } / Double(eligibleLabs.count)
        }
        let summary = summary(sorted: sortedLuma)
        // Evidence (G.5).
        let coverage = Double(eligible.count) / Double(max(rgb.count, 1))
        let spread = ScalarMath.smoothstep(0.08, 0.25, summary.p90 - summary.p10)
        let validity = min(max(Double(eligible.count) / 256, 0), 1)
        // Vision only raises intents (G.5); evidence confidences stay statistical.
        let vp = vision?.priors ?? SceneSemanticPriors()
        let priors = SceneSemanticPriors(darknessIntent: vp.darknessIntent, coloredLightIntent: vp.coloredLightIntent,
                                         highKeyIntent: vp.highKeyIntent,
                                         exposureEvidenceConfidence: Float(0.5 * validity * spread),
                                         illuminantEvidenceConfidence: Float(0.5 * validity * ScalarMath.smoothstep(0.1, 0.5, coverage)))
        // Full resolution: Y_DI image, noise, clipping, samples.
        var fullLuma = [Float](repeating: 0, count: full.count)
        var clipped = 0
        var lumaD = [Double]()
        lumaD.reserveCapacity(full.count / 4 + 1)
        var channelHist = (0..<4).map { _ in Histogram(lower: -0.25, upper: 1.25) }
        var headHist = (0..<4).map { _ in Histogram(lower: -16, upper: 16) }
        let rMax = output.rMax
        for (i, p) in full.enumerated() {
            let v = SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z))
            let yLin = (ColorMatrices.dwgY * v).sum()
            let y = Transfer.encodeDI(yLin)
            fullLuma[i] = Float(y)
            if i % 4 == 0 { lumaD.append(y) }
            let lin = [v.x, v.y, v.z, yLin]
            for c in 0..<4 {
                channelHist[c].add(Transfer.encodeDI(lin[c]))
                headHist[c].add(headroom(lin[c], rMax: rMax))
            }
            if output.render(v).clipped { clipped += 1 }
        }
        return KeyframeStatistics(
            shotID: shotID, timestamp: timestamp, meanDI: luma.reduce(0, +) / Double(max(luma.count, 1)),
            oklabMean: mean, oklabCovariance: cov,
            noise: noiseProfile(lumaDI: fullLuma, width: width, height: height),
            rgbSamples: weightedSamples(full: full, width: width, height: height),
            identityClipFraction: Double(clipped) / Double(max(full.count, 1)), priors: priors,
            skinMaskConfidence: vision?.skinMaskConfidence ?? 0, proxyLumaDI: summary, fullResLumaDI: histogramSummary(lumaD),
            proxyPixelCount: rgb.count, eligibleMidtonePixelCount: eligible.count, chromaVariance: chromaVar,
            shadesOfGray: shadesOfGray(eligible),
            channelDI: channelHist.map(\.summary), headroomLog2: headHist.map(\.summary),
            skinMask: vision?.skinMask ?? Array(repeating: 0, count: 256 * 144))
    }
}
