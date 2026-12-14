@testable import AutoColorAnalysis
@testable import AutoColorCore
@testable import AutoColorStrategies
import Foundation
import ImageIO
import os
import simd
import Testing

// MARK: - Fixtures

private func exposed(_ ev: Float) -> GradeParameters {
    var p = GradeParameters.identity
    p.exposure = ev
    return p
}

private func flat(_ v: Float, width: Int, height: Int, grade: GradeParameters = .identity) -> AdvisorFrame {
    AdvisorFrame(pixels: Array(repeating: SIMD3(repeating: v), count: width * height), width: width, height: height, grade: grade)
}

/// Independent CPU reference for one neutral pixel: A.4 grade → A.6 SDR filmic → Rec.709 → sRGB → C.2 code.
private func referenceCode(linearDWG v: Double, grade: GradeParameters = .identity) -> UInt8 {
    let di = PrimaryGrade(grade).applyToDI(Vec3(repeating: v))
    let lin = PrimaryGrade.decodeDI(di)
    let tm = OutputTransform.toneMapDWG(lin, rMax: 1, hdrToSDR: false)
    let rec = OutputTransform.desaturateNegative(ColorMatrices.fromDWG(.rec709) * tm, outY: ColorMatrices.yWeights(.rec709))
    let c = min(max(rec.y, 0), 1)
    return UInt8((255 * Transfer.encodeSRGB(c)).rounded())
}

private func decodeJPEGSize(_ data: Data) -> (Int, Int)? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    return (img.width, img.height)
}

/// Marker bytes of the header segments before SOS.
private func jpegMarkers(_ data: Data) -> [UInt8] {
    let b = [UInt8](data)
    var markers = [UInt8](), i = 2
    while i + 3 < b.count, b[i] == 0xFF, b[i + 1] != 0xDA {
        markers.append(b[i + 1])
        i += 2 + (Int(b[i + 2]) << 8 | Int(b[i + 3]))
    }
    return markers
}

private func sampleRequest(kind: String = "initial") -> AdvisorRequest {
    let telemetry = AdvisorTelemetry(p10DI: 0.1, p50DI: 0.3, p90DI: 0.6, castOklab: [0.01, -0.02], shadowNoise: 0.005,
                                     clipFraction: 0.001, visionPriors: SceneSemanticPriors(exposureEvidenceConfidence: 1))
    return AdvisorRequest(requestKind: kind, shotId: 3, telemetry: telemetry, baselineGrade: .identity, contactSheetJPEG: "AAEC")
}

private func responseJSON(_ extra: String = "", confidence: String = "0.5", rationale: String = "ok") -> Data {
    Data("""
    {"schemaVersion":1,"sceneType":"night","darknessIntent":0.8,"coloredLightIntent":0.2,"highKeyIntent":0,\
    "exposureEvidenceConfidence":0.6,"illuminantEvidenceConfidence":0.4,"confidence":\(confidence),\
    "suggestedDeltas":{"exposure":0.2,"tint":-0.1},"rationale":"\(rationale)"\(extra)}
    """.utf8)
}

// MARK: - Mock transport

/// Lock-protected registry of stubbed responses and captured requests, keyed by URL path (test-only).
final class AdvisorMockRegistry: Sendable {
    enum Stub: Sendable { case respond(status: Int, body: Data), hang }
    struct Captured: Sendable { var headers: [String: String]; var body: Data }

    static let shared = AdvisorMockRegistry()
    private let state = OSAllocatedUnfairLock(initialState: (stubs: [String: Stub](), captured: [String: Captured]()))

    /// Registers a stub on a fresh path and returns the endpoint URL.
    func register(_ stub: Stub) -> URL {
        let path = "/advise/\(UUID().uuidString)"
        state.withLock { $0.stubs[path] = stub }
        return URL(string: "https://advisor.test\(path)")!
    }

    func stub(for path: String) -> Stub? { state.withLock { $0.stubs[path] } }
    func capture(_ c: Captured, path: String) { state.withLock { $0.captured[path] = c } }
    func captured(_ url: URL) -> Captured? { state.withLock { $0.captured[url.path] } }
}

final class AdvisorMockProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "advisor.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let stub = AdvisorMockRegistry.shared.stub(for: url.path) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        AdvisorMockRegistry.shared.capture(.init(headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request)),
                                           path: url.path)
        guard case let .respond(status, body) = stub else { return }  // .hang never answers
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let b = request.httpBody { return b }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }
}

