@testable import AutoColorCore
import Foundation
import simd
import Testing

@Suite("A.1/A.3/A.5 color math")
struct ColorMathTests {
    @Test("Every D65 gamut maps white to DWG white", arguments: ColorPrimaries.allCases)
    func whitePreserved(p: ColorPrimaries) {
        let w = ColorMatrices.toDWG(p) * SIMD3<Double>(1, 1, 1)
        #expect(simd_length(w - SIMD3(1, 1, 1)) < 2e-3)
        let back = ColorMatrices.fromDWG(p) * ColorMatrices.toDWG(p)
        #expect(simd_length(back * SIMD3(0.3, 0.5, 0.7) - SIMD3(0.3, 0.5, 0.7)) < 1e-6)
    }

    @Test("Published matrices are inverse pairs")
    func inversePairs() {
        for p in ColorPrimaries.allCases {
            let m = ColorMatrices.rgbToXYZ(p) * ColorMatrices.xyzToRGB(p)
            for i in 0..<3 { for j in 0..<3 { #expect(abs(m[i][j] - (i == j ? 1 : 0)) < 1e-6) } }
        }
        #expect(abs(ColorMatrices.dwgY.sum() - 1) < 1e-6)
    }

    @Test("DWG luminance row and Y weights")
    func yWeights() {
        #expect(simd_length(ColorMatrices.yWeights(.dwg) - ColorMatrices.dwgY) < 1e-12)
        #expect(simd_length(ColorMatrices.yWeights(.rec2020) - ColorMatrices.rec2020Y) < 1e-12)
    }

    @Test("Oklab white, grey and round trip")
    func oklab() {
        let w = Oklab.fromDWG(SIMD3(1, 1, 1))
        #expect(abs(w.x - 1) < 1e-3 && abs(w.y) < 1e-3 && abs(w.z) < 1e-3)
        for v in [SIMD3<Double>(0.2, 0.5, 0.1), SIMD3(-0.05, 0.3, 0.9), SIMD3(2, 1, 0.5)] {
            #expect(simd_length(Oklab.toDWG(Oklab.fromDWG(v)) - v) < 1e-6) // F.1 Core tolerance
            #expect(simd_length(Oklab.toXYZ(Oklab.fromXYZ(v)) - v) < 1e-6)
        }
    }

    @Test("White balance identity and direction")
    func whiteBalance() {
        #expect(WhiteBalance.matrix(temperature: 0, tint: 0) == matrix_identity_double3x3)
        #expect(abs(WhiteBalance.sourceCCT(temperature: -1) - 4000) < 1e-6)
        #expect(abs(WhiteBalance.sourceCCT(temperature: 1) - 10000) < 1e-6)
        #expect(abs(WhiteBalance.sourceCCT(temperature: 0) - 6504) < 1e-6)
        let warm = WhiteBalance.matrix(temperature: 0.5, tint: 0) * SIMD3<Double>(0.5, 0.5, 0.5)
        #expect(warm.x > warm.z, "positive temperature warms")
        let cool = WhiteBalance.matrix(temperature: -0.5, tint: 0) * SIMD3<Double>(0.5, 0.5, 0.5)
        #expect(cool.x < cool.z)
        for (t, n) in [(1.0, 1.0), (-1.0, -1.0), (1.0, -1.0), (-1.0, 1.0), (0.0, 1.0)] {
            let m = WhiteBalance.matrix(temperature: t, tint: n)
            #expect(m.determinant.isFinite && m.determinant > 0)
        }
        // Near-zero temperature is continuous with identity.
        let tiny = WhiteBalance.matrix(temperature: 1e-6, tint: 0) * SIMD3<Double>(1, 1, 1)
        #expect(simd_length(tiny - SIMD3(1, 1, 1)) < 1e-3)
    }

    @Test("A.3 HLG 75% maps to reference white")
    func hlgInput() throws {
        let t = try InputTransform(profile: .rec2020HLG, normalization: InputNormalization())
        let w = t.toLinearDWG(SIMD3(repeating: 0.75))
        #expect(abs((ColorMatrices.dwgY * w).sum() - 1.0) < 2e-3)
        let pq = try InputTransform(profile: .rec2020PQ, normalization: InputNormalization())
        let y = pq.toLinearDWG(SIMD3(repeating: Transfer.encodePQNits(203)))
        #expect(abs((ColorMatrices.dwgY * y).sum() - 1.0) < 1e-4)
        let sdr = try InputTransform(profile: .rec709SDR, normalization: InputNormalization())
        #expect(abs((ColorMatrices.dwgY * sdr.toLinearDWG(SIMD3(repeating: 1))).sum() - 1) < 1e-4)
    }

    @Test("SplitMix64 reference output and uniform range")
    func splitMix() {
        var r = SplitMix64(seed: 0)
        #expect(r.next() == 0xE220_A839_7B1D_CDAF)
        var g = SplitMix64(seed: 0x5A17_C010_7E57_0001)
        for _ in 0..<1000 {
            let u = g.nextUniform()
            #expect(u > 0 && u < 1)
        }
        let d = g.nextDirection()
        #expect(abs(simd_length(d) - 1) < 1e-12)
    }

    @Test("Scalar helpers")
    func scalars() {
        #expect(ScalarMath.smoothstep(0, 1, -1) == 0)
        #expect(ScalarMath.smoothstep(0, 1, 2) == 1)
        #expect(ScalarMath.smoothstep(0, 1, 0.5) == 0.5)
        #expect(ScalarMath.median([3, 1, 2, 4]) == 2.5)
        #expect(ScalarMath.median([]) == nil)
        #expect(ScalarMath.orderStatistic(sorted: [1, 2, 3, 4], q: 0.5) == 2)
        #expect(ScalarMath.orderStatistic(sorted: [1, 2, 3, 4], q: 0) == 1)
        #expect(ScalarMath.orderStatistic(sorted: [], q: 0.5) == nil)
        #expect(Mat3(rowMajor: [[1, 2, 3], [4, 5, 6], [7, 8, 10]]).rowMajorValues == [1, 2, 3, 4, 5, 6, 7, 8, 10])
    }

    @Test("YCbCr quantization vectors (C.2)")
    func ycbcr() {
        #expect(YCbCr.quantize10(SIMD3(0, 0, 0), range: .video) == SIMD3(64, 512, 512))
        #expect(YCbCr.quantize10(SIMD3(1, 0.5, -0.5), range: .video) == SIMD3(940, 960, 64))
        #expect(YCbCr.quantize10(SIMD3(1, 0.5, -0.5), range: .full) == SIMD3(1023, 1023, 1))
        #expect(YCbCr.quantize8(SIMD3(0, 0, 0), range: .video) == SIMD3(16, 128, 128))
        #expect(YCbCr.quantize8(SIMD3(1, 0, 0), range: .full) == SIMD3(255, 128, 128))
        for m in [YCbCrMatrix.bt709, .bt2020NCL] {
            let rgb = SIMD3<Double>(0.2, 0.6, 0.9)
            #expect(simd_length(YCbCr.toRGB(YCbCr.fromRGB(rgb, matrix: m), matrix: m) - rgb) < 1e-12)
        }
        let d = YCbCr.dequantize10(SIMD3(940, 512, 512), range: .video)
        #expect(abs(d.x - 1) < 1e-12 && d.y == 0)
        #expect(YCbCr.dequantize10(SIMD3(1023, 512, 512), range: .full).x == 1)
    }
}
