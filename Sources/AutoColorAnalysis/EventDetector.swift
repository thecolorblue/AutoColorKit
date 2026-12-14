import AutoColorCore
import Foundation

/// D.1 detector feature for one frame: 3×32-bin histogram (sums to 3) and mean DI luminance.
package struct FrameFeature: Sendable, Hashable {
    package var histogram: [Float]
    package var meanDI: Double

    package init(histogram: [Float], meanDI: Double) {
        self.histogram = histogram
        self.meanDI = meanDI
    }

    package static let featureWidth = 64, featureHeight = 36

    /// Builds the feature from a 64×36 linear-DWG image (row-major RGB) per G.4 step 1.
    package static func make(linear64x36 pixels: [SIMD3<Float>]) -> FrameFeature {
        var hist = [Float](repeating: 0, count: 96)
        var mu = 0.0
        let n = Float(pixels.count)
        for p in pixels {
            let lin = SIMD3<Double>(p)
            for c in 0..<3 {
                let v = min(max(Transfer.encodeDI(lin[c]), 0), 1)
                let bin = min(31, Int(v * 32))
                hist[c * 32 + bin] += 1
            }
            mu += PrimaryGrade.lumaDI(lin)
        }
        return FrameFeature(histogram: hist.map { $0 / n }, meanDI: mu / Double(pixels.count))
    }

    /// Exact 4×4 box reduction of a 256×144 proxy to 64×36 (both are exact area averages of the source).
    package static func reduceProxy(_ proxy: [SIMD3<Float>], width: Int = 256, height: Int = 144) -> [SIMD3<Float>] {
        let fx = width / featureWidth, fy = height / featureHeight
        var out = [SIMD3<Float>](repeating: .zero, count: featureWidth * featureHeight)
        for y in 0..<featureHeight {
            for x in 0..<featureWidth {
                var acc = SIMD3<Double>.zero
                for j in 0..<fy {
                    for i in 0..<fx { acc += SIMD3<Double>(proxy[(y * fy + j) * width + x * fx + i]) }
                }
                out[y * featureWidth + x] = (acc / Double(fx * fy)).float
            }
        }
        return out
    }

    /// `d = 0.5 * Σ|H_a - H_b|`.
    package static func distance(_ a: FrameFeature, _ b: FrameFeature) -> Double {
        var s = 0.0
        for i in 0..<a.histogram.count { s += Double(abs(a.histogram[i] - b.histogram[i])) }
        return 0.5 * s
    }
}

/// Detected events in frame-index space.
package struct DetectedEvents: Sendable, Hashable {
    package var hardCuts: [Int] = []
    package var flashes: [Range<Int>] = []
    package var dissolves: [Range<Int>] = []
    package init() {}
}

