# AutoColorKit

**Automatic, cinema-grade color correction for video, as a Swift package for iOS and macOS.**

AutoColorKit takes a phone clip, a camera log file, or an HDR recording and gives back a balanced, consistent,
delivery-ready grade. It finds the shots, measures each one, solves a conservative per-shot correction, and renders
it on the GPU. It also adds an optional creative look on top. Every grade it produces stays editable: it is a
keyframed timeline you can save, reload, tweak, and export as a LUT.

![Before and after: an overcast playground clip, shown as the camera original and after automatic correction with the warm-film look](Docs/images/before-after.jpg)

<sub>iPhone clip, Rec.2020 HLG, delivered as Rec.709 SDR with `autocolor grade clip.mov --look warm-film --look-strength 0.8`.
Both frames were rendered through AVFoundation.</sub>

```bash
swift build -c release
.build/release/autocolor grade my_clip.mov --look warm-film --look-strength 0.8
```

- **Swift 6, strict concurrency.** It uses only Apple frameworks (AVFoundation, Metal, CoreVideo, Vision,
  Accelerate) and has no third-party dependencies.
- **macOS 14+ and iOS 17+** from one codebase, with one shader and one render path.
- **212 tests in 51 suites**, with at least 80% line coverage on every library module. The color math is checked
  against independent golden data.

---

## Who it's for

| You are… | AutoColorKit gives you… |
|---|---|
| **An iOS or macOS app developer** building a video editor, camera app, or social or creator tool | One-call "make it look good" correction, plus live preview through `AVVideoComposition`. The preview uses the same GPU path as export, so what users see is what they get. |
| **A post-production or pipeline engineer** | Unattended batch grading, deterministic results, canonical JSON timelines you can diff and version, and LUT interchange with DaVinci Resolve, Nuke, OCIO, and ACES tools. |
| **A creator or colorist who prefers the command line** | The `autocolor` CLI: grade a folder of clips, pick a look, deliver SDR or HDR, and take the grade into your NLE as a `.cube`. |
| **A researcher working on automatic grading** | A pluggable strategy stack (analytical, iterative, hybrid, reference matching, optional AI advisor) on top of a CPU reference implementation you can trust. |

---

## Features

### Automatic correction that respects intent

- **Shot-aware analysis.** A cut, dissolve, flash, and ramp detector splits the clip into shots. It picks keyframes
  per shot, so a grade never bleeds across a cut, and dissolves blend smoothly between the two shots' grades.
- **Conservative by design.** Exposure, white balance, contrast, and saturation are solved inside trust regions
  around an analytical baseline. A night scene stays night and a blue-lit concert stays blue. AutoColorKit corrects
  mistakes; it does not erase mood.
- **Scene understanding.** On-device Vision classification adds priors (darkness, colored light, high key) and a
  skin mask keeps skin tones natural. Vision can be turned off.
- **Validated before export.** Before rendering, every grade is checked against the full-resolution keyframes for
  clipping, noise gain, and intent drift. If a grade fails, a fixed fallback order applies: drop the residual, then
  use the smoothed baseline, then identity. A bad grade never ships quietly.

### Four strategies, one pipeline

| Strategy | What it does |
|---|---|
| `analytical` | A fast deterministic baseline: Shades-of-Gray illuminant estimation plus a Gauss–Newton white-balance fit. |
| `refined` *(default)* | Bounded coordinate-descent refinement over a perceptual loss in Oklab, then within-shot temporal smoothing. |
| `hybrid` | Refinement plus related-shot matching, Vision priors, and an optional **advisor**. |
| Reference matching | Pass `referenceURL:` to match a clip to a reference. A Sliced Optimal Transport solver builds a per-shot residual 3D LUT. |

The **advisor** is a protocol, with an HTTPS JSON transport included. An external service (for example a
vision-language model) can suggest priors or small parameter nudges. Its advice is always optional, strictly
validated, and clamped, and it can never move the grade outside its trust region. Credentials are never logged or
serialized.

### Creative looks

- **Built-in cinematic presets:** `teal-orange`, `warm-film`, and `cool-noir`, each blendable from 0 to 1. Each
  combines a filmic S-curve, a matte toe, highlight rolloff, split toning, and Oklab hue shaping.
- **The solver never fights the look.** Correction losses are measured without the creative look, and the look is
  applied after the solved primaries.
- **A full Look layer.** A look is a stateless, ordered chain of operations: CDL, matrices, curves, 1D/3D LUTs,
  tone mapping, gamut mapping, blends, and more. You can invert looks, scale their intensity, compare them, and
  compile them for the GPU in well under a millisecond.

### Industry-standard interchange

| Read and write | Read only |
|---|---|
| `.look.json`, `.cube`, `.cdl` / `.cc` / `.ccc`, `.clf`, `.ctf`, `.spi1d`, `.spi3d`, `.3dl`, `.csp`, `.acv`, HaldCLUT PNG/TIFF | HDR10+ JSON (per-scene) |

