import AutoColorCore
import CoreGraphics
import Foundation
import simd
import Vision

/// D.2 Vision sample: display-oriented, aspect-preserving, box-filtered linear DWG.
package struct VisionSample: Sendable {
    /// Row-major linear DWG in display orientation.
    package var pixels: [Vec3]
    package var width: Int
    package var height: Int
    /// Rotation applied from stored to display orientation.
    package var orientation: VisionOrientation

    /// Builds the D.2 Vision sample: box-filter the stored frame to the (pre-rotation) sample size, then rotate.
    /// A pure 90° rotation is a pixel permutation, so filtering before rotating equals filtering after it.
    package static func make(linearDWG: [SIMD4<Float>], width: Int, height: Int,
                             orientation: VisionOrientation, maxEdge: Int) -> VisionSample {
        precondition(linearDWG.count == width * height, "frame size mismatch")
        let display = VisionImageOps.visionSampleSize(width: width, height: height, orientation: orientation, maxEdge: maxEdge)
        let (sw, sh) = orientation.swapsAxes ? (display.height, display.width) : (display.width, display.height)
        let stored = VisionImageOps.boxFilter(width: width, height: height, toWidth: sw, toHeight: sh) { i -> Vec3 in
            let p = linearDWG[i]
            return Vec3(Double(p.x), Double(p.y), Double(p.z))
        }
        let r = VisionImageOps.rotate(stored, width: sw, height: sh, by: orientation)
        return VisionSample(pixels: r.pixels, width: r.width, height: r.height, orientation: orientation)
    }
}

