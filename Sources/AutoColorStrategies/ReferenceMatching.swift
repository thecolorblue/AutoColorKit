import AutoColorCore
import Foundation
import simd

// MARK: - Deterministic stratified sampling (G.6 / G.7)

/// Evenly spaced flattened-index selection shared by reference fitting (G.6, 512 samples) and
/// Sliced-OT transport (G.7, 4096 samples).
package enum StratifiedSampler {
    /// Indices `floor((i + 0.5) * pixelCount / count)` for `i in 0..<count`. Indices repeat when
    /// `pixelCount < count` ("repeat indices for smaller images"). Requires `pixelCount > 0`, `count > 0`.
    package static func indices(count: Int, pixelCount: Int) -> [Int] {
        precondition(count > 0 && pixelCount > 0, "stratified sampling requires non-empty input")
        let n = Double(pixelCount), k = Double(count)
        return (0..<count).map { i in min(Int(((Double(i) + 0.5) * n / k).rounded(.down)), pixelCount - 1) }
    }

    /// Selects `count` samples from keyframes concatenated in time order. Keyframe proxies share the
    /// 256×144 geometry (D.2), so evenly spaced flattened indices give each keyframe equal weight.
    package static func select<T>(_ keyframes: [[T]], count: Int) -> [T] {
        let flat = keyframes.flatMap { $0 }
        return indices(count: count, pixelCount: flat.count).map { flat[$0] }
    }
}

// MARK: - Symmetric 3×3 Jacobi eigendecomposition (G.6)

/// Eigendecomposition of a real symmetric 3×3 matrix.
package struct SymmetricEigen3: Sendable, Equatable {
    /// Eigenvalues sorted ascending (ties keep original diagonal index order).
    package let values: Vec3
    /// Matching unit eigenvectors as columns (`vectors[i]` is the eigenvector for `values[i]`).
    package let vectors: Mat3
    /// Number of non-skipped rotations applied (diagnostic).
    package let rotations: Int

    /// Fixed cyclic sweep count (G.6).
    package static let sweeps = 32
    /// Off-diagonal entries with `|a_pq| < offDiagonalTolerance` are skipped; once every off-diagonal entry
    /// is below this value the remaining sweeps are no-ops, so this is the effective convergence tolerance.
    package static let offDiagonalTolerance = 1e-12
    /// Lower clamp applied to eigenvalues before forming matrix functions (`sqrt`, inverse sqrt).
    package static let eigenvalueFloor = 1e-8
    /// Cyclic pivot order (G.6).
    package static let pivots: [(Int, Int)] = [(0, 1), (0, 2), (1, 2)]

    /// Cyclic Jacobi (G.6): pivots `(0,1),(0,2),(1,2)`, exactly 32 sweeps, skip `|a_pq| < 1e-12`,
    /// `tau = (a_qq - a_pp)/(2 a_pq)`, `t = signNonzero(tau)/(|tau| + sqrt(1 + tau²))`, `c = 1/sqrt(1+t²)`,
    /// `s = t c`. The input is symmetrized as `(M + Mᵀ)/2`. Raw eigenvalues are returned (no floor) so
    /// `M v = λ v` holds for indefinite input; matrix functions apply `eigenvalueFloor` themselves.
    package init(_ matrix: Mat3) {
        var a = Self.symmetricRowMajor(matrix)
        var v: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        var count = 0
        for _ in 0..<Self.sweeps {
            for (p, q) in Self.pivots where abs(a[p * 3 + q]) >= Self.offDiagonalTolerance {
                Self.rotate(&a, &v, p, q)
                count += 1
            }
        }
        let diag = [a[0], a[4], a[8]]
        let order = [0, 1, 2].sorted { diag[$0] != diag[$1] ? diag[$0] < diag[$1] : $0 < $1 }
        values = Vec3(diag[order[0]], diag[order[1]], diag[order[2]])
        vectors = Mat3(columns: (Self.column(v, order[0]), Self.column(v, order[1]), Self.column(v, order[2])))
        rotations = count
    }

    /// `V f(max(Λ, floor)) Vᵀ` for a scalar function `f` of the clamped eigenvalues.
    package func function(_ f: (Double) -> Double) -> Mat3 {
        let floor = Self.eigenvalueFloor
        let d = Vec3(f(max(values.x, floor)), f(max(values.y, floor)), f(max(values.z, floor)))
        return vectors * Mat3(diagonal: d) * vectors.transpose
    }

    private static func symmetricRowMajor(_ m: Mat3) -> [Double] {
        let r = m.rowMajorValues
        var s = [Double](repeating: 0, count: 9)
        for i in 0..<3 { for j in 0..<3 { s[i * 3 + j] = 0.5 * (r[i * 3 + j] + r[j * 3 + i]) } }
        return s
    }

    private static func column(_ v: [Double], _ j: Int) -> Vec3 { Vec3(v[j], v[3 + j], v[6 + j]) }

    /// One Jacobi rotation `A ← Jᵀ A J`, `V ← V J` annihilating `a_pq`.
    private static func rotate(_ a: inout [Double], _ v: inout [Double], _ p: Int, _ q: Int) {
        let apq = a[p * 3 + q], app = a[p * 3 + p], aqq = a[q * 3 + q]
        let tau = (aqq - app) / (2 * apq)
        let sign: Double = tau >= 0 ? 1 : -1
        let t = sign / (abs(tau) + (1 + tau * tau).squareRoot())
        let c = 1 / (1 + t * t).squareRoot(), s = t * c
        a[p * 3 + p] = app - t * apq
        a[q * 3 + q] = aqq + t * apq
        a[p * 3 + q] = 0
        a[q * 3 + p] = 0
        let r = 3 - p - q
        let arp = a[r * 3 + p], arq = a[r * 3 + q]
        a[r * 3 + p] = c * arp - s * arq
        a[p * 3 + r] = a[r * 3 + p]
        a[r * 3 + q] = s * arp + c * arq
        a[q * 3 + r] = a[r * 3 + q]
        for k in 0..<3 {
            let vkp = v[k * 3 + p], vkq = v[k * 3 + q]
            v[k * 3 + p] = c * vkp - s * vkq
            v[k * 3 + q] = s * vkp + c * vkq
        }
    }
}