Each export reports how faithful it is: *native*, *baked* (with the measured max error), or *fitted*. You always
know what you lost in translation.

### Broad camera and delivery support

- **Inputs:** Rec.709, Display P3, Rec.2020 HLG and PQ, Apple Log, Dolby Vision 8.4 (HLG base layer), ACEScg /
  ACEScct / ACEScc, Sony S-Log3, ARRI LogC3, Canon Log 3, and DaVinci Wide Gamut / Intermediate. Inputs are detected
  automatically from container metadata.
- **Outputs:** HEVC Main10, HEVC 8-bit, and ProRes 422 / 422 HQ / 4444, delivered as Rec.709 SDR, Display P3 SDR,
  or Rec.2020 HLG / PQ HDR. HDR deliveries get a two-pass MaxCLL / MaxFALL measurement.
- **HDR-to-SDR that looks right.** Phone HDR footage keeps much of the picture above reference white, so a plain
  tone curve blows it out. AutoColorKit adds a whole-range compression fitted to Apple's own HLG-to-SDR rendering.
- **Audio passthrough**, with orientation, clean aperture, and pixel aspect ratio preserved.

### An editable, portable grade

- `analyze` returns a **`GradeTimeline`**: per-shot keyframed primaries plus optional residual LUTs. Edit it, save
  it as canonical JSON, and reload it later.
- Every timeline records the **source file's SHA-256**, the frozen input interpretation, and LUT fingerprints. An
  export against the wrong or a modified source fails with a clear error instead of rendering something different.
- `exportLUT` bakes the grade at any moment into a `.cube` plus manifest, ready for Resolve or any LUT-aware tool.

---

## Design decisions

### Memory efficiency: long clips on a phone

Video is large and phones have little memory, so AutoColorKit bounds its memory by design rather than by luck.

- **Two-pass analysis.** Pass 1 streams every frame through the cut detector and keeps only a tiny feature per
  frame. Pass 2 re-decodes only the selected keyframes at full resolution. The full clip is never held in memory.
- **Small proxies.** Statistics and solving run on 256×144 half-float proxies, produced by an exact area-weighted
  box filter. Each proxy is about 290 KB, not tens of MB.
- **Disk spill.** The proxy store keeps a bounded number of proxies in RAM and spills the rest to a temporary file
  with an index. Keyframe statistics are written to a disk-backed JSON Lines store, with at most two 64-record pages
  in memory at once.
- **Device budgets.** A `DeviceBudget` is chosen from the device's physical memory and sets the in-flight GPU
  frames, output pool depth, proxies in RAM, default LUT size, and Vision sample size:

  | Tier | RAM | In-flight frames | Proxies in RAM | LUT |
  |---|---|---|---|---|
  | constrained | < 8 GB | 1 | 64 | 17³ |
  | standard | < 24 GB | 2 | 256 | 33³ |
  | high | ≥ 24 GB | 3 | 512 | 33³ |

- **Backpressure, not buffering.** A capacity controller issues exactly-once permits for GPU frames and encoder
  buffers. A permit is released only when the GPU finishes, so the decoder can never outrun the encoder.
- **Streaming everywhere.** Source hashing reads 1 MiB chunks, and export streams from reader to Metal to writer.
  Texture caches are instance-scoped and bounded.

Measured on a 1080p HLG clip of 602 frames, the peak footprint was **185 MB** for analysis plus export. On a
1440-frame export, memory grew by only **5.9 MB** after warm-up.

### One codebase for iOS and macOS

- **One Metal shader, one render path.** Export, live `AVPlayer` preview (`MetalVideoCompositor`), and analysis
  share the same `MetalColorProcessor` and parameter block. Preview and export cannot drift apart.
- **The shader is compiled from source with safe math.** It ships as a package resource, so it works the same in
  SwiftPM, Xcode apps, and command-line tools. Apps that precompile a `.metallib` can pass it in directly.
- **Apple frameworks only.** No platform-specific dependencies and nothing to vendor.
- **Verified on both platforms.** CI builds at the minimum deployment targets (iOS 17.0 and macOS 14.0), and the full
  test suite also passes on the iOS Simulator.

### Correctness you can check

- **A CPU reference for everything.** Every color operation has a double-precision CPU implementation. The GPU must
  match it within 2×10⁻³ for Rec.709, HLG, and PQ inputs. Streaming exports measure 44–46 dB PSNR against the CPU
  reference.
- **Independent goldens.** Transfer functions, matrices, white balance, and Oklab are checked against values
  generated with `colour-science`. The solver is checked against a NumPy oracle. CI regenerates both and fails if
  they drift.
- **Deterministic output.** Reduction orders are fixed, the PRNG is seeded (SplitMix64), the JSON encoding is
  canonical, and LUT IDs are content-derived. The same input gives the same timeline, and the solver's results are designed to reproduce across hosts.
- **Stateless and concurrency-safe.** The pipeline is an `actor`. Looks are pure values. The Look layer has no global
  or static caches, and a lint in CI enforces this.

### Professional color science