private let mockSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AdvisorMockProtocol.self]
    return URLSession(configuration: config)
}()

private func advisor(_ stub: AdvisorMockRegistry.Stub, headers: [String: String] = [:],
                     timeout: Duration = .seconds(10)) throws -> (RESTColorAdvisor, URL) {
    let url = AdvisorMockRegistry.shared.register(stub)
    return (try RESTColorAdvisor(endpoint: url, headers: headers, supportsImages: true, session: mockSession, timeout: timeout), url)
}

private func expectValidationFailure(_ stub: AdvisorMockRegistry.Stub, contains fragment: String? = nil) async throws {
    let (a, _) = try advisor(stub, headers: ["X-Api-Key": "s3cr3t-token"])
    do {
        _ = try await a.advise(sampleRequest())
        Issue.record("expected failure")
    } catch let AutoColorError.validationFailed(message) {
        #expect(!message.contains("s3cr3t-token"))
        if let fragment { #expect(message.contains(fragment), "\(message)") }
    }
}

// MARK: - Renderer

@Suite("H.3 advisor image renderer")
struct AdvisorImageRendererTests {
    let renderer = AdvisorImageRenderer()

    @Test("E.3 keyframe selection floor(i*(n-1)/7)")
    func selection() {
        #expect(AdvisorImageRenderer.keyframeIndices(count: 5) == [0, 1, 2, 3, 4])
        #expect(AdvisorImageRenderer.keyframeIndices(count: 8) == Array(0..<8))
        #expect(AdvisorImageRenderer.keyframeIndices(count: 9) == [0, 1, 2, 3, 4, 5, 6, 8])
        #expect(AdvisorImageRenderer.keyframeIndices(count: 20) == [0, 2, 5, 8, 10, 13, 16, 19])
    }

    @Test("Neutral linear DWG greys match the CPU reference code values")
    func greyCodes() throws {
        for v: Float in [0, 0.05, 0.18, 0.5, 1, 4] {
            let tile = try renderer.renderTile(flat(v, width: 16, height: 9))
            let expected = referenceCode(linearDWG: Double(v))
            let px = tile.pixel(x: 3, y: 4)
            #expect(px == SIMD3(repeating: expected), "v=\(v)")
        }
        // A.6 normative: 0.18 → 18 nits → sRGB(0.18) = 0.4613 → code 118.
        #expect(referenceCode(linearDWG: 0.18) == 118)
        let graded = exposed(1)
        let tile = try renderer.renderTile(flat(0.18, width: 16, height: 9, grade: graded))
        #expect(tile.pixel(x: 0, y: 0) == SIMD3(repeating: referenceCode(linearDWG: 0.18, grade: graded)))
    }

    @Test("C.2 rounding ties away from zero")
    func rounding() {
        #expect(AdvisorImageRenderer.code(0.5 / 255) == 1)
        #expect(AdvisorImageRenderer.code(1.5 / 255) == 2)
        #expect(AdvisorImageRenderer.code(-0.1) == 0)
        #expect(AdvisorImageRenderer.code(1.2) == 255)
        #expect(AdvisorImageRenderer.code(.nan) == 0)
    }

    @Test("Contact sheet: 1280×360, aspect fit, centered with black padding, unused tiles black")
    func contactLayout() throws {
        // 4:3 frame → 240×180 fitted, 40-pixel black bars left/right.
        let frames = [flat(0.18, width: 40, height: 30), flat(1, width: 64, height: 36), flat(0.5, width: 30, height: 40)]
        let sheet = try renderer.contactSheetPixels(frames: frames)
        #expect(sheet.width == 1280 && sheet.height == 360 && sheet.bytes.count == 1280 * 360 * 3)
        let grey = referenceCode(linearDWG: 0.18), white = referenceCode(linearDWG: 1)
        #expect(sheet.pixel(x: 39, y: 90) == .zero)
        #expect(sheet.pixel(x: 40, y: 0) == SIMD3(repeating: grey))
        #expect(sheet.pixel(x: 279, y: 179) == SIMD3(repeating: grey))
        #expect(sheet.pixel(x: 280, y: 90) == .zero)
        // 16:9 frame fills tile 1 exactly.
        #expect(sheet.pixel(x: 320, y: 0) == SIMD3(repeating: white))
        #expect(sheet.pixel(x: 639, y: 179) == SIMD3(repeating: white))
        // 3:4 frame → 135×180 centered in tile 2 (x 640 + 92 ... 640 + 226).
        #expect(sheet.pixel(x: 640 + 91, y: 90) == .zero)
        #expect(sheet.pixel(x: 640 + 92, y: 90) == SIMD3(repeating: referenceCode(linearDWG: 0.5)))
        #expect(sheet.pixel(x: 640 + 226, y: 90) == SIMD3(repeating: referenceCode(linearDWG: 0.5)))
        #expect(sheet.pixel(x: 640 + 227, y: 90) == .zero)
        // Unused tiles 3...7 black.
        #expect(sheet.pixel(x: 1000, y: 90) == .zero && sheet.pixel(x: 100, y: 300) == .zero)
    }

    @Test("Contact sheet places the selected keyframes row-major in time order")
    func contactSelection() throws {
        let frames = (0..<20).map { flat(Float($0) * 0.05, width: 32, height: 18) }
        let sheet = try renderer.contactSheetPixels(frames: frames)
        for (slot, idx) in AdvisorImageRenderer.keyframeIndices(count: 20).enumerated() {
            let x = (slot % 4) * 320 + 160, y = (slot / 4) * 180 + 90
            #expect(sheet.pixel(x: x, y: y) == SIMD3(repeating: referenceCode(linearDWG: Double(Float(idx) * 0.05))))
        }
    }

    @Test("Exact box filter averages covered source area")
    func boxFilter() {
        let src: [Vec3] = [0, 1, 2, 3].map { Vec3(repeating: Double($0)) }
        let out = AdvisorImageRenderer.boxResample(src, width: 4, height: 1, toWidth: 3, toHeight: 1)
        // Target bins span 4/3 source pixels: [0,1.33), [1.33,2.67), [2.67,4).
        #expect(abs(out[0].x - (0 * 0.75 + 1 * 0.25)) < 1e-12)
        #expect(abs(out[1].x - 1.5) < 1e-12)
        #expect(abs(out[2].x - (2 * 0.25 + 3 * 0.75)) < 1e-12)
        let down = AdvisorImageRenderer.boxResample(src, width: 2, height: 2, toWidth: 1, toHeight: 1)
        #expect(abs(down[0].x - 1.5) < 1e-12)
    }

    @Test("Critique sheet 640×180: left before, right after")
    func critique() throws {
        let before = flat(0.18, width: 64, height: 36)
        let after = flat(0.18, width: 64, height: 36, grade: exposed(1))
        let sheet = try renderer.critiqueSheetPixels(before: before, after: after)
        #expect(sheet.width == 640 && sheet.height == 180)
        #expect(sheet.pixel(x: 10, y: 10) == SIMD3(repeating: referenceCode(linearDWG: 0.18)))
        #expect(sheet.pixel(x: 330, y: 10) == SIMD3(repeating: referenceCode(linearDWG: 0.18, grade: after.grade)))
    }

    @Test("JPEGs decode via ImageIO at 1280×360 and 640×180")
    func jpeg() throws {
        let frames = (0..<3).map { flat(Float($0) * 0.2, width: 64, height: 36) }
        let contact = try renderer.contactSheet(frames: frames)
        #expect(contact.starts(with: [0xFF, 0xD8]))
        #expect(decodeJPEGSize(contact)! == (1280, 360))
        let critique = try renderer.critiqueSheet(before: frames[0], after: frames[1])
        #expect(decodeJPEGSize(critique)! == (640, 180))
        let props = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(contact as CFData, nil)!, 0, nil) as? [CFString: Any]
        #expect(props?[kCGImagePropertyGPSDictionary] == nil)
        #expect(props?[kCGImagePropertyExifDictionary] == nil)
        #expect(props?[kCGImagePropertyIPTCDictionary] == nil)
        #expect(jpegMarkers(contact).allSatisfy { !((0xE1...0xEF).contains($0) || $0 == 0xFE) })
        #expect(jpegMarkers(contact).first == 0xE0)
    }

    @Test("Mismatched frame size is rejected")
    func badFrame() {
        #expect(throws: AutoColorError.self) {
            try renderer.renderTile(AdvisorFrame(pixels: [.zero], width: 2, height: 2))
        }
    }
}

