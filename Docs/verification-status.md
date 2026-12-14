# Verification status (AutoColorKit v1.5)

Date: 2026-12-11 · Host: `Docs/environment.md`

## Commands (all run on this host)

| Command | Result |
|---|---|
| `swift build` | Build complete, no warnings in library targets |
| `swift test --enable-code-coverage` | 209 tests in 50 suites, no known issues (SD-1 and SD-2 resolved); same result on the iOS 26.4 Simulator |
| `python3 Tools/check_coverage.py "$(swift test --show-codecov-path)"` | Core 91.3%, Analysis 96.3%, Strategies 95.4%, Render 83.3%, Kit 83.0% (all ≥ 80%) |
| `python3 Tools/lint_statelessness.py` | OK (20 files) |
| `.venv-golden/bin/python Tools/golden/generate_golden.py` | regenerates `colour_g10.json`; verifies canonical fixtures |
| `python3 Tools/golden/make_format_corpus.py` | regenerates the interchange-format corpus |
| `python Tools/conformance/generate_solver_goldens.py` | regenerates `solver_goldens.json` (NumPy) |
| `xcodebuild … generic/platform=iOS … IPHONEOS_DEPLOYMENT_TARGET=17.0 build` | BUILD SUCCEEDED |
| `xcodebuild … platform=macOS … MACOSX_DEPLOYMENT_TARGET=14.0 build` | BUILD SUCCEEDED |
| `swift build -c release && .build/release/autocolor looks` | OK |

## Supported matrix (verified on host)

- **Inputs:** Rec.709 (BT.1886 / power 2.4), Display P3 (strict P3_D65 + SDR transfer), Rec.2020 HLG / PQ, Apple Log (QuickTime
  metadata), Dolby Vision 8.4 (HLG base layer, `dolbyVisionBaseLayerUsed`), DWG/DI, DWG linear, ACEScg / ACEScct / ACEScc,
  S-Log3, LogC3 EI800, Canon Log 3. 8/10-bit 4:2:0 biplanar, BGRA, RGBA half.
- **Outputs:** HEVC Main10 (x420), HEVC 8-bit (BGRA), ProRes 422 / 422 HQ / 4444 (RGBA half); Rec.709 SDR, Rec.2020 HLG/PQ,
  Display P3 SDR; MaxCLL two-pass for HDR.
- **Look formats:** `.look.json`, `.cube`, `.cdl/.cc/.ccc`, `.clf`, `.ctf`, `.spi1d`, `.spi3d`, `.3dl`, `.csp`, `.acv`, HaldCLUT PNG/TIFF
  (read/write), HDR10+ JSON (read).
- **GPU surfaces for looks:** `bgra8Unorm`, `rgba16Float`, `rgba32Float`; `CVPixelBuffer` BGRA, 64RGBAHalf, 128RGBAFloat, 8/10-bit
  4:2:0 and 10-bit 4:2:2 (video/full).

## Measured host limits and timings

| Measurement | Value |
|---|---|
| 65³ `.cube` parse | 40 ms (target < 100 ms) |
| `LookCompiler.compile` (analytic, 10 ops) | 0.25 ms (target < 50 ms) |
| `CompiledLook.updating(look:)` | 0.012 ms (target < 1 ms) |
| 4K RGBA16F look apply (GPU time) | 28.7 ms |
| Real footage `IMG_0909.MOV` (1080p HLG, 10 s, 602 frames) | analysis 36.6 s, export 34.1 s (incl. full-resolution validation), peak footprint 185 MB |
| F.2 fixture 7 (1080p, 1440 frames) export footprint growth after warm-up | 5.9 MB (peak 265 MB) |
| Streaming PSNR vs CPU reference (HEVC Main10) | SDR 44.6 dB, HLG 45.8 dB |

## Documented extensions

`ToneMappingMode.hdrToSDR`; `CinematicLook` creative looks; `.clamp` and `.gamutMap` operations; `TransferCurve` variants;
`FilmFade.contrast`, `SplitTone.globalSaturation/saturatedScale`; `autocolor convert`; `LookShaderLibrary(device:library:)`.

## Known specification defects

SD-1 (HLG γ anchor), SD-2 (evaluation-order stability; resolved by solver restarts, README decision 25), SD-3 (WB normalization bias), SD-4 (Vision label table vs
host taxonomy), SD-5 (Jacobi skip threshold), SD-6 (Canon Log 3 code-value convention). See `Docs/spec-defects.md`.

## Manual / Deferrable Checks (UPDATES.md §"Manual / Deferrable Checks")

UPDATES.md classifies these as manual or deferrable and asks for their status to be recorded here. Status as of 2026-12-12:

| Check (UPDATES.md wording) | Done on this host | Still requires a person / hardware |
|---|---|---|
| iPhone hardware runtime and performance | Full suite passes on the iOS 26.4 Simulator (209 tests); iOS 17 device build succeeds | Timing on a physical iPhone (none attached) |
| Instruments memory / zero-allocation trace | `bench-look` footprint is flat at 40.3 / 40.5 / 41.1 MB over 100 / 1,000 / 3,000 frames. 1080p grade peak is flat at 197 / 182 / 183 MB over 1 / 10 / 30 min. The Instruments *Allocations* template hung the launched process on this host | Allocations-template trace on a device |
| Metal System Trace | `xctrace` Metal System Trace of `bench-look`: 1,506 command buffers, 0 errors, GPU interval median 0.80 ms / p95 7.55 ms | — |
| EDR visual agreement, playback vs export | Numerical playback-vs-export parity ≤ 1e-4 (test, macOS and simulator) | Visual check on an EDR display |
| Cross-tool comparison: DaVinci Resolve and OpenColorIO (`.cube`, `.clf`, `.cdl`) | OpenColorIO 2.6: max error 4.5e-6 / 2.8e-6 / 9.3e-6 (`Tools/crosscheck/ocio_crosscheck.py`, also in CI) | Resolve import of `Tests/AutoColorCoreTests/Golden/crosscheck/*` (not automated: enabling Resolve scripting changes the user's Resolve settings) |
| Real-footage aesthetic and skin-tone review (licensed SDR / HDR / log) | Pipeline runs on the repo's real phone clips (README "Example outputs") | Human review on licensed footage. Sourcing: Apple ProRes RAW / Apple Log samples, ARRI and Sony camera samples, Blackmagic RAW samples, Netflix Open Content (Sol Levante, Meridian) for HDR PQ |

Long-duration runs (1 / 10 / 30 min 1080p, 4K HLG, PQ) are no longer deferred; results are in README "Measured evidence".

## Update — 2026-12-12

Closed since the first version of this page (details in README decisions 15–23 and "Measured evidence"):

- iOS 26.4 Simulator: the full suite passes.
- Metal System Trace: 0 command-buffer errors.
- Steady-state memory is flat from 100 to 3,000 frames.
- Long runs completed: 1-, 10- and 30-minute 1080p, plus 4K HLG and PQ.
- Memory leaks found and fixed (README decision 24). 1080p peak footprint is flat across durations: 197 / 182 / 183 MB
  for 1 / 10 / 30 minutes (was 2.6 GB at 30 minutes).
- OCIO 2.6 cross-check, statelessness lint and golden regeneration run in CI.
- The Vision label decision is recorded.
- SD-1 is resolved. SD-2 is resolved by solver restarts and a 200-evaluation default (README decision 25).

Still open:

- Items that need a person or hardware: EDR visual check, aesthetic review on licensed footage, physical-iPhone timing, Resolve import.