- Grading happens in **DaVinci Wide Gamut / Intermediate**, a scene-referred working space with room for log and HDR
  sources. Perceptual measurements use **Oklab**. White balance uses **Bradford** adaptation along the Planckian
  locus.
- LUTs use **exact tetrahedral interpolation**, and output tone mapping desaturates highlights and out-of-gamut
  values smoothly instead of clipping them.

---

## Quick start

### Command line

```bash
swift build -c release

.build/release/autocolor grade clip1.mp4 clip2.mp4 -d graded           # batch grade into ./graded
.build/release/autocolor grade swing.mov --look warm-film --look-strength 0.8 -o graded/swing.mov
.build/release/autocolor grade clip.mp4 --hdr                           # deliver Rec.2020 HLG instead of SDR Rec.709
.build/release/autocolor grade clip.mp4 --look-file show_lut.cube       # use your own look
.build/release/autocolor convert look.cdl look.clf                      # convert between look formats
.build/release/autocolor looks                                          # list presets and supported formats
```

| Option | Values |
|---|---|
| `--look` | `teal-orange` (default), `warm-film`, `cool-noir`, `none` |
| `--look-strength` | `0` … `1` |
| `--look-file` / `--look-space` | any supported look file, plus its color space when the file does not carry one |
| `--hdr` | deliver Rec.2020 HLG |
| `--codec` | `hevc10` (default), `hevc8`, `prores422`, `prores422hq` |
| `--strategy` | `analytical`, `refined` (default) |
| `--save-timeline` | write the editable grade as canonical JSON |
| `--export-lut` | write a DWG/DI `.cube` plus a manifest of the mid-clip grade |

### Swift

```swift
// Package.swift
.package(url: "https://github.com/thecolorblue/AutoColorKit.git", branch: "main")
```

```swift
import AutoColorKit
import AutoColorCore

let pipeline = AutoColorPipeline(lutAssetRoot: assetsDirectory)
let config = ColorPipelineConfiguration(
    output: .recommended(input: .rec2020HLG, output: .rec709SDR)   // HDR phone clip → SDR delivery
)

// 1. Analyze: detect shots, measure keyframes, solve a validated per-shot grade.
let (scene, timeline, _) = try await pipeline.analyze(assetURL: inputURL, config: config) { progress in
    print("analyzing \(Int(progress * 100))%")
}

// 2. Export: stream through the GPU into a .mov with audio passthrough.
try await pipeline.export(assetURL: inputURL, outputURL: outputURL, timeline: timeline, config: config)

// Or preview live in AVPlayer with the exact same render path.
let composition = try await pipeline.makeVideoComposition(asset: AVURLAsset(url: inputURL),
                                                          timeline: timeline, config: config)

try await scene.proxyStore.close()
try await scene.recordStore.close()
```

---

## Architecture

```
AutoColorKit         AutoColorPipeline actor: analyze → editable timeline → export / preview / exportLUT
 ├─ AutoColorStrategies  analytical baseline, coordinate-descent refinement, temporal smoothing,
 │                       Sliced-OT reference matching, full-resolution validation + fallback, advisor
 ├─ AutoColorAnalysis    two-pass analyzer, cut/dissolve/flash detector, keyframe statistics,
 │                       Vision priors + skin mask, disk-spilling proxy and record stores
 ├─ AutoColorRender      Metal shader + processor, streaming exporter, AVFoundation compositor,
 │                       capacity controller, GPU HDR statistics, Look compiler/renderer
 └─ AutoColorCore        color science (transfer functions, gamuts, Oklab, white balance, tone mapping),
                         grade model, timeline, LUTs, Look layer + interchange formats, canonical JSON
autocolor            command-line tool
```

Each module depends only on the modules below it. `AutoColorCore` is pure Swift and needs no GPU, so it can be used
on its own for LUT and look work.

---

## Building and testing

```bash
swift build
swift test --enable-code-coverage
python3 Tools/check_coverage.py "$(swift test --show-codecov-path)"   # ≥ 80% per library module
python3 Tools/lint_statelessness.py                                   # Look layer has no global state
```

Line coverage: Core 91.3%, Analysis 96.3%, Strategies 95.3%, Render 83.5%, Kit 84.8%.

The suite covers golden color-science anchors, CPU/GPU parity, real encoder round trips (HEVC Main10, HEVC 8-bit,
ProRes), the shot detector's edge cases, solver goldens, intent preservation for night and stage-light scenes,
timeline save, reload, and invalidation, and fuzzing of every look format with malformed input.

> **Troubleshooting:** if `autocolor` segfaults right after you change a public struct in a library module,
> SwiftPM's incremental build has left the CLI compiled against the old layout. Run
> `rm -rf .build/release/autocolor.build && swift build -c release`, or `swift package clean`.

## Further reading

- `Docs/verification-status.md`: the full support matrix, measured timings, and verification commands
- `Docs/environment.md`: the reference build and test host

## License

AutoColorKit is released under the [MIT License](LICENSE).