// MARK: - REST transport

@Suite("E.3 REST advisor transport")
struct RESTColorAdvisorTests {
    @Test("Success decodes a strict response; request is canonical JSON with headers")
    func success() async throws {
        let (a, url) = try advisor(.respond(status: 200, body: responseJSON()), headers: ["X-Api-Key": "abc"])
        #expect(a.capabilities.supportsImages)
        let r = try await a.advise(sampleRequest())
        #expect(r.sceneType == "night" && r.confidence == 0.5 && r.suggestedDeltas.exposure == 0.2)
        let cap = try #require(AdvisorMockRegistry.shared.captured(url))
        #expect(cap.headers["X-Api-Key"] == "abc")
        #expect(cap.headers["Content-Type"] == "application/json")
        #expect(cap.body == (try CanonicalJSONEncoder().encode(sampleRequest())))
        let json = try #require(try JSONSerialization.jsonObject(with: cap.body) as? [String: Any])
        #expect(Set(json.keys) == ["schemaVersion", "requestKind", "shotId", "telemetry", "baselineGrade", "contactSheetJPEG"])
        let t = try #require(json["telemetry"] as? [String: Any])
        #expect(Set(t.keys) == ["p10DI", "p50DI", "p90DI", "castOklab", "shadowNoise", "clipFraction", "visionPriors"])
    }

