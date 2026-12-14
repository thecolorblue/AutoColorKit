@testable import AutoColorCore
@testable import AutoColorStrategies
import AutoColorTestSupport
import Foundation
import simd
import Testing

// MARK: - Golden loading

/// Mirrors `Tools/conformance/generate_solver_goldens.py` output.
struct SolverGoldens: Decodable {
    struct JacobiCase: Decodable {
        var matrix: [[Double]]
        var eigenvalues: [Double]
        var eigenvectorColumns: [[Double]]
    }

    struct MKCase: Decodable {
        var source: [[Double]]
        var reference: [[Double]]
        var matrix: [[Double]]
        var translation: [Double]
    }

    struct SlicedOTCase: Decodable {
        var source: [[Double]]
        var reference: [[Double]]
        var lutSize: Int
        var splitmixFirstOutputs: [String]
        var sourceIndices: [Int]
        var referenceIndices: [Int]
        var directions: [[Double]]
        var firstStepDisplacement: [[Double]]
        var firstIterationDisplacement: [[Double]]
        var finalDisplacement: [[Double]]
        var finalDisplacementMean: [Double]
        var tableStride: Int
        var tableNodes: [[Double]]
        var clampedFraction: Double
    }

    var jacobi: [JacobiCase]
    var mongeKantorovich: MKCase
    var slicedOT: SlicedOTCase

    static func load() throws -> SolverGoldens {
        let url = try #require(Bundle.module.url(forResource: "solver_goldens", withExtension: "json", subdirectory: "Golden"))
        return try JSONDecoder().decode(SolverGoldens.self, from: Data(contentsOf: url))
    }
}

private func vec(_ a: [Double]) -> Vec3 { Vec3(a[0], a[1], a[2]) }
private func maxAbs(_ a: Vec3, _ b: Vec3) -> Double { simd_reduce_max(simd_abs(a - b)) }
private func maxAbs(_ a: Mat3, _ b: Mat3) -> Double {
    zip(a.rowMajorValues, b.rowMajorValues).map { abs($0 - $1) }.max() ?? 0
}

/// Deterministic Oklab-ish cloud from SplitMix64 (test-only fixture).
private func cloud(_ seed: UInt64, count: Int, center: Vec3, spread: Vec3) -> [Vec3] {
    var rng = SplitMix64(seed: seed)
    return (0..<count).map { _ in center + spread * Vec3(rng.nextUniform() - 0.5, rng.nextUniform() - 0.5, rng.nextUniform() - 0.5) }
}

private func linear(_ img: [SIMD3<Float>]) -> [SIMD3<Double>] { img.map { SIMD3<Double>($0) } }

/// Chart proxy plus a warm/green color-shifted twin rendered through the primary grade (F.2 Fixture 6 intent).
private let shiftedPair: (source: [SIMD3<Double>], reference: [SIMD3<Double>]) = {
    let src = linear(Fixtures.proxy(from: Fixtures.chart(), width: 320, height: 180))
    var p = GradeParameters.identity
    p.temperature = 0.3
    p.tint = -0.2
    p.saturation = 1.2
    let g = PrimaryGrade(p)
    return (src, src.map { PrimaryGrade.decodeDI(g.applyToDI($0)) })
}()

private let shiftedResult: SlicedOTLUTSynthesizer.Result = {
    try! SlicedOTLUTSynthesizer().synthesize(source: shiftedPair.source, reference: shiftedPair.reference, lutSize: 17)
}()

/// Parent suite so `swift test --filter ReferenceMatchingTests` selects every P2 solver test.
@Suite("Reference matching & Sliced-OT (P2)")
struct ReferenceMatchingTests {}

// MARK: - Jacobi

extension ReferenceMatchingTests {
@Suite("G.6 symmetric Jacobi eigendecomposition")
struct JacobiTests {
    private func checkDecomposition(_ m: Mat3, tolerance: Double = 1e-10) {
        let e = SymmetricEigen3(m)
        #expect(e.values.x <= e.values.y && e.values.y <= e.values.z)
        for i in 0..<3 {
            let v = e.vectors[i]
            #expect(maxAbs(m * v, e.values[i] * v) < tolerance)
        }
        #expect(maxAbs(e.vectors.transpose * e.vectors, Mat3(diagonal: Vec3(repeating: 1))) < tolerance)
    }

    @Test("Known 2×2 block plus diagonal: eigenvalues 2, (7 ± √5)/2")
    func knownMatrix() {
        let m = Mat3(rowMajor: [[4, 1, 0], [1, 3, 0], [0, 0, 2]])
        let e = SymmetricEigen3(m)
        let s5 = 5.0.squareRoot()
        #expect(maxAbs(e.values, Vec3(2, (7 - s5) / 2, (7 + s5) / 2)) < 1e-12)
        #expect(abs(abs(e.vectors[0].z) - 1) < 1e-12)
        checkDecomposition(m)
    }