// MARK: - Gaussian moments and Monge–Kantorovich transfer (E.1.3)

/// Population mean and covariance of a set of Oklab samples (E.1.3 / G.6).
package struct GaussianMoments: Sendable, Equatable {
    package let mean: Vec3
    package let covariance: Mat3

    package init(mean: Vec3, covariance: Mat3) {
        self.mean = mean
        self.covariance = covariance
    }

    /// Population moments with equal keyframe weighting: each keyframe contributes `1/K` of the weight,
    /// split equally among its samples. Two-pass (mean, then centered second moment).
    package init(keyframes: [[Vec3]]) throws {
        let frames = keyframes.filter { !$0.isEmpty }
        guard !frames.isEmpty else { throw AutoColorError.invalidConfiguration("moments require at least one sample") }
        let k = Double(frames.count)
        let m = frames.reduce(Vec3.zero) { acc, f in acc + f.reduce(Vec3.zero, +) / Double(f.count) } / k
        var cov = Mat3()
        for f in frames {
            var c = Mat3()
            for x in f {
                let d = x - m
                c += Mat3(columns: (d * d.x, d * d.y, d * d.z))
            }
            cov += c * (1 / (Double(f.count) * k))
        }
        guard m.isFinite, cov.rowMajorValues.allSatisfy(\.isFinite) else {
            throw AutoColorError.invalidConfiguration("moments contain non-finite values")
        }
        mean = m
        covariance = cov
    }

    package init(samples: [Vec3]) throws { try self.init(keyframes: [samples]) }
}

/// Oklab Monge–Kantorovich linear transfer `x' = A (x − μ_s) + μ_r` (E.1.3), with
/// `A = Σs'^{-1/2} (Σs'^{1/2} Σr' Σs'^{1/2})^{1/2} Σs'^{-1/2}` and `Σ' = Σ + 1e-4 I`.
package struct MongeKantorovichTransfer: Sendable, Equatable {
    /// Covariance regularization added to both covariances (E.1.3).
    package static let regularization = 1e-4

    package let matrix: Mat3
    package let sourceMean: Vec3
    package let referenceMean: Vec3

    package init(source: GaussianMoments, reference: GaussianMoments) {
        let reg = Mat3(diagonal: Vec3(repeating: Self.regularization))
        let s = SymmetricEigen3(source.covariance + reg)
        let sHalf = s.function { $0.squareRoot() }
        let sInvHalf = s.function { 1 / $0.squareRoot() }
        let inner = SymmetricEigen3(sHalf * (reference.covariance + reg) * sHalf).function { $0.squareRoot() }
        matrix = sInvHalf * inner * sInvHalf
        sourceMean = source.mean
        referenceMean = reference.mean
    }

    /// Translation `t` such that `x' = A x + t`.
    package var translation: Vec3 { referenceMean - matrix * sourceMean }

    package func apply(_ x: Vec3) -> Vec3 { matrix * (x - sourceMean) + referenceMean }
}

// MARK: - G.6 reference primary projection