    @Test("Non-HTTPS endpoints and header injection are rejected at init")
    func nonHTTPS() {
        #expect(throws: AutoColorError.self) { try RESTColorAdvisor(endpoint: URL(string: "http://advisor.test/x")!) }
        #expect(throws: AutoColorError.self) { try RESTColorAdvisor(endpoint: URL(string: "file:///tmp/x")!) }
        #expect(throws: AutoColorError.self) {
            try RESTColorAdvisor(endpoint: URL(string: "https://advisor.test/x")!, headers: ["X": "a\r\nInjected: 1"])
        }
        #expect((try? RESTColorAdvisor(endpoint: URL(string: "https://advisor.test/x")!, supportsImages: false))?
            .capabilities.supportsImages == false)
    }

    @Test("Unknown response key rejected")
    func unknownKey() async throws {
        let (a, _) = try advisor(.respond(status: 200, body: responseJSON(",\"extra\":1")))
        await #expect(throws: AutoColorError.self) { try await a.advise(sampleRequest()) }
    }

    @Test("Out-of-range field rejected")
    func outOfRange() async throws {
        try await expectValidationFailure(.respond(status: 200, body: responseJSON(confidence: "1.5")))
    }

    @Test("Rationale over 2048 scalars rejected")
    func longRationale() async throws {
        let body = responseJSON(rationale: String(repeating: "é", count: 2049))
        try await expectValidationFailure(.respond(status: 200, body: body), contains: "rationale")
    }

    @Test("Oversized (> 64 KiB) response rejected")
    func oversized() async throws {
        let pad = String(repeating: " ", count: RESTColorAdvisor.maxResponseBytes)
        try await expectValidationFailure(.respond(status: 200, body: responseJSON() + Data(pad.utf8)), contains: "bytes")
    }

    @Test("Non-2xx rejected without leaking headers")
    func non2xx() async throws {
        try await expectValidationFailure(.respond(status: 503, body: responseJSON()), contains: "503")
    }

    @Test("Invalid request rejected before transport")
    func invalidRequest() async throws {
        let (a, url) = try advisor(.respond(status: 200, body: responseJSON()))
        await #expect(throws: AutoColorError.self) { try await a.advise(sampleRequest(kind: "other")) }
        #expect(AdvisorMockRegistry.shared.captured(url) == nil)
    }

    @Test("Total timeout surfaces as a validation failure")
    func timeout() async throws {
        let (a, _) = try advisor(.hang, timeout: .milliseconds(200))
        do {
            _ = try await a.advise(sampleRequest())
            Issue.record("expected timeout")
        } catch let AutoColorError.validationFailed(m) {
            #expect(m.contains("timed out"))
        }
    }

    @Test("Cancellation surfaces as .cancelled")
    func cancellation() async throws {
        let (a, _) = try advisor(.hang)
        let task = Task { try await a.advise(sampleRequest()) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected cancellation")
        } catch let e as AutoColorError {
            #expect(e == .cancelled)
        }
    }
}

// MARK: - Integration math