    @Test("Diagonal, repeated, indefinite and random SPD matrices satisfy A·v = λ·v to 1e-10")
    func generalMatrices() {
        let diagonal = Mat3(diagonal: Vec3(3, 1, 2))
        let e = SymmetricEigen3(diagonal)
        #expect(e.values == Vec3(1, 2, 3))
        #expect(e.rotations == 0)
        checkDecomposition(Mat3(rowMajor: [[3, 0, 0], [0, 3, 0], [0, 0, 1]]))
        checkDecomposition(Mat3(rowMajor: [[1, 2, 3], [2, -4, 5], [3, 5, -6]]))
        var rng = SplitMix64(seed: 0x00C0_FFEE)
        for _ in 0..<20 {
            let b = Mat3(rowMajor: (0..<3).map { _ in (0..<3).map { _ in rng.nextUniform() - 0.5 } })
            checkDecomposition(b * b.transpose + Mat3(diagonal: Vec3(repeating: 1e-6)))
        }
    }

    @Test("Matrix functions floor eigenvalues at 1e-8")
    func matrixFunction() {
        let m = Mat3(rowMajor: [[2, -1, 0.5], [-1, 2, -1], [0.5, -1, 2]])
        let r = SymmetricEigen3(m).function { $0.squareRoot() }
        #expect(maxAbs(r * r, m) < 1e-12)
        let singular = SymmetricEigen3(Mat3(diagonal: Vec3(0, 1, 4))).function { $0.squareRoot() }
        #expect(abs(singular[0][0] - 1e-4) < 1e-16)
    }
}
}

// MARK: - Monge–Kantorovich

extension ReferenceMatchingTests {
@Suite("E.1.3 Oklab Monge–Kantorovich transfer")
struct MongeKantorovichTests {
    @Test("Maps source mean/covariance to reference mean/covariance (regularized) to 1e-6")
    func mapsMoments() throws {
        let src = cloud(1, count: 500, center: Vec3(0.55, 0.01, -0.02), spread: Vec3(0.4, 0.08, 0.05))
        let ref = cloud(2, count: 400, center: Vec3(0.62, 0.03, 0.01), spread: Vec3(0.3, 0.12, 0.04))
        let ms = try GaussianMoments(samples: src), mr = try GaussianMoments(samples: ref)
        let t = MongeKantorovichTransfer(source: ms, reference: mr)
        let mapped = try GaussianMoments(samples: src.map(t.apply))
        #expect(maxAbs(mapped.mean, mr.mean) < 1e-6)
        let reg = Mat3(diagonal: Vec3(repeating: MongeKantorovichTransfer.regularization))
        #expect(maxAbs(t.matrix * (ms.covariance + reg) * t.matrix.transpose, mr.covariance + reg) < 1e-6)
        #expect(maxAbs(mapped.covariance + t.matrix * reg * t.matrix.transpose, mr.covariance + reg) < 1e-6)
        #expect(maxAbs(t.matrix, t.matrix.transpose) < 1e-10)
        #expect(maxAbs(t.apply(Vec3(0.3, 0.1, -0.1)), t.matrix * Vec3(0.3, 0.1, -0.1) + t.translation) < 1e-12)
    }

    @Test("Identical distributions give A = I")
    func identity() throws {
        let src = cloud(3, count: 200, center: Vec3(0.5, 0, 0), spread: Vec3(0.2, 0.1, 0.1))
        let m = try GaussianMoments(samples: src)
        let t = MongeKantorovichTransfer(source: m, reference: m)
        // G.6 skips off-diagonals below an *absolute* 1e-12, so for covariances of order 1e-3 the inner
        // matrix square root is only resolved to ~1e-7 relative; A = I holds to that precision.
        #expect(maxAbs(t.matrix, Mat3(diagonal: Vec3(repeating: 1))) < 1e-6)
    }

    @Test("Equal keyframe weighting and empty input")
    func keyframeWeighting() throws {
        let m = try GaussianMoments(keyframes: [[Vec3(0, 0, 0)], [Vec3(1, 1, 1), Vec3(1, 1, 1), Vec3(1, 1, 1)]])
        #expect(maxAbs(m.mean, Vec3(repeating: 0.5)) < 1e-15)
        #expect(throws: AutoColorError.self) { try GaussianMoments(keyframes: [[]]) }
    }
}
}

// MARK: - G.6 primary projection