/// Identity-primary output rendering of a Vision sample (D.4 step 4): 8-bit display sRGB for Vision and the
/// per-pixel display-Oklab skin gate.
package struct VisionRender: Sendable {
    /// RGBX 8-bit display sRGB, row-major.
    package var rgba8: [UInt8]
    package var gate: [Bool]

    package static func make(_ sample: VisionSample, output: OutputTransform) -> VisionRender {
        let toXYZ = ColorMatrices.rgbToXYZ(.dwg)
        let xyzToSRGB = ColorMatrices.xyzToRGB(.rec709)
        var bytes = [UInt8]()
        bytes.reserveCapacity(sample.pixels.count * 4)
        var gate = [Bool]()
        gate.reserveCapacity(sample.pixels.count)
        for p in sample.pixels {
            let xyz = toXYZ * output.outputLinearToDWG(output.render(p).linear)
            gate.append(VisionImageOps.passesSkinGate(Oklab.fromXYZ(xyz)))
            let srgb = simd_clamp(xyzToSRGB * xyz, .zero, .one)
            for c in [srgb.x, srgb.y, srgb.z] {
                bytes.append(UInt8((Transfer.encode(.sRGB, c) * 255).rounded(.toNearestOrAwayFromZero)))
            }
            bytes.append(255)
        }
        return VisionRender(rgba8: bytes, gate: gate)
    }

    /// Wraps the bytes in an sRGB `CGImage` for `VNImageRequestHandler`.
    package func cgImage(width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(rgba8) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// A detected face in Vision-sample pixel coordinates (top-left origin).
package struct DetectedFace: Sendable {
    package var confidence: Float
    package var box: CGRect
    package var contour: [SIMD2<Double>]
    package var holes: [[SIMD2<Double>]]

    package init(confidence: Float, box: CGRect, contour: [SIMD2<Double>], holes: [[SIMD2<Double>]]) {
        self.confidence = confidence
        self.box = box
        self.contour = contour
        self.holes = holes
    }
}

/// D.4 skin mask output.
package struct SkinMaskResult: Sendable, Equatable {
    /// 256×144 row-major 0/1 in stored orientation; all zero when disabled.
    package var mask: [UInt8]
    package var confidence: Float
    package var polygonPixels: Int
    package var passingPixels: Int
    package var disabledReason: String?

    package static func disabled(_ reason: String, polygonPixels: Int = 0, passingPixels: Int = 0) -> SkinMaskResult {
        SkinMaskResult(mask: [UInt8](repeating: 0, count: 256 * 144), confidence: 0,
                       polygonPixels: polygonPixels, passingPixels: passingPixels, disabledReason: reason)
    }
}

/// D.4 skin-mask assembly (steps 1–5 after detection). Pure: testable with synthetic faces.
package enum SkinMaskBuilder {
    package static let minFaceConfidence: Float = 0.6
    package static let minMaskConfidence: Float = 0.35
    package static let minProxyPixels = 40

    /// `skinMaskConfidence = (passingPixels / max(polygonPixels,1)) * meanFaceConfidence` over kept faces (D.4 step 4).
    /// Disabled (all-zero, confidence 0) when no face is kept, confidence `< 0.35`, or the proxy mask has `< 40` pixels.
    package static func build(faces: [DetectedFace], gate: [Bool], width: Int, height: Int,
                              orientation: VisionOrientation) -> SkinMaskResult {
        let kept = faces.filter { $0.confidence >= minFaceConfidence && $0.contour.count >= 3 }
        guard !kept.isEmpty else { return .disabled("no face with confidence >= 0.6") }
        let perFace = kept.map { f in
            (box: f.box, radius: VisionImageOps.erosionRadius(faceWidth: Double(f.box.width)),
             mask: VisionImageOps.faceMask(contour: f.contour, holes: f.holes, width: width, height: height))
        }
        let union = perFace.dropFirst().reduce(perFace[0].mask) { acc, f in zip(acc, f.mask).map { $0 || $1 } }
        let radius = VisionImageOps.radiusMap(faces: perFace, width: width, height: height)
        let eroded = VisionImageOps.erode(union, width: width, height: height, radius: radius)
        let passing = zip(eroded, gate).map { $0 && $1 }
        let polygonPixels = eroded.lazy.filter { $0 }.count
        let passingPixels = passing.lazy.filter { $0 }.count
        let meanConf = Double(kept.map(\.confidence).reduce(0, +)) / Double(kept.count)
        let confidence = Float(Double(passingPixels) / Double(max(polygonPixels, 1)) * meanConf)
        guard confidence >= minMaskConfidence else {
            return .disabled("skin mask confidence \(confidence) < 0.35", polygonPixels: polygonPixels, passingPixels: passingPixels)
        }
        let proxy = VisionImageOps.proxyMask(passing, width: width, height: height, orientation: orientation)
        let set = proxy.lazy.filter { $0 != 0 }.count
        guard set >= minProxyPixels else {
            return .disabled("proxy skin mask has \(set) < 40 pixels", polygonPixels: polygonPixels, passingPixels: passingPixels)
        }
        return SkinMaskResult(mask: proxy, confidence: confidence, polygonPixels: polygonPixels,
                              passingPixels: passingPixels, disabledReason: nil)
    }
}

/// Per-keyframe Vision output (D.4).
package struct VisionAnalysisResult: Sendable {
    package var skinMask: [UInt8]
    package var skinMaskConfidence: Float
    /// Only the three intent fields are set; evidence confidences are zero (G.5 Evidence).
    package var priors: SceneSemanticPriors
    /// `VNClassifyImageRequest` revision used, or nil when classification did not run.
    package var visionRevision: Int?
    /// Per-keyframe diagnostics (`skinMaskDisabled`). `unknownVisionLabel` is in `analysisDiagnostics`.
    package var diagnostics: [Diagnostic]
}

/// Vision skin masking and scene-label priors (PLAN D.2, D.4, G.5 Skin). Create one instance per analysis;
/// the host label taxonomy is resolved once in `init` so `unknownVisionLabel` is reported once per analysis.
package struct VisionSemanticAnalyzer: Sendable {
    package let maxEdge: Int
    package let output: OutputTransform
    package let labels: SceneLabelTable.Resolution

    /// - Parameters:
    ///   - maxEdge: `DeviceBudget.visionMaxEdge`.
    ///   - output: the configured output transform (identity primaries are rendered through it, D.4 step 4).
    ///   - supportedIdentifiers: override of the host taxonomy (tests); nil queries `VNClassifyImageRequest`.
    package init(maxEdge: Int, output: OutputTransform, labelTable: SceneLabelTable = .planD4,
                 supportedIdentifiers: Set<String>? = nil) {
        precondition(maxEdge > 0, "visionMaxEdge must be positive")
        self.maxEdge = maxEdge
        self.output = output
        labels = labelTable.resolve(supported: supportedIdentifiers ?? VisionRequests.hostSupportedIdentifiers())
    }

    /// Diagnostics to append once per analysis (at most one `unknownVisionLabel`).
    package var analysisDiagnostics: [Diagnostic] { labels.diagnostics }

    /// Runs D.4 on one full-resolution linear DWG keyframe (row-major, stored orientation). Never throws:
    /// Vision failures disable the skin mask (`skinMaskDisabled`) and leave priors at zero.
    package func analyze(linearDWG: [SIMD4<Float>], width: Int, height: Int, orientation: VisionOrientation = .up,
                         shotID: Int? = nil, time: Double? = nil) -> VisionAnalysisResult {
        let sample = VisionSample.make(linearDWG: linearDWG, width: width, height: height,
                                       orientation: orientation, maxEdge: maxEdge)
        let render = VisionRender.make(sample, output: output)
        guard let image = render.cgImage(width: sample.width, height: sample.height) else {
            return disabledResult("could not build Vision image", shotID: shotID, time: time)
        }
        let faces = VisionRequests.detectFaces(image, width: sample.width, height: sample.height)
        let classification = VisionRequests.classify(image)
        let skin: SkinMaskResult
        switch faces {
        case .success(let detected):
            skin = SkinMaskBuilder.build(faces: detected, gate: render.gate, width: sample.width,
                                         height: sample.height, orientation: orientation)
        case .failure(let error):
            skin = .disabled("face landmarks request failed: \(error.localizedDescription)")
        }
        var diags = [Diagnostic]()
        if let reason = skin.disabledReason { diags.append(.make("skinMaskDisabled", shotID: shotID, time: time, reason)) }
        let priors = classification.map { labels.table.priors(from: $0.observations) } ?? SceneSemanticPriors()
        return VisionAnalysisResult(skinMask: skin.mask, skinMaskConfidence: skin.confidence, priors: priors,
                                    visionRevision: classification?.revision, diagnostics: diags)
    }

    private func disabledResult(_ reason: String, shotID: Int?, time: Double?) -> VisionAnalysisResult {
        let skin = SkinMaskResult.disabled(reason)
        return VisionAnalysisResult(skinMask: skin.mask, skinMaskConfidence: 0, priors: SceneSemanticPriors(),
                                    visionRevision: nil,
                                    diagnostics: [.make("skinMaskDisabled", shotID: shotID, time: time, reason)])
    }
}

/// Thin wrappers over the Vision requests (D.4). All failures are returned, never thrown.
package enum VisionRequests {
    /// Host `VNClassifyImageRequest` taxonomy (default revision), or nil when it cannot be queried.
    package static func hostSupportedIdentifiers() -> Set<String>? {
        (try? VNClassifyImageRequest().supportedIdentifiers()).map(Set.init)
    }

    /// D.4 step 1: `VNDetectFaceLandmarksRequestRevision3`, all faces (confidence filtering happens in
    /// `SkinMaskBuilder`). Coordinates are converted to top-left-origin sample pixels.
    package static func detectFaces(_ image: CGImage, width: Int, height: Int) -> Result<[DetectedFace], Error> {
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            return .failure(error)
        }
        let size = CGSize(width: width, height: height)
        return .success((request.results ?? []).compactMap { face(from: $0, size: size) })
    }

    private static func face(from obs: VNFaceObservation, size: CGSize) -> DetectedFace? {
        guard let lm = obs.landmarks, let contour = lm.faceContour else { return nil }
        func pts(_ r: VNFaceLandmarkRegion2D) -> [SIMD2<Double>] {
            r.pointsInImage(imageSize: size).map { SIMD2(Double($0.x), Double(size.height) - Double($0.y)) }
        }
        let holes = [lm.leftEye, lm.rightEye, lm.leftEyebrow, lm.rightEyebrow, lm.outerLips].compactMap { $0 }.map(pts)
        let bb = obs.boundingBox
        let box = CGRect(x: bb.minX * size.width, y: (1 - bb.maxY) * size.height,
                         width: bb.width * size.width, height: bb.height * size.height)
        return DetectedFace(confidence: obs.confidence, box: box, contour: pts(contour), holes: holes)
    }

    /// `VNClassifyImageRequest` at its default revision. Nil when Vision fails.
    package static func classify(_ image: CGImage) -> (revision: Int, observations: [(identifier: String, confidence: Float)])? {
        let request = VNClassifyImageRequest()
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            return nil
        }
        let obs = (request.results ?? []).map { (identifier: $0.identifier, confidence: $0.confidence) }
        return (request.revision, obs)
    }
}