@Suite("E.3 advisor integration helpers")
struct AdvisorIntegrationTests {
    private func response(confidence: Float) -> AdvisorResponse {
        AdvisorResponse(sceneType: "x", darknessIntent: 1, coloredLightIntent: 0.5, highKeyIntent: 0,
                        exposureEvidenceConfidence: 1, illuminantEvidenceConfidence: 0, confidence: confidence)
    }

    @Test("Priors blend by advisor confidence")
    func blend() {
        let base = SceneSemanticPriors(darknessIntent: 0, coloredLightIntent: 0, highKeyIntent: 1,
                                       exposureEvidenceConfidence: 0.5, illuminantEvidenceConfidence: 1)
        #expect(AdvisorIntegration.blendPriors(base, response: response(confidence: 0)) == base)
        #expect(AdvisorIntegration.blendPriors(base, response: response(confidence: 1)) == response(confidence: 1).priors)
        let half = AdvisorIntegration.blendPriors(base, response: response(confidence: 0.5))
        #expect(half == SceneSemanticPriors(darknessIntent: 0.5, coloredLightIntent: 0.25, highKeyIntent: 0.5,
                                            exposureEvidenceConfidence: 0.75, illuminantEvidenceConfidence: 0.5))
    }

    @Test("Deltas clamp to 0.5 * r_p * c_group")
    func clamp() {
        let d = AdvisorDeltas(exposure: 5, temperature: -5, tint: 0.01, contrast: -1, shadows: nil, highlights: 1, saturation: 1)
        let c = AdvisorIntegration.clampedDeltas(d, cExp: 0.5, cWB: 0.2)
        #expect(c.exposure == Float(0.5 * 1.0 * 0.5))
        #expect(c.temperature == Float(-0.5 * 0.35 * 0.2))
        #expect(c.tint == 0.01)
        #expect(c.contrast == Float(-0.5 * 0.25 * 0.5))
        #expect(c.shadows == nil)
        #expect(c.highlights == Float(0.5 * 0.35 * 0.5))
        #expect(c.saturation == Float(0.5 * 0.30 * 0.2))
        let zero = AdvisorIntegration.clampedDeltas(d, cExp: 0, cWB: 0)
        #expect(zero.all.compactMap { $0 }.allSatisfy { $0 == 0 })
    }

    @Test("Apply returns a new start within bounds; anchor untouched")
    func apply() {
        let anchor = exposed(3.9)
        let moved = AdvisorIntegration.apply(deltas: AdvisorDeltas(exposure: 0.5, tint: -0.1, saturation: 0.2), to: anchor)
        #expect(anchor.exposure == 3.9)
        #expect(moved.exposure == 4 && moved.tint == -0.1 && moved.saturation == 1.2 && moved.contrast == 1)
    }

    @Test("Critique trigger is mean L > 0.5")
    func critique() {
        #expect(!AdvisorIntegration.critiqueNeeded(meanLoss: 0.5))
        #expect(AdvisorIntegration.critiqueNeeded(meanLoss: 0.5001))
        #expect(!AdvisorIntegration.critiqueNeeded(meanLoss: .nan))
    }

    @Test("Telemetry maps keyframe statistics fields")
    func telemetry() throws {
        let img = (0..<(320 * 180)).map { i in SIMD3<Float>(repeating: Float(i % 320) / 320 * 0.6 + 0.01) }
        let output = try OutputTransform(OutputConfiguration(profile: .rec709SDR, referenceWhiteNits: 100, peakNits: 100, toneMappingMode: .bypass))
        let ev = evaluator(img, output: output)
        let priors = SceneSemanticPriors(darknessIntent: 0.3)
        let t = AdvisorIntegration.telemetry(from: ev.stats, priors: priors)
        #expect(t.p10DI == Float(ev.stats.proxyLumaDI.p10) && t.p50DI == Float(ev.stats.proxyLumaDI.p50))
        #expect(t.p90DI == Float(ev.stats.proxyLumaDI.p90))
        #expect(t.castOklab == [Float(ev.stats.oklabMean.y), Float(ev.stats.oklabMean.z)])
        #expect(t.shadowNoise == ev.stats.noise.shadowSigma)
        #expect(t.clipFraction == Float(ev.stats.identityClipFraction))
        #expect(t.visionPriors == priors)
        try t.validate()
    }
}