extension ReferenceMatchingTests {
@Suite("G.6 reference primary projection")
struct ReferenceProjectionTests {
    @Test("Recovers a known exposure/temperature shift on the synthetic chart")
    func recoversShift() throws {
        let chart = Fixtures.proxy(from: Fixtures.chart(), width: 320, height: 180)
        var truth = GradeParameters.identity
        truth.exposure = 0.5
        truth.temperature = 0.2
        let g = PrimaryGrade(truth)
        let reference = chart.map { PrimaryGrade.decodeDI(g.applyToDI(SIMD3<Double>($0))).float }
        let r = try ReferenceMatcher().fit(source: [chart], reference: reference)
        #expect(abs(Double(r.parameters.exposure) - 0.5) <= 0.1)
        #expect(abs(Double(r.parameters.temperature) - 0.2) <= 0.1)
        #expect(abs(Double(r.parameters.contrast) - 1) <= 0.1)
        #expect(r.evaluations == 1 + 2 * 5 * 20)
        #expect(!r.retainedBaseline)
        let identityRMSE = ReferenceMatcher.meanSquaredError(
            .identity, samples: StratifiedSampler.select([chart.map { SIMD3<Double>($0) }], count: 512),
            targets: StratifiedSampler.select([chart.map { r.transfer.apply(Oklab.fromDWG(SIMD3<Double>($0))) }], count: 512)).squareRoot()
        #expect(r.residualRMSE < 0.25 * identityRMSE)
    }

    @Test("Stratified indices follow floor((i+0.5)·N/k) and repeat for small images")
    func indices() {
        #expect(StratifiedSampler.indices(count: 4, pixelCount: 8) == [1, 3, 5, 7])
        #expect(StratifiedSampler.indices(count: 4, pixelCount: 2) == [0, 0, 1, 1])
    }

    @Test("Rejects malformed bounds")
    func bounds() {
        let chart = Fixtures.proxy(from: Fixtures.chart(), width: 320, height: 180)
        #expect(throws: AutoColorError.self) {
            try ReferenceMatcher().fit(source: [chart], reference: chart, bounds: (lower: [0], upper: [1]))
        }
    }
}
}

// MARK: - G.7 Sliced-OT residual LUT

extension ReferenceMatchingTests {
@Suite("G.7 Sliced-OT residual LUT synthesis")
struct SlicedOTTests {
    @Test("Deterministic: identical inputs give identical LUT bytes")
    func determinism() throws {
        let again = try SlicedOTLUTSynthesizer().synthesize(source: shiftedPair.source, reference: shiftedPair.reference, lutSize: 17)
        #expect(again.candidateLUT.table == shiftedResult.candidateLUT.table)
        #expect(again.clampedFraction == shiftedResult.clampedFraction)
    }

    @Test("Boundary nodes are exact identity")
    func boundaryIdentity() {
        let lut = shiftedResult.candidateLUT
        let n = lut.size
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n where [r, g, b].contains(0) || [r, g, b].contains(n - 1) {
                    #expect(lut.table[r + n * (g + n * b)] == SlicedOTLUTSynthesizer.nodeDI(r, g, b, size: n).float)
                }
            }
        }
    }

    @Test("Reduces sliced-Wasserstein distance by >= 40% on a color-shifted pair (F.2 Fixture 6 intent)")
    func reducesDistance() {
        let r = shiftedResult
        #expect(r.lut != nil)
        #expect(r.clampedFraction <= SlicedOTLUTSynthesizer.maxClampedFraction)
        #expect(r.slicedWassersteinTransported < r.slicedWassersteinBefore)
        #expect(r.slicedWassersteinAfter <= 0.6 * r.slicedWassersteinBefore,
                "before \(r.slicedWassersteinBefore) after \(r.slicedWassersteinAfter)")
    }

    @Test("Invalid sizes and inputs throw; descriptor follows G.7/H.4")
    func validation() throws {
        let s = SlicedOTLUTSynthesizer()
        #expect(throws: AutoColorError.self) { try s.synthesize(source: [.one], reference: [.one], lutSize: 16) }
        #expect(throws: AutoColorError.self) { try s.synthesize(source: [], reference: [.one], lutSize: 17) }
        #expect(throws: AutoColorError.self) { try s.synthesize(source: [SIMD3(.nan, 0, 0)], reference: [.one], lutSize: 17) }
        let fp = String(repeating: "a", count: 64)
        let d = SlicedOTLUTSynthesizer.descriptor(fingerprint: fp, size: 17)
        #expect(d.id == ResidualFingerprint.residualID(fingerprint: fp))
        #expect(d.placement == .postPrimaryLook && d.outOfDomainBehavior == .preserveInput && d.intensity == 1)
        try d.validate()
    }

    @Test("Extreme shift exceeding the 1% clamp budget reports residualDomainFailure")
    func domainFailure() throws {
        let src = (0..<64).map { i in SIMD3<Double>(repeating: 0.01 + 0.5 * Double(i) / 63) }
        let ref = src.map { SIMD3<Double>($0.x * 60, $0.y * 0.001, $0.z * 60) }
        let r = try SlicedOTLUTSynthesizer().synthesize(source: src, reference: ref, lutSize: 17)
        #expect(r.clampedFraction > SlicedOTLUTSynthesizer.maxClampedFraction)
        #expect(r.domainFailure && r.lut == nil)
        #expect(r.diagnostics.map(\.code) == ["residualDomainFailure"])
        #expect(shiftedResult.diagnostics.isEmpty)
    }
}
}