/// Buffered event state machine (G.4 / H.1). Operates on the complete feature stream offline.
package struct EventDetector: Sendable {
    package static let windowSize = 15
    package static let minCut = 0.45
    package static let dissolveFloor = 0.08
    package static let continuationCeiling = 1.25

    package init() {}

    static func threshold(_ window: [Double]) -> Double {
        guard window.count >= 4 else { return minCut }
        let mean = window.reduce(0, +) / Double(window.count)
        let variance = window.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(window.count)
        return max(minCut, mean + 4.5 * variance.squareRoot())
    }

    /// Runs detection given per-frame features, or precomputed adjacent distances for literal regressions.
    package func detect(features: [FrameFeature]) -> DetectedEvents {
        let n = features.count
        guard n > 1 else { return DetectedEvents() }
        let d: (Int) -> Double = { t in FrameFeature.distance(features[t - 1], features[t]) }
        return run(count: n, distance: d,
                   drift: { FrameFeature.distance(features[$0], features[$1]) },
                   brightnessRise: { features[$1].meanDI - features[$0].meanDI })
    }

    /// Mutable detector state between steps.
    package struct State: Sendable {
        package var t = 1
        package var window = [Double]()
        package var events = DetectedEvents()
        package init() {}

        mutating func commit(_ value: Double) {
            window.append(value)
            if window.count > EventDetector.windowSize { window.removeFirst() }
        }
    }

    /// Frames of lookahead one step may read beyond `t` (dissolve cap 60 frames, flash ≤ 3).
    package static let lookahead = 61

    /// Core state machine over abstract distance functions (offline form).
    /// - distance(t): distance between frames t-1 and t.
    /// - drift(a,b): distance between arbitrary frames a and b.
    /// - brightnessRise(a,b): μ_b − μ_a.
    package func run(count n: Int, distance: (Int) -> Double, drift: (Int, Int) -> Double,
                     brightnessRise: (Int, Int) -> Double) -> DetectedEvents {
        var state = State()
        while state.t < n { step(&state, count: n, distance: distance, drift: drift, brightnessRise: brightnessRise) }
        return state.events
    }

    /// One G.4 step at `state.t`. Reads frames `t-1 ... t+59` at most (`lookahead`).
    package func step(_ state: inout State, count n: Int, distance: (Int) -> Double, drift: (Int, Int) -> Double,
                      brightnessRise: (Int, Int) -> Double) {
        let t = state.t
        let tCut = Self.threshold(state.window)
        let dt = distance(t)
        if dt >= tCut {
            // Cut candidate; test flash (rise ≥ 0.20 and return within ≤ 3 frames).
            var flashEnd: Int?
            if brightnessRise(t - 1, t) >= 0.20 {
                for k in 1...3 where t + k < n && drift(t - 1, t + k) < 0.25 {
                    flashEnd = t + k
                    break
                }
            }
            if let end = flashEnd {
                state.events.flashes.append(t..<end)
                state.t = end + 1 // the return edge is suppressed
            } else {
                state.events.hardCuts.append(t)
                state.t = t + 1
            }
            return
        }
        if dt >= Self.dissolveFloor {
            // Dissolve candidate starting at frame t-1 with frozen threshold.
            var accepted = [t]
            var confirmed = drift(t - 1, t) >= 0.40 && accepted.count >= 6
            var j = t + 1
            while j < n && accepted.count < 60 {
                let dj = distance(j)
                let ok = confirmed ? (dj >= Self.dissolveFloor && dj < Self.continuationCeiling)
                                   : (dj >= Self.dissolveFloor && dj < tCut)
                guard ok else { break }
                accepted.append(j)
                if !confirmed && accepted.count >= 6 && drift(t - 1, j) >= 0.40 { confirmed = true }
                j += 1
            }
            if confirmed {
                state.events.dissolves.append((t - 1)..<accepted.last!)
            } else {
                for a in accepted { state.commit(distance(a)) }
            }
            state.t = accepted.last! + 1
            return
        }
        state.commit(dt)
        state.t = t + 1
    }
}

/// Streaming G.4 detector with a bounded lookahead buffer (at most 64 features in memory). Produces exactly the
/// events of the offline `EventDetector.run` over the same stream.
package struct StreamingEventDetector: Sendable {
    package static let capacity = 64
    private let detector = EventDetector()
    private var state = EventDetector.State()
    /// Buffered features; `buffer[0]` is frame `base`.
    private var buffer: [FrameFeature] = []
    private var base = 0
    private(set) package var frameCount = 0
    private(set) package var peakBuffered = 0

    package init() {}

    package mutating func push(_ f: FrameFeature) {
        buffer.append(f)
        frameCount += 1
        peakBuffered = max(peakBuffered, buffer.count)
        advance(final: false)
    }

    package mutating func finish() -> DetectedEvents {
        advance(final: true)
        return state.events
    }

    private mutating func advance(final: Bool) {
        let n = frameCount
        while state.t < n && (final || state.t + EventDetector.lookahead <= n) {
            let b = base, buf = buffer
            func f(_ i: Int) -> FrameFeature { buf[i - b] }
            detector.step(&state, count: final ? n : Int.max,
                          distance: { FrameFeature.distance(f($0 - 1), f($0)) },
                          drift: { FrameFeature.distance(f($0), f($1)) },
                          brightnessRise: { f($1).meanDI - f($0).meanDI })
            // Frames before t-1 are never read again.
            let drop = max(0, state.t - 1 - base)
            if drop > 0 {
                buffer.removeFirst(min(drop, buffer.count))
                base += drop
            }
        }
    }
}

