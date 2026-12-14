import AutoColorCore
import Foundation
import simd

/// Strategy 4 — Sliced Optimal Transport residual LUT synthesis (E.4, G.7). Pure and stateless.
///
/// Pipeline: select 4096 stratified source/reference samples → scene Oklab → 20 × 64 sliced-transport
/// steps (stable rank pairing, step 0.25) → Gaussian RBF displacement (`sigma = 0.04`) at interior DI
/// lattice nodes (boundary nodes identity) → 3 Jacobi Laplacian passes (`lambda = 0.15`) → Oklab → DI,
/// clamping table outputs to `[0,1]`. More than 1% clamped nodes discards the LUT (`residualDomainFailure`).
package struct SlicedOTLUTSynthesizer: Sendable {
    package static let seed: UInt64 = 0x5A17_C010_7E57_0001
    package static let sampleCount = 4096
    package static let iterations = 20
    package static let directionsPerIteration = 64
    package static let stepSize = 0.25
    package static let rbfSigma = 0.04
    /// Totals below this use zero displacement (G.7).
    package static let minimumTotalWeight = 1e-12
    package static let smoothingPasses = 3
    package static let smoothingLambda = 0.15
    package static let maxClampedFraction = 0.01
    package static let supportedSizes: Set<Int> = [17, 33]
    /// Seed of the independent direction stream used only for the sliced-Wasserstein diagnostic.
    package static let diagnosticSeed: UInt64 = 0x5157_A55E_D157_0002
    package static let diagnosticDirections = 128

    package struct Result: Sendable {
        /// DWG/DI → DWG/DI residual; `nil` when discarded for `residualDomainFailure`.
        package var lut: LUT3D?
        /// The clamped table before the 1% domain decision (always present, for diagnostics/tests).
        package var candidateLUT: LUT3D
        /// Fraction of all `size³` nodes whose output needed clamping to `[0,1]` (or was non-finite).
        package var clampedFraction: Double
        package var domainFailure: Bool { lut == nil }
        /// Sliced-Wasserstein (Oklab) between selected source and reference samples.
        package var slicedWassersteinBefore: Double
        /// Same metric after transport of the samples themselves (before lattice fitting).
        package var slicedWassersteinTransported: Double
        /// Same metric after applying the (candidate) LUT to the source samples.
        package var slicedWassersteinAfter: Double
        package var diagnostics: [Diagnostic]
    }

    package init() {}

    /// Synthesizes a residual LUT mapping post-primary source colors toward the reference distribution.
    /// - Parameters:
    ///   - source: post-primary linear-DWG proxy pixels (keyframes concatenated in time order).
    ///   - reference: reference midpoint proxy pixels, linear DWG.
    ///   - lutSize: 17 or 33.
    package func synthesize(source: [SIMD3<Double>], reference: [SIMD3<Double>], lutSize: Int) throws -> Result {
        try Self.validate(source: source, reference: reference, lutSize: lutSize)
        let x0 = Self.selectOklab(source)
        let y = Self.selectOklab(reference)
        let moved = Self.transport(source: x0, reference: y, iterations: Self.iterations)
        let displacement = Self.smooth(Self.latticeDisplacement(x0: x0, moved: moved, size: lutSize), size: lutSize)
        let (table, clamped) = Self.table(displacement: displacement, size: lutSize)
        let candidate = try LUT3D(size: lutSize, table: table, title: "AutoColor residual")
        let fraction = Double(clamped) / Double(table.count)
        let failure = fraction > Self.maxClampedFraction
        let dirs = Self.diagnosticDirectionSet()
        let after = Self.applyLUT(candidate, to: StratifiedSampler.select([source], count: Self.sampleCount))
        var diags = [Diagnostic]()
        if failure {
            diags.append(.make("residualDomainFailure", String(format: "%.2f%% of residual LUT nodes clamped (limit 1%%)", fraction * 100)))
        }
        return Result(lut: failure ? nil : candidate, candidateLUT: candidate, clampedFraction: fraction,
                      slicedWassersteinBefore: Self.slicedWasserstein(x0, y, directions: dirs),
                      slicedWassersteinTransported: Self.slicedWasserstein(moved, y, directions: dirs),
                      slicedWassersteinAfter: Self.slicedWasserstein(after, y, directions: dirs), diagnostics: diags)
    }

    /// G.7 residual descriptor: `.postPrimaryLook`, `.none` shaper, intensity 1, DWG/DI in/out,
    /// `.preserveInput`, H.4 deterministic ID from the G.3 fingerprint.
    package static func descriptor(fingerprint: String, size: Int) -> LUTDescriptor {
        LUTDescriptor(id: ResidualFingerprint.residualID(fingerprint: fingerprint), size: size, inputProfile: .dwgDI,
                      outputProfile: .dwgDI, domainMin: .zero, domainMax: .one, shaper: .none,
                      placement: .postPrimaryLook, outOfDomainBehavior: .preserveInput, intensity: 1)
    }

    // MARK: Sampling

    /// 4096 stratified samples (G.6 indices, repeated for small images) converted to scene Oklab.
    package static func selectOklab(_ linearDWG: [SIMD3<Double>]) -> [SIMD3<Double>] {
        StratifiedSampler.select([linearDWG], count: sampleCount).map(Oklab.fromDWG)
    }

    /// The `iterations × 64` transport directions, in generation order, from a fresh E.4 stream.
    package static func directions(iterations: Int) -> [SIMD3<Double>] {
        var rng = SplitMix64(seed: seed)
        return (0..<(iterations * directionsPerIteration)).map { _ in rng.nextDirection() }
    }

    // MARK: Sliced transport (G.7)

    /// Moves `source` toward `reference` (both Oklab, equal counts). Each direction: project, stable-sort
    /// by value then original index, pair equal ranks, update all samples simultaneously.
    package static func transport(source: [SIMD3<Double>], reference: [SIMD3<Double>], iterations: Int) -> [SIMD3<Double>] {
        transport(source: source, reference: reference, directions: directions(iterations: iterations))
    }

    /// Transport along an explicit direction sequence (used by conformance tests for partial runs).
    package static func transport(source: [SIMD3<Double>], reference: [SIMD3<Double>], directions: [SIMD3<Double>]) -> [SIMD3<Double>] {
        precondition(source.count == reference.count, "transport requires equal sample counts")
        var x = SlicedOTKernels.interleave(source)
        let y = SlicedOTKernels.interleave(reference)
        for d in directions {
            SlicedOTKernels.transportStep(&x, reference: y, direction: d, stepSize: stepSize)
        }
        return SlicedOTKernels.deinterleave(x)
    }

    // MARK: Lattice fitting (G.7)

    /// Flattened `.cube`-order (R fastest) node index.
    @inline(__always)
    private static func index(_ r: Int, _ g: Int, _ b: Int, _ n: Int) -> Int { r + n * (g + n * b) }

    private static func isBoundary(_ r: Int, _ g: Int, _ b: Int, _ n: Int) -> Bool {
        r == 0 || g == 0 || b == 0 || r == n - 1 || g == n - 1 || b == n - 1
    }

    /// DI coordinate of a lattice node (domain `[0,1]³`).
    package static func nodeDI(_ r: Int, _ g: Int, _ b: Int, size n: Int) -> SIMD3<Double> {
        SIMD3(Double(r), Double(g), Double(b)) / Double(n - 1)
    }

    /// Gaussian-RBF displacement at interior nodes; boundary nodes zero.
    package static func latticeDisplacement(x0: [SIMD3<Double>], moved: [SIMD3<Double>], size n: Int) -> [SIMD3<Double>] {
        let pairs = SlicedOTKernels.interleave(centers: x0, displacements: zip(moved, x0).map { $0 - $1 })
        var out = [SIMD3<Double>](repeating: .zero, count: n * n * n)
        for b in 1..<(n - 1) {
            for g in 1..<(n - 1) {
                for r in 1..<(n - 1) {
                    let z = Oklab.fromDWG(PrimaryGrade.decodeDI(nodeDI(r, g, b, size: n)))
                    out[index(r, g, b, n)] = SlicedOTKernels.rbf(at: z, pairs: pairs, sigma: rbfSigma,
                                                                 minimumTotalWeight: minimumTotalWeight)
                }
            }
        }
        return out
    }

    /// Jacobi passes: interior `new = (1 − λ) old + λ · mean(6 neighbors)`; boundaries stay zero.
    package static func smooth(_ field: [SIMD3<Double>], size n: Int) -> [SIMD3<Double>] {
        var cur = field
        for _ in 0..<smoothingPasses {
            var next = cur
            for b in 1..<(n - 1) {
                for g in 1..<(n - 1) {
                    for r in 1..<(n - 1) {
                        let s = cur[index(r - 1, g, b, n)] + cur[index(r + 1, g, b, n)] + cur[index(r, g - 1, b, n)]
                            + cur[index(r, g + 1, b, n)] + cur[index(r, g, b - 1, n)] + cur[index(r, g, b + 1, n)]
                        next[index(r, g, b, n)] = (1 - smoothingLambda) * cur[index(r, g, b, n)] + smoothingLambda * s / 6
                    }
                }
            }
            cur = next
        }
        return cur
    }

    /// Builds the DI table; boundary nodes are exact identity. Returns the table and the clamped-node count.
    package static func table(displacement: [SIMD3<Double>], size n: Int) -> ([SIMD3<Float>], Int) {
        var table = [SIMD3<Float>]()
        table.reserveCapacity(n * n * n)
        var clamped = 0
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let di = nodeDI(r, g, b, size: n)
                    if isBoundary(r, g, b, n) { table.append(di.float); continue }
                    let z = Oklab.fromDWG(PrimaryGrade.decodeDI(di)) + displacement[index(r, g, b, n)]
                    let out = PrimaryGrade.encodeDI(Oklab.toDWG(z))
                    let finite = out.x.isFinite && out.y.isFinite && out.z.isFinite
                    let c = finite ? simd_clamp(out, SIMD3<Double>(repeating: 0), SIMD3<Double>(repeating: 1)) : di
                    if !finite || c != out { clamped += 1 }
                    table.append(c.float)
                }
            }
        }
        return (table, clamped)
    }

    // MARK: Diagnostics

    /// Applies a residual to linear-DWG samples and returns scene Oklab; out-of-domain DI bypasses (`.preserveInput`).
    package static func applyLUT(_ lut: LUT3D, to linearDWG: [SIMD3<Double>]) -> [SIMD3<Double>] {
        linearDWG.map { rgb in
            let di = PrimaryGrade.encodeDI(rgb)
            return lut.inDomain(di) ? Oklab.fromDWG(PrimaryGrade.decodeDI(lut.sample(di))) : Oklab.fromDWG(rgb)
        }
    }

    package static func diagnosticDirectionSet() -> [SIMD3<Double>] {
        var rng = SplitMix64(seed: diagnosticSeed)
        return (0..<diagnosticDirections).map { _ in rng.nextDirection() }
    }

    /// 1D-sliced Wasserstein-2: `sqrt(mean_d mean_k (sort(x·d)_k − sort(y·d)_k)²)`; equal counts required.
    package static func slicedWasserstein(_ x: [SIMD3<Double>], _ y: [SIMD3<Double>], directions: [SIMD3<Double>]) -> Double {
        precondition(x.count == y.count && !x.isEmpty, "sliced Wasserstein requires equal non-empty sets")
        return SlicedOTKernels.slicedWasserstein(x, y, directions: directions)
    }

    // MARK: Validation

    private static func validate(source: [SIMD3<Double>], reference: [SIMD3<Double>], lutSize: Int) throws {
        guard supportedSizes.contains(lutSize) else {
            throw AutoColorError.unsupportedLUTFormat("residual LUT size must be 17 or 33")
        }
        guard !source.isEmpty, !reference.isEmpty else {
            throw AutoColorError.invalidConfiguration("residual synthesis requires non-empty source and reference")
        }
        let finite: (SIMD3<Double>) -> Bool = { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
        guard source.allSatisfy(finite), reference.allSatisfy(finite) else {
            throw AutoColorError.invalidConfiguration("residual synthesis inputs must be finite")
        }
    }
}