// MARK: - Python conformance goldens

extension ReferenceMatchingTests {
@Suite("Solver goldens (Tools/conformance/generate_solver_goldens.py)")
struct SolverGoldenTests {
    @Test("Jacobi eigenpairs match the NumPy oracle")
    func jacobi() throws {
        for c in try SolverGoldens.load().jacobi {
            let e = SymmetricEigen3(Mat3(rowMajor: c.matrix))
            #expect(maxAbs(e.values, vec(c.eigenvalues)) < 1e-12)
            for i in 0..<3 { #expect(maxAbs(e.vectors[i], vec(c.eigenvectorColumns[i])) < 1e-10) }
        }
    }

    @Test("Monge–Kantorovich A and translation match the NumPy oracle")
    func mongeKantorovich() throws {
        let c = try SolverGoldens.load().mongeKantorovich
        let t = MongeKantorovichTransfer(source: try GaussianMoments(samples: c.source.map(vec)),
                                         reference: try GaussianMoments(samples: c.reference.map(vec)))
        #expect(maxAbs(t.matrix, Mat3(rowMajor: c.matrix)) < 1e-10)
        #expect(maxAbs(t.translation, vec(c.translation)) < 1e-10)
    }

    @Test("SplitMix64 stream, directions, sample indices and transport steps match")
    func transportSteps() throws {
        let c = try SolverGoldens.load().slicedOT
        var rng = SplitMix64(seed: SlicedOTLUTSynthesizer.seed)
        #expect((0..<4).map { _ in String(rng.next()) } == c.splitmixFirstOutputs)
        let n = SlicedOTLUTSynthesizer.sampleCount
        #expect(StratifiedSampler.indices(count: n, pixelCount: c.source.count) == c.sourceIndices)
        #expect(StratifiedSampler.indices(count: n, pixelCount: c.reference.count) == c.referenceIndices)
        let dirs = SlicedOTLUTSynthesizer.directions(iterations: SlicedOTLUTSynthesizer.iterations)
        for (d, g) in zip(dirs, c.directions) { #expect(maxAbs(d, vec(g)) < 1e-15) }
        let x0 = SlicedOTLUTSynthesizer.selectOklab(c.source.map(vec))
        let y = SlicedOTLUTSynthesizer.selectOklab(c.reference.map(vec))
        func check(_ moved: [Vec3], _ golden: [[Double]], _ tol: Double) {
            for (i, g) in golden.enumerated() { #expect(maxAbs(moved[i] - x0[i], vec(g)) < tol, "sample \(i)") }
        }
        check(SlicedOTLUTSynthesizer.transport(source: x0, reference: y, directions: Array(dirs.prefix(1))), c.firstStepDisplacement, 1e-12)
        check(SlicedOTLUTSynthesizer.transport(source: x0, reference: y, directions: Array(dirs.prefix(64))), c.firstIterationDisplacement, 1e-10)
        let moved = SlicedOTLUTSynthesizer.transport(source: x0, reference: y, directions: dirs)
        check(moved, c.finalDisplacement, 1e-8)
        let mean = zip(moved, x0).reduce(Vec3.zero) { $0 + ($1.0 - $1.1) } / Double(moved.count)
        #expect(maxAbs(mean, vec(c.finalDisplacementMean)) < 1e-10)
    }

    @Test("Final 17³ residual LUT and clamp fraction match")
    func finalLUT() throws {
        let c = try SolverGoldens.load().slicedOT
        let r = try SlicedOTLUTSynthesizer().synthesize(source: c.source.map(vec), reference: c.reference.map(vec), lutSize: c.lutSize)
        #expect(r.clampedFraction == c.clampedFraction)
        for (k, g) in c.tableNodes.enumerated() {
            let v = SIMD3<Double>(r.candidateLUT.table[k * c.tableStride])
            #expect(maxAbs(v, vec(g)) < 1e-6, "node \(k * c.tableStride)")
        }
    }
}
}
