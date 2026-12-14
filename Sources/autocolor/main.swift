import AutoColorAnalysis
import AutoColorCore
import AutoColorKit
import AutoColorRender
@preconcurrency import AVFoundation
import Metal
import AutoColorStrategies
import Foundation

// autocolor — small CLI over AutoColorKit: automatic correction + optional cinematic look.

struct Options {
    var inputs: [URL] = []
    var outputDir: URL?
    var output: URL?
    var look: String = "teal-orange"
    var lookExplicit = false
    var lookFile: URL?
    var lookSpace: String = "dwg-di"
    var lookStrength: Float = 1.0
    var hdr = false
    var codec: ExportCodec = .hevcMain10
    var strategy: StrategySelection = .refined
    var saveTimeline = false
    var exportLUT = false
}

let usage = """
usage: autocolor grade <input>... [options]
       autocolor convert <look-in> <look-out> [--look-space <space>]
       autocolor looks

options:
  -o, --output <file.mov>     output file (single input only)
  -d, --output-dir <dir>      output directory (default: ./graded)
  --look <name|none>          creative look: teal-orange (default), warm-film, cool-noir, none
  --look-strength <0..1>      blend of the creative look (default 1.0)
  --look-file <file>          user look (.look.json, .cube, .cdl/.cc/.ccc, .clf, …) baked into the pipeline user LUT;
                              replaces the preset unless --look is also given (then the preset runs first)
  --look-space <space>        color space of spaceless look files: dwg-di (default), acescct, acescc, acescg,
                              dwg-linear, apple-log, rec709, srgb
  --hdr                       deliver Rec.2020 HLG instead of SDR Rec.709
  --codec <hevc10|hevc8|prores422|prores422hq>   (default hevc10)
  --strategy <analytical|refined>                (default refined)
  --save-timeline             write <name>.timeline.json next to the output
  --export-lut                write a look-only DWG/DI .cube + manifest of the mid-clip grade
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

func parse(_ args: [String]) -> Options {
    var o = Options()
    var i = 0
    func value() -> String {
        i += 1
        guard i < args.count else { fail("missing value for \(args[i - 1])") }
        return args[i]
    }
    while i < args.count {
        let a = args[i]
        switch a {
        case "-o", "--output": o.output = URL(fileURLWithPath: value())
        case "-d", "--output-dir": o.outputDir = URL(fileURLWithPath: value(), isDirectory: true)
        case "--look":
            o.look = value()
            o.lookExplicit = true
        case "--look-file": o.lookFile = URL(fileURLWithPath: value())
        case "--look-space": o.lookSpace = value()
        case "--look-strength":
            guard let v = Float(value()), (0...1).contains(v) else { fail("--look-strength must be in [0,1]") }
            o.lookStrength = v
        case "--hdr": o.hdr = true
        case "--codec":
            switch value() {
            case "hevc10": o.codec = .hevcMain10
            case "hevc8": o.codec = .hevc8Bit
            case "prores422": o.codec = .proRes422
            case "prores422hq": o.codec = .proRes422HQ
            default: fail("unknown codec")
            }
        case "--strategy":
            guard let s = StrategySelection(rawValue: value()), s != .hybrid else { fail("strategy must be analytical or refined") }
            o.strategy = s
        case "--save-timeline": o.saveTimeline = true
        case "--export-lut": o.exportLUT = true
        default:
            guard !a.hasPrefix("-") else { fail("unknown option \(a)\n\(usage)") }
            o.inputs.append(URL(fileURLWithPath: a))
        }
        i += 1
    }
    return o
}

func describe(_ p: GradeParameters) -> String {
    String(format: "exp %+.2f  temp %+.3f  tint %+.3f  contrast %.3f  shadows %+.3f  sat %.2f",
           p.exposure, p.temperature, p.tint, p.contrast, p.shadows, p.saturation)
}

func lookSpace(_ name: String) -> ColorSpace {
    switch name.lowercased() {
    case "dwg-di", "dwgdi": return .dwgDI
    case "dwg-linear": return .dwgLinear
    case "acescct": return .acesCCT
    case "acescc": return .acesCC
    case "acescg": return .acesCG
    case "apple-log", "applelog": return .appleLog
    case "rec709": return .rec709
    case "srgb": return .sRGB
    default: fail("unknown look space '\(name)'")
    }
}

/// Builds the pipeline user LUT from the preset and/or a look file. Looks enter the pipeline only through
/// `Look.pipelineUserLUT` (UPDATES §0.2).
func makeUserLook(_ o: Options, lutRoot: URL) throws -> LUTAssetReference? {
    var look: Look?
    let presetName = o.lookFile != nil && !o.lookExplicit ? "none" : o.look
    if presetName.lowercased() != "none" {
        guard let preset = CinematicLook.preset(named: presetName) else { fail("unknown look '\(presetName)'") }
        look = preset.toLook()
    }
    if let file = o.lookFile {
        let r = try LookImporter.importLook(contentsOf: file, options: LookImportOptions(inputSpace: lookSpace(o.lookSpace)))
        print("  look file \(file.lastPathComponent): \(r.format.rawValue), \(r.value.operations.count) operation(s)")
        for w in r.warnings { print("    [\(w.code)] \(w.message)") }
        look = try look.map { try $0.then(r.value) } ?? r.value
    }
    guard var final = look else { return nil }
    if o.lookStrength < 1 { final = try final.intensity(o.lookStrength) }
    let size = DeviceBudget.detect().defaultLUTSize
    let (_, data, bake) = try final.pipelineUserLUT(placement: .postPrimaryLook, size: size, id: UUID(), output: nil)
    print(String(format: "  user look baked to %d³ (max error %.5f, mean %.5f)", size, bake.maxError, bake.meanError))
    return try LUTAssetStore(root: lutRoot).save(data)
}

/// Encodes `n` 1080p RGBA16F frames through `LookRenderer` (MTLTexture path); used for allocation / Metal traces.
func benchLook(_ n: Int) throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { fail("no Metal device") }
    let library = try LookShaderLibrary(device: device)
    let look = try CinematicLook.tealOrange.toLook().then(Look.outputTransform(from: .dwgDI, to: .recommended(input: .rec2020HLG, output: .rec709SDR)))
    let compiled = try LookCompiler.compile(look, library: library)
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1920, height: 1080, mipmapped: false)
    d.usage = [.shaderRead, .shaderWrite]
    d.storageMode = .private
    guard let src = device.makeTexture(descriptor: d), let dst = device.makeTexture(descriptor: d) else { fail("texture") }
    let start = Date()
    for _ in 0..<n {
        guard let cb = queue.makeCommandBuffer() else { fail("command buffer") }
        try LookRenderer.encode(compiled, source: src, destination: dst, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
    }
    let s = Date().timeIntervalSince(start)
    print(String(format: "bench-look: %d frames in %.2fs (%.2f ms/frame)", n, s, s * 1000 / Double(n)))
}

func convert(_ args: [String]) throws {
    var positional = [String]()
    var space = "dwg-di"
    var i = 0
    while i < args.count {
        if args[i] == "--look-space", i + 1 < args.count { space = args[i + 1]; i += 2; continue }
        positional.append(args[i])
        i += 1
    }
    guard positional.count == 2 else { fail("usage: autocolor convert <look-in> <look-out>") }
    let input = URL(fileURLWithPath: positional[0]), output = URL(fileURLWithPath: positional[1])
    let r = try LookImporter.importLookSet(contentsOf: input, options: LookImportOptions(inputSpace: lookSpace(space)))
    let name = output.lastPathComponent.lowercased()
    let ext = name.hasSuffix(".look.json") ? "look.json" : output.pathExtension.lowercased()
    guard let format = LookFormat.allCases.first(where: { $0.isWritable && $0.fileExtensions.contains(ext) }) else {
        fail("unsupported output format '.\(ext)'")
    }
    let out = try LookExporter.export(r.value, as: format)
    try out.data.write(to: output, options: .atomic)
    print("\(r.format.rawValue) → \(format.rawValue): \(out.fidelity)")
    for w in r.warnings + out.warnings { print("  [\(w.code)] \(w.message)") }
}

/// C.5 input detection ahead of analysis (same rules the analyzer applies).
func detectInputProfile(_ url: URL) async throws -> ColorSpaceProfile {
    let asset = AVURLAsset(url: url)
    let (_, info) = try await AssetInspector.videoTrack(of: asset)
    let hints = await AssetInspector.inputHints(asset: asset, formatDescription: info.formatDescription)
    return try AssetInspector.detectProfile(info.formatDescription, override: nil, allowSDRFallback: true, hints: hints).profile
}

func grade(_ o: Options) async throws {
    guard !o.inputs.isEmpty else { fail("no input files\n\(usage)") }
    if o.output != nil && o.inputs.count > 1 { fail("--output requires a single input; use --output-dir") }
    let outDir = o.outputDir ?? URL(fileURLWithPath: "graded", isDirectory: true)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let lutRoot = outDir.appendingPathComponent(".autocolor-assets", isDirectory: true)
    let pipeline = AutoColorPipeline(lutAssetRoot: lutRoot)

    let lookRef = try makeUserLook(o, lutRoot: lutRoot)
    let outputProfile: ColorSpaceProfile = o.hdr ? .rec2020HLG : .rec709SDR

    for input in o.inputs {
        guard FileManager.default.fileExists(atPath: input.path) else { fail("input not found: \(input.path)") }
        let name = input.deletingPathExtension().lastPathComponent
        let outURL = o.output ?? outDir.appendingPathComponent("\(name)_graded.mov")
        print("▶︎ \(input.lastPathComponent)")
        // Output configuration is chosen from the input's detected profile at analysis time; HLG/PQ/log → filmic.
        // The output transform is part of the validated grade (G.8): detect the input first and analyze with the final
        // delivery configuration instead of changing it after analysis.
        let inputProfile = try await detectInputProfile(input)
        let finalOutput = OutputConfiguration.recommended(input: inputProfile, output: outputProfile)
        let config = ColorPipelineConfiguration(output: finalOutput, userLookLUT: lookRef, allowSDRFallback: true,
                                                strategy: StrategyConfiguration(enableVision: false))
        let start = Date()
        let (scene, timeline, adiag) = try await pipeline.analyze(assetURL: input, config: config, strategy: o.strategy) { p in
            print(String(format: "\r  analyzing %5.1f%%", p * 100), terminator: "")
            fflush(stdout)
        }
        print(String(format: "\r  analyzed in %.1fs: %d shot(s), %d keyframe(s), profile %@/%@", Date().timeIntervalSince(start),
                     timeline.shots.count, timeline.keyframes.count, scene.inputProfile.primaries.rawValue,
                     scene.inputProfile.transferFunction.rawValue))
        for k in timeline.keyframes.prefix(6) {
            print(String(format: "    shot %d @ %6.2fs  ", k.shotID, k.timeSeconds) + describe(k.parameters))
        }
        if timeline.keyframes.count > 6 { print("    … \(timeline.keyframes.count - 6) more keyframes") }
        for d in adiag.events where d.severity != .info { print("    [\(d.code)] \(d.message)") }
        try await scene.proxyStore.close()
        try await scene.recordStore.close()

        if o.saveTimeline {
            let url = outURL.deletingPathExtension().appendingPathExtension("timeline.json")
            try CanonicalJSONEncoder().encode(timeline).write(to: url)
            print("  timeline → \(url.path)")
        }
        if o.exportLUT {
            let mid = timeline.durationSeconds / 2
            let desc = LUTDescriptor(id: UUID(), size: 33, inputProfile: .dwgDI, outputProfile: .dwgDI, domainMin: .zero, domainMax: .one,
                                     shaper: .none, placement: .postPrimaryLook, outOfDomainBehavior: .clampWithDiagnostic, intensity: 1)
            let cube = outURL.deletingPathExtension().appendingPathExtension("cube")
            let manifest = outURL.deletingPathExtension().appendingPathExtension("manifest.json")
            try await pipeline.exportLUT(timeline: timeline, at: mid, config: config, descriptor: desc, outputCubeURL: cube, manifestURL: manifest)
            print("  LUT → \(cube.path)")
        }
        let exportStart = Date()
        let ediag = try await pipeline.export(assetURL: input, outputURL: outURL, timeline: timeline, config: config, codec: o.codec) { p in
            print(String(format: "\r  exporting %5.1f%%", p * 100), terminator: "")
            fflush(stdout)
        }
        print(String(format: "\r  exported %d frames in %.1fs → %@", ediag.frameCount, Date().timeIntervalSince(exportStart), outURL.path))
    }
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { print(usage); exit(0) }
switch command {
case "grade":
    do {
        try await grade(parse(Array(args.dropFirst())))
    } catch {
        fail(error.localizedDescription)
    }
case "bench-look":
    do { try benchLook(args.count > 1 ? Int(args[1]) ?? 300 : 300) } catch { fail(error.localizedDescription) }
case "convert":
    do { try convert(Array(args.dropFirst())) } catch { fail(error.localizedDescription) }
case "looks":
    print("teal-orange  (default) teal shadows, warm highlights, filmic contrast")
    print("warm-film    softer, warmer, matte film look")
    print("cool-noir    cool, desaturated, contrasty")
    print("none         automatic correction only")
    print("")
    print("look files (--look-file / convert): " + LookFormat.allCases.map { $0.fileExtensions.joined(separator: "/") }.joined(separator: ", "))
case "-h", "--help", "help":
    print(usage)
default:
    fail("unknown command '\(command)'\n\(usage)")
}