/// Shot layout in frame indices derived from events.
package struct ShotLayout: Sendable, Hashable {
    /// Half-open frame ranges per shot (excluding dissolve intervals).
    package var shots: [Range<Int>]
    package var dissolves: [(range: Range<Int>, outgoing: Int, incoming: Int)] {
        dissolveList.map { ($0.range, $0.outgoing, $0.incoming) }
    }
    var dissolveList: [DissolveRecord]
    package var flashes: [Range<Int>]

    struct DissolveRecord: Sendable, Hashable { var range: Range<Int>; var outgoing: Int; var incoming: Int }

    package static func build(frameCount n: Int, events: DetectedEvents) -> ShotLayout {
        enum Mark { case cut(Int), dissolve(Range<Int>) }
        var marks: [(Int, Mark)] = events.hardCuts.map { ($0, .cut($0)) } + events.dissolves.map { ($0.lowerBound, .dissolve($0)) }
        marks.sort { $0.0 < $1.0 }
        var shots = [Range<Int>]()
        var diss = [DissolveRecord]()
        var start = 0
        // Index of the shot that is current at `start` (nil until a shot exists).
        var current: Int?
        for (_, m) in marks {
            switch m {
            case .cut(let c):
                if c > start { shots.append(start..<c); current = shots.count - 1 }
                start = c
            case .dissolve(let r):
                if r.lowerBound > start { shots.append(start..<r.lowerBound); current = shots.count - 1 }
                if r.lowerBound <= start, let last = diss.last, last.incoming == shots.count {
                    // Back-to-back dissolves: no frames belong to the intermediate shot, so merge the transitions.
                    diss[diss.count - 1].range = last.range.lowerBound..<r.upperBound
                    start = r.upperBound
                } else if let outgoing = current {
                    // The incoming shot is the next one appended; back-to-back dissolves chain correctly.
                    diss.append(DissolveRecord(range: r, outgoing: outgoing, incoming: shots.count))
                    current = shots.count
                    start = r.upperBound
                } else {
                    // No outgoing shot (dissolve at the start of the asset): fold the interval into the first shot.
                    start = 0
                }
            }
        }
        if n > start { shots.append(start..<n) }
        return ShotLayout(shots: shots, dissolveList: diss, flashes: events.flashes)
    }
}

/// Ramp detection and G.4 step 6 keyframe placement.
package enum KeyframeSelector {
    /// Interior exposure-ramp keyframes per G.4 step 5 (frame indices).
    package static func rampKeyframes(shot: Range<Int>, meanDI: [Double], excluded: Set<Int>) -> [Int] {
        var result = [Int]()
        var anchor = shot.lowerBound
        for f in shot where !excluded.contains(f) {
            if f - anchor >= 15 && abs(meanDI[f] - meanDI[anchor]) >= 0.06 {
                result.append(f)
                anchor = f
            }
        }
        return result
    }

    /// Ordinary two-second midpoint samples (max 8) plus ramp samples, sorted and deduplicated.
    package static func select(shot: Range<Int>, pts: [Double], durations: [Double], flashes: Set<Int>, ramps: [Int]) -> [Int] {
        let count = shot.count
        let trim = min(2, count / 4)
        let eligible = shot.dropFirst(trim).dropLast(trim).filter { !flashes.contains($0) }
        guard let firstF = eligible.first, let lastF = eligible.last else { return ramps }
        let t0 = pts[firstF]
        let tEnd = pts[lastF] + durations[lastF]
        var samples = [Int]()
        var k = 0
        while t0 + 2 * Double(k) < tEnd {
            let lo = t0 + 2 * Double(k)
            let hi = min(lo + 2, tEnd)
            let mid = 0.5 * (lo + hi)
            let inInterval = eligible.filter { pts[$0] >= lo && pts[$0] < hi }
            if let best = inInterval.min(by: { abs(pts[$0] - mid) < abs(pts[$1] - mid) || (abs(pts[$0] - mid) == abs(pts[$1] - mid) && $0 < $1) }) {
                samples.append(best)
            }
            k += 1
        }
        if samples.count > 8 {
            let n = samples.count
            samples = (0...7).map { samples[($0 * (n - 1)) / 7] }
        }
        return Array(Set(samples + ramps)).sorted()
    }
}
