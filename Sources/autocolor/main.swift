import AutoColorKit
import Foundation

// autocolor — small CLI over AutoColorKit: automatic correction + optional cinematic look.

struct Options {
    var inputs: [URL] = []
    var outputDir: URL?
    var output: URL?
    var look: String = "teal-orange"
    var lookStrength: Float = 1.0
    var hdr = false
    var codec: ExportCodec = .hevcMain10
    var strategy: StrategySelection = .refined
    var saveTimeline = false
    var exportLUT = false
}

let usage = """
usage: autocolor grade <input>... [options]
       autocolor looks

options:
  -o, --output <file.mov>     output file (single input only)
  -d, --output-dir <dir>      output directory (default: ./graded)
  --look <name|none>          creative look: teal-orange (default), warm-film, cool-noir, none
  --look-strength <0..1>      blend of the creative look (default 1.0)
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
        case "--look": o.look = value()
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

func grade(_ o: Options) async throws {
    guard !o.inputs.isEmpty else { fail("no input files\n\(usage)") }
    if o.output != nil && o.inputs.count > 1 { fail("--output requires a single input; use --output-dir") }
    let outDir = o.outputDir ?? URL(fileURLWithPath: "graded", isDirectory: true)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let lutRoot = outDir.appendingPathComponent(".autocolor-assets", isDirectory: true)
    let pipeline = AutoColorPipeline(lutAssetRoot: lutRoot)

    var lookRef: LUTAssetReference?
    if o.look.lowercased() != "none" {
        guard var look = CinematicLook.preset(named: o.look) else { fail("unknown look '\(o.look)'") }
        look.strength = o.lookStrength
        lookRef = try LUTAssetStore(root: lutRoot).save(try look.makeLUT(size: 33))
    }
    let outputProfile: ColorSpaceProfile = o.hdr ? .rec2020HLG : .rec709SDR

    for input in o.inputs {
        guard FileManager.default.fileExists(atPath: input.path) else { fail("input not found: \(input.path)") }
        let name = input.deletingPathExtension().lastPathComponent
        let outURL = o.output ?? outDir.appendingPathComponent("\(name)_graded.mov")
        print("▶︎ \(input.lastPathComponent)")
        // Output configuration is chosen from the input's detected profile at analysis time; HLG/PQ/log → filmic.
        let probeOutput = OutputConfiguration.recommended(input: .rec2020HLG, output: outputProfile)
        var config = ColorPipelineConfiguration(output: probeOutput, userLookLUT: lookRef, allowSDRFallback: true,
                                                strategy: StrategyConfiguration(enableVision: false))
        let start = Date()
        let (scene, timeline, adiag) = try await pipeline.analyze(assetURL: input, config: config, strategy: o.strategy) { p in
            print(String(format: "\r  analyzing %5.1f%%", p * 100), terminator: "")
            fflush(stdout)
        }
        print(String(format: "\r  analyzed in %.1fs: %d shot(s), %d keyframe(s), profile %@/%@", Date().timeIntervalSince(start),
                     timeline.shots.count, timeline.keyframes.count, scene.inputProfile.primaries.rawValue,
                     scene.inputProfile.transferFunction.rawValue))
        config.output = OutputConfiguration.recommended(input: scene.inputProfile, output: outputProfile)
        for k in timeline.keyframes.prefix(6) {
            print(String(format: "    shot %d @ %6.2fs  ", k.shotID, k.timeSeconds) + describe(k.parameters))
        }
        if timeline.keyframes.count > 6 { print("    … \(timeline.keyframes.count - 6) more keyframes") }
        for d in adiag.events where d.severity != .info { print("    [\(d.code)] \(d.message)") }
        try await scene.proxyStore.close()
        await scene.recordStore.close()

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
case "looks":
    print("teal-orange  (default) teal shadows, warm highlights, filmic contrast")
    print("warm-film    softer, warmer, matte film look")
    print("cool-noir    cool, desaturated, contrasty")
    print("none         automatic correction only")
case "-h", "--help", "help":
    print(usage)
default:
    fail("unknown command '\(command)'\n\(usage)")
}