/// Strategy 1 reference matching (E.1.3, G.6 "Reference primary fitting"). Pure and stateless.
///
/// Source/reference inputs are linear-DWG proxy pixels (diffuse white = 1). Moments are computed in
/// scene Oklab over all proxy pixels with equal keyframe weighting; the primary projection minimizes
/// `mean ||Oklab(decodeDI(PrimaryGrade(p))) − x'(p)||² / 0.05²` over 512 stratified samples with the
/// shared probe coordinate descent (exactly 20 sweeps, early stopping disabled).
package struct ReferenceMatcher: Sendable {
    package static let sampleCount = 512
    package static let sweeps = 20
    package static let coordinates: [OptimizationCoordinate] = [.exposure, .contrast, .temperature, .tint, .saturation]
    package static let steps: [Double] = [0.25, 0.08, 0.10, 0.08, 0.10]
    package static let objectiveScale = 0.05

    package struct Result: Sendable {
        /// Fitted parameters (baseline with the five projected coordinates replaced).
        package var parameters: GradeParameters
        /// `sqrt(MSE)` in Oklab at the fitted parameters.
        package var residualRMSE: Double
        package var transfer: MongeKantorovichTransfer
        package var evaluations: Int
        /// True when the fit was non-finite and the baseline was retained (G.6).
        package var retainedBaseline: Bool
    }

    package init() {}

    /// Fits primaries so the graded source approximates the Monge–Kantorovich target.
    /// - Parameters:
    ///   - source: keyframe proxies of the shot, in time order (linear DWG).
    ///   - reference: reference proxy (the reference midpoint proxy, linear DWG).
    ///   - baseline: conservative baseline to start from (non-projected controls stay fixed).
    ///   - bounds: confidence-scaled trust bounds for `coordinates` (e.g. `IterativeRefinementStrategy.trustBounds`);
    ///     `nil` uses the global A.4 bounds.
    package func fit(source: [[SIMD3<Float>]], reference: [SIMD3<Float>], baseline: GradeParameters = .identity,
                     bounds: (lower: [Double], upper: [Double])? = nil) throws -> Result {
        let coords = Self.coordinates
        let (lo, hi) = bounds ?? (coords.map(\.bounds.lowerBound), coords.map(\.bounds.upperBound))
        guard lo.count == coords.count, hi.count == coords.count, zip(lo, hi).allSatisfy({ $0 <= $1 }) else {
            throw AutoColorError.invalidConfiguration("reference fit bounds must cover \(coords.count) coordinates")
        }
        try baseline.validate()
        let linearSource = source.map { $0.map { SIMD3<Double>($0) } }
        let transfer = try Self.transfer(source: linearSource, reference: reference.map { SIMD3<Double>($0) })
        let samples = StratifiedSampler.select(linearSource, count: Self.sampleCount)
        let targets = samples.map { transfer.apply(Oklab.fromDWG($0)) }
        func params(_ x: [Double]) -> GradeParameters { zip(coords, x).reduce(baseline) { $1.0.set($0, $1.1) } }
        var cd = CoordinateDescent(steps: Self.steps, lower: lo, upper: hi, budget: 1 + 2 * coords.count * Self.sweeps)
        cd.earlyStopping = false
        cd.fixedSweeps = Self.sweeps
        let r = cd.minimize(start: coords.map { $0.get(baseline) }) {
            Self.meanSquaredError(params($0), samples: samples, targets: targets) / (Self.objectiveScale * Self.objectiveScale)
        }
        let fitted = params(r.point)
        let mse = Self.meanSquaredError(fitted, samples: samples, targets: targets)
        guard r.loss.isFinite, mse.isFinite, fitted.allFinite else {
            let base = Self.meanSquaredError(baseline, samples: samples, targets: targets)
            return Result(parameters: baseline, residualRMSE: base.squareRoot(), transfer: transfer,
                          evaluations: r.evaluations, retainedBaseline: true)
        }
        return Result(parameters: fitted, residualRMSE: mse.squareRoot(), transfer: transfer,
                      evaluations: r.evaluations, retainedBaseline: false)
    }

    /// Monge–Kantorovich transfer between scene-Oklab moments of linear-DWG source keyframes and reference.
    package static func transfer(source: [[Vec3]], reference: [Vec3]) throws -> MongeKantorovichTransfer {
        let s = try GaussianMoments(keyframes: source.map { $0.map(Oklab.fromDWG) })
        let r = try GaussianMoments(samples: reference.map(Oklab.fromDWG))
        return MongeKantorovichTransfer(source: s, reference: r)
    }

    /// `mean ||Oklab(decodeDI(PrimaryGrade(p)(x))) − target||²`.
    package static func meanSquaredError(_ p: GradeParameters, samples: [Vec3], targets: [Vec3]) -> Double {
        let grade = PrimaryGrade(p)
        var acc = 0.0
        for (x, t) in zip(samples, targets) {
            let lab = Oklab.fromDWG(PrimaryGrade.decodeDI(grade.applyToDI(x)))
            acc += simd_length_squared(lab - t)
        }
        return acc / Double(max(samples.count, 1))
    }
}

private extension SIMD3 where Scalar == Double {
    var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite }
}
