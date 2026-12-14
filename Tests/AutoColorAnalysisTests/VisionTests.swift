@testable import AutoColorAnalysis
@testable import AutoColorCore
import CoreGraphics
import Foundation
import simd
import Testing

private let sdrOutput = try! OutputTransform(OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100,
                                                                 peakNits: 100, toneMappingMode: .filmicRolloff))

private func square(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> [SIMD2<Double>] {
    [SIMD2(x0, y0), SIMD2(x1, y0), SIMD2(x1, y1), SIMD2(x0, y1)]
}

@Suite("D.2 Vision sample geometry")
struct VisionGeometryTests {
    @Test("Box filter uses fractional area weights")
    func boxWeights() {
        let src: [Double] = [1, 2, 4]
        let out = VisionImageOps.boxFilter(width: 3, height: 1, toWidth: 2, toHeight: 1) { src[$0] }
        // [0,1.5): 1*1 + 2*0.5 over 1.5; [1.5,3): 2*0.5 + 4*1 over 1.5.
        #expect(abs(out[0] - 2.0 / 1.5) < 1e-12)
        #expect(abs(out[1] - 5.0 / 1.5) < 1e-12)
        let spans = VisionImageOps.axisSpans(source: 3, destination: 2)
        #expect(spans == [.init(first: 0, weights: [1, 0.5]), .init(first: 1, weights: [0.5, 1])])
    }

    @Test("Box filter preserves the mean and constants")
    func boxMean() {
        let (w, h) = (7, 5)
        let src = (0..<(w * h)).map { Double(($0 * 37) % 11) / 3 }
        let out = VisionImageOps.boxFilter(width: w, height: h, toWidth: 3, toHeight: 2) { src[$0] }
        let mSrc = src.reduce(0, +) / Double(src.count)
        let mOut = out.reduce(0, +) / Double(out.count)
        #expect(abs(mSrc - mOut) < 1e-12)
        let c = VisionImageOps.boxFilter(width: w, height: h, toWidth: 4, toHeight: 3) { _ in Vec3(0.25, 0.5, 0.75) }
        #expect(c.allSatisfy { simd_length($0 - Vec3(0.25, 0.5, 0.75)) < 1e-12 })
    }

    @Test("Rotation maps corners clockwise and round-trips for every orientation")
    func rotation() {
        let px = Array(0..<6) // 3×2
        let r90 = VisionImageOps.rotate(px, width: 3, height: 2, by: .rotated90)
        #expect(r90.width == 2 && r90.height == 3)
        #expect(r90.pixels == [3, 0, 4, 1, 5, 2])
        for o in VisionOrientation.allCases {
            let r = VisionImageOps.rotate(px, width: 3, height: 2, by: o)
            let back = VisionImageOps.rotate(r.pixels, width: r.width, height: r.height, by: o.inverse)
            #expect(back.pixels == px && back.width == 3 && back.height == 2)
        }
    }

    @Test("Vision sample long edge is min(maxEdge, sourceLongEdge), rotated sizes swap")
    func sampleSize() {
        #expect(VisionImageOps.visionSampleSize(width: 3840, height: 2160, orientation: .up, maxEdge: 1280) == (1280, 720))
        #expect(VisionImageOps.visionSampleSize(width: 3840, height: 2160, orientation: .rotated90, maxEdge: 1280) == (720, 1280))
        #expect(VisionImageOps.visionSampleSize(width: 640, height: 360, orientation: .up, maxEdge: 1280) == (640, 360))
        #expect(VisionImageOps.visionSampleSize(width: 1000, height: 333, orientation: .up, maxEdge: 300) == (300, 100))
        let frame = [SIMD4<Float>](repeating: SIMD4(0.2, 0.3, 0.4, 1), count: 40 * 20)
        let s = VisionSample.make(linearDWG: frame, width: 40, height: 20, orientation: .rotated270, maxEdge: 16)
        #expect(s.width == 8 && s.height == 16 && s.pixels.count == 128)
        #expect(s.pixels.allSatisfy { abs($0.y - 0.3) < 1e-6 })
    }
}

@Suite("D.4 skin mask steps")
struct SkinMaskStepTests {
    @Test("Even-odd rasterization at pixel centers fills a ring with a hole")
    func evenOdd() {
        let m = VisionImageOps.rasterizeEvenOdd([square(2, 2, 8, 8), square(4, 4, 6, 6)], width: 10, height: 10)
        #expect(m.filter { $0 }.count == 36 - 4)
        #expect(m[3 * 10 + 3] && !m[5 * 10 + 5] && !m[1 * 10 + 1])
        // Subtraction never adds a feature outside the contour.
        let f = VisionImageOps.faceMask(contour: square(2, 2, 8, 8), holes: [square(4, 4, 6, 6), square(0, 0, 1, 1)],
                                        width: 10, height: 10)
        #expect(f == m)
    }

    @Test("Disk erosion radius is ceil(0.04*faceWidth)")
    func erosion() {
        #expect(VisionImageOps.erosionRadius(faceWidth: 100) == 4)
        #expect(VisionImageOps.erosionRadius(faceWidth: 101) == 5)
        let (w, h) = (21, 21)
        let mask = VisionImageOps.rasterizeEvenOdd([square(5, 5, 16, 16)], width: w, height: h) // 11×11
        let eroded = VisionImageOps.erode(mask, width: w, height: h, radius: [Int](repeating: 2, count: w * h))
        #expect(eroded.filter { $0 }.count == 7 * 7)
        let none = VisionImageOps.erode(mask, width: w, height: h, radius: [Int](repeating: 0, count: w * h))
        #expect(none == mask)
    }

    @Test("Display-Oklab gate accepts a skin tone and rejects grey and blue")
    func gate() {
        let skin = Oklab.toDWG(Vec3(0.62, 0.05 * cos(.pi / 4) * 1.6, 0.05 * sin(.pi / 4) * 1.6))
        #expect(VisionImageOps.passesSkinGate(VisionImageOps.displayOklab(skin, output: sdrOutput)))
        #expect(!VisionImageOps.passesSkinGate(VisionImageOps.displayOklab(Vec3(repeating: 0.18), output: sdrOutput)))
        let blue = Oklab.toDWG(Vec3(0.5, -0.03, -0.12))
        #expect(!VisionImageOps.passesSkinGate(VisionImageOps.displayOklab(blue, output: sdrOutput)))
        #expect(!VisionImageOps.passesSkinGate(Vec3(0.95, 0.05, 0.05))) // too bright
    }

    @Test("Proxy mask box-averages to 256×144 and thresholds at >= 0.5")
    func proxyThreshold() {
        let (w, h) = (512, 288)
        // Columns < 256: 2 of 4 per 2×2 cell (0.5 → set). Columns >= 256: 1 of 4 (0.25 → clear).
        let mask = (0..<(w * h)).map { i -> Bool in
            let x = i % w, y = i / w
            return x < 256 ? x % 2 == 0 : (x % 2 == 0 && y % 2 == 0)
        }
        let p = VisionImageOps.proxyMask(mask, width: w, height: h, orientation: .up)
        #expect(p.count == 256 * 144)
        #expect((0..<144).allSatisfy { y in (0..<128).allSatisfy { p[y * 256 + $0] == 1 } })
        #expect((0..<144).allSatisfy { y in (128..<256).allSatisfy { p[y * 256 + $0] == 0 } })
        // Rotated sample: left column band in display maps back to the bottom rows in stored orientation.
        let rot = (0..<(h * w)).map { $0 % h < h / 2 } // display 288×512 (rotated90 of 512×288)
        let pr = VisionImageOps.proxyMask(rot, width: h, height: w, orientation: .rotated90)
        #expect(pr[0] == 0 && pr[143 * 256] == 1)
    }

    @Test("Synthetic face builds a mask with confidence = passing/polygon * meanFaceConfidence")
    func builder() {
        let (w, h) = (512, 288)
        let face = DetectedFace(confidence: 0.9, box: CGRect(x: 100, y: 50, width: 200, height: 200),
                                contour: square(100, 50, 300, 250), holes: [square(150, 100, 250, 150)])
        let gate = (0..<(w * h)).map { $0 % w < 200 } // half the face passes
        let r = SkinMaskBuilder.build(faces: [face], gate: gate, width: w, height: h, orientation: .up)
        // Radius 8: eroded square 184×184 minus hole dilated by 8 (116×66 → disk-rounded corners).
        #expect(r.disabledReason == nil)
        #expect(r.polygonPixels > 0 && r.passingPixels < r.polygonPixels)
        #expect(abs(Double(r.confidence) - Double(r.passingPixels) / Double(r.polygonPixels) * 0.9) < 1e-6)
        #expect(r.mask.filter { $0 == 1 }.count >= 40)
        let weak = DetectedFace(confidence: 0.59, box: face.box, contour: face.contour, holes: [])
        let d = SkinMaskBuilder.build(faces: [weak], gate: gate, width: w, height: h, orientation: .up)
        #expect(d.disabledReason != nil && d.mask.allSatisfy { $0 == 0 } && d.confidence == 0)
        let grey = SkinMaskBuilder.build(faces: [face], gate: [Bool](repeating: false, count: w * h),
                                         width: w, height: h, orientation: .up)
        #expect(grey.disabledReason != nil && grey.mask.allSatisfy { $0 == 0 })
    }
}

@Suite("D.4 scene labels and Vision")
struct VisionLabelTests {
    @Test("Exact case-sensitive mapping with weights and max confidence")
    func mapping() {
        let table = SceneLabelTable.planD4
        #expect(table.allIdentifiers.count == 19)
        let p = table.priors(from: [("night", 0.4), ("dark", 0.7), ("Night", 0.99), ("concert", 0.5),
                                    ("snow", 1.0), ("nightclub_interior", 0.9)])
        #expect(abs(p.darknessIntent - 0.7) < 1e-6)
        #expect(abs(p.coloredLightIntent - 0.5) < 1e-6)
        #expect(abs(p.highKeyIntent - 0.8) < 1e-6)
        #expect(p.exposureEvidenceConfidence == 0 && p.illuminantEvidenceConfidence == 0)
    }

    @Test("Unsupported table labels are dropped with one unknownVisionLabel")
    func unknownOnce() {
        let supported: Set<String> = ["night", "concert", "snow", "sky"]
        let r = SceneLabelTable.planD4.resolve(supported: supported)
        #expect(r.diagnostics.count == 1 && r.diagnostics[0].code == "unknownVisionLabel")
        #expect(r.droppedIdentifiers.count == 15)
        #expect(Set(r.table.allIdentifiers) == supported)
        let p = r.table.priors(from: [("dark", 1.0), ("night", 0.3)])
        #expect(abs(p.darknessIntent - 0.3) < 1e-6)
        #expect(SceneLabelTable.planD4.resolve(supported: Set(SceneLabelTable.planD4.allIdentifiers)).diagnostics.isEmpty)
        #expect(SceneLabelTable.planD4.resolve(supported: nil).diagnostics.count == 1)
        let analyzer = VisionSemanticAnalyzer(maxEdge: 64, output: sdrOutput, supportedIdentifiers: supported)
        #expect(analyzer.analysisDiagnostics.count == 1)
    }

    @Test("Host taxonomy intersection (recorded for the phase report)")
    func hostIntersection() {
        let analyzer = VisionSemanticAnalyzer(maxEdge: 64, output: sdrOutput)
        let kept = analyzer.labels.table.allIdentifiers
        print("D.4 host label intersection kept=\(kept) dropped=\(analyzer.labels.droppedIdentifiers)")
        #expect(kept.count + analyzer.labels.droppedIdentifiers.count == 19)
        #expect(analyzer.analysisDiagnostics.count <= 1)
    }

    @Test("End-to-end Vision on a synthetic faceless frame disables the skin mask")
    func endToEnd() {
        let (w, h) = (320, 180)
        let frame = (0..<(w * h)).map { i -> SIMD4<Float> in
            let t = Float(i % w) / Float(w)
            return SIMD4(0.05 + 0.3 * t, 0.12, 0.3 - 0.2 * t, 1)
        }
        let analyzer = VisionSemanticAnalyzer(maxEdge: 256, output: sdrOutput)
        let r = analyzer.analyze(linearDWG: frame, width: w, height: h, orientation: .rotated90, shotID: 2, time: 1.5)
        #expect(r.skinMask.count == 256 * 144 && r.skinMask.allSatisfy { $0 == 0 })
        #expect(r.skinMaskConfidence == 0)
        #expect(r.diagnostics.contains { $0.code == "skinMaskDisabled" && $0.shotID == 2 })
        if let rev = r.visionRevision { #expect(rev > 0) }
        for v in [r.priors.darknessIntent, r.priors.coloredLightIntent, r.priors.highKeyIntent] {
            #expect(v >= 0 && v <= 1)
        }
    }
}
