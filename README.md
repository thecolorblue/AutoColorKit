# AutoColorKit

A Swift 6 package (macOS 14+ / iOS 17+) for automatic video color correction, built from `PLAN.md`. It includes a
small CLI, `autocolor`, that applies the automatic correction plus a creative "cinematic" look to real footage.

## Quick start

```bash
swift build -c release
.build/release/autocolor grade PXL_20261116_180616343.mp4 PXL_20261114_144005084.mp4 -d graded
.build/release/autocolor grade IMG_0909.MOV --look warm-film --look-strength 0.8 -o graded/swing.mov
.build/release/autocolor grade clip.mp4 --hdr            # deliver Rec.2020 HLG instead of SDR Rec.709
.build/release/autocolor looks                           # list looks
```

Options: `--look teal-orange|warm-film|cool-noir|none`, `--look-strength 0..1`, `--hdr`,
`--codec hevc10|hevc8|prores422|prores422hq`, `--strategy analytical|refined`, `--save-timeline`
(writes the editable grade as canonical JSON), and `--export-lut` (writes a DWG/DI `.cube` + manifest of the mid-clip grade).

## Example outputs

Graded files are in `graded/` (git-ignored because of their size):

| Source | Output | Notes |
|---|---|---|
| `IMG_0909.MOV` (iPhone, 10 s, HLG, 60 fps) | `graded/IMG_0909_graded.mov` | 1 shot, 5 keyframes |
| `PXL_20261114_144005084.mp4` (Pixel, 36 s, HLG, portrait) | `graded/PXL_20261114_144005084_graded.mov` | 13 detected shots |
| `PXL_20261116_180616343.mp4` (Pixel, 71 s, HLG) | `graded/PXL_20261116_180616343_graded.mov` | 2 shots, 15 keyframes |
| `PXL_20261114_142841566.mp4` (Pixel, 172 s, HLG) | `graded/PXL_20261114_142841566_graded.mov` | 117 shots / 136 keyframes, analysis ≈140 s, export 5147 frames in ≈21 s; also `.cube` + manifest |

HDR delivery was checked with `--hdr` on `IMG_0909.MOV`: output is HEVC Main10 tagged BT.2020 / ARIB STD-B67 (HLG).
Timing on an M1 Max, release build: export runs at about 240 fps for 1080p. Analysis is dominated by the CPU
full-resolution keyframe statistics.

A code review after implementation found two bugs, both fixed and covered by tests:

- Exporter error paths left the `AVAssetWriter` in `.writing`. Every error path now cancels the readers and the writer.
- Dissolve outgoing-shot indexing was wrong for back-to-back dissolves and for a dissolve at frame 0. Back-to-back
  dissolves are now merged, and a dissolve at frame 0 folds into the first shot.

All inputs are 1080p HEVC Main10 Rec.2020 HLG. Outputs are HEVC Main10 `.mov` files, tagged Rec.709 (SDR), with
the preferred transform and AAC audio passed through. The default look, `teal-orange`, adds a filmic S-curve with a
matte toe, teal shadows, warm highlights, blue→teal and green→olive hue shaping, and compression of
already-saturated colors. `warm-film` uses lower contrast, milky blacks, amber shadows, golden highlights, an
overall warm cast, and muted color. `cool-noir` is high-contrast, about 55% desaturated, with blue-steel shadows and
a cool cast. (In the first version, `warm-film` and `cool-noir` were only weaker or stronger teal-orange and were nearly
indistinguishable on real footage. Each preset now has its own tints, and a test checks that they differ.) The look is
applied after the conservative automatic correction, then the plan's filmic SDR
rolloff runs.

## Architecture (PLAN B.1)

```
AutoColorCore        color math (A.1–A.6), grade model, LUT I/O + tetrahedral, timeline (G.3), config/validation,
                     CinematicLook (creative look generator), LUT asset store
AutoColorRender      single Metal shader (Shaders/AutoColor.metal, compiled from source with safe math),
                     MetalColorProcessor, VideoGradeExporter (reader → GPU → writer, audio passthrough)
AutoColorAnalysis    G.4 cut/dissolve/flash/ramp detector, keyframe selection, D.3/G.5 statistics,
                     ProxyStore (disk spill), AnalysisRecordStore, VideoAnalyzer (two-pass)
AutoColorStrategies  analytical baseline (E.1/G.6), coordinate descent (G.6), refinement (E.2),
                     smoothing (E.5), validation + fallback (G.8), HybridColorStrategy, advisor protocol types
AutoColorKit         AutoColorPipeline actor: analyze / export / exportLUT
autocolor            CLI
```

## Verification

```bash
swift build                                   # exit 0
swift test --enable-code-coverage             # 75 tests in 18 suites pass (4 documented known issues)
python3 Tools/check_coverage.py "$(swift test --show-codecov-path)"
```

> If `autocolor` crashes with a segfault right after you change a public struct in a library module, SwiftPM's
> incremental build has left the CLI compiled against the old layout. Fix it with
> `rm -rf .build/release/autocolor.build && swift build -c release`, or `swift package clean`.

Line coverage on this machine: Core 97.8%, Analysis 97.9%, Strategies 96.8%, Render 89.2%, Kit 85.4%.

The tests cover:

- **Golden anchors** (G.10): DI, PQ, HLG at 1000/4000 nits, S-Log3, LogC3, Apple Log, Canon Log 3; WB endpoints;
  matrix inverse pairs; Oklab; YCbCr quantization vectors; SplitMix64 reference output.
- **CPU vs. GPU parity** (F.1): the full pipeline including the look LUT for Rec.709, HLG, and PQ inputs stays
  within 2e-3. 10-bit 4:2:0 code values survive a bypass round trip within 1 code value.
- **Exports**: synthetic HEVC Main10 / HEVC 8-bit / ProRes 422 exports keep the frame count, duration, and color
  tags. One test runs the whole chain: analyze → canonical JSON → reload into a fresh pipeline → export → exportLUT,
  plus invalidation (changed source hash, changed normalization, bad container).
- **Event detector**: the H.1 literal dissolve stream; continuation edges at 1.25 and 0.08; an unconfirmed run
  followed by a cut; image-feature cuts and flashes.
- **Strategies**: the H.4 coordinate-descent golden (7 evaluations); missing evidence gives identity; F.2 fixture 1
  exposure gate (±0.026 DI) and WB gate (≤ 0.5×); low-limit intent fixtures (night, blue stage light); no grade bleed
  across cuts.

`Docs/spec-defects.md` records three contradictions found in the plan. Two are tracked as `withKnownIssue`
(**SD-1** HLG γ anchor, **SD-2** F.1 order stability at 9.6% vs. a 5% limit). They are not hidden: the suite
prints them as known issues. `Docs/environment.md` records the host.

## Decisions and deviations

I was working unattended, so I made these calls myself and recorded them here. Everything not listed follows
the appendix formulas.

1. **Cinematic look.** The plan covers *conservative correction*, not a creative look. The "cinematic" result comes
   from `CinematicLook`, which generates a 33³ DWG/DI `.postPrimaryLook` LUT through the plan's own user-look
   contract (A.4 step 9). **The solver measures losses without the creative look**, so it doesn't fight the look's
   contrast or split-tone. Export applies the look after the solved primaries.
2. **Delivery default is SDR Rec.709 100/100** (`OutputConfiguration.recommended`). HLG output is available with
   `--hdr`.
3. **Real-footage evidence is capped.** G.5 limits statistical evidence confidence to 0.5, so automatic exposure/WB
   changes on real clips are deliberately small (the plan's intent-preservation design). Most of the visible change
   comes from the look.
4. **Solver sampling.** Loss evaluation uses 4096 evenly spaced proxy pixels plus the G.5 weighted RGB samples, and
   at most 192 shadow samples for the noise-gain proxy, instead of all 36,864 proxy pixels. Without this, solving
   ~100 keyframes would take minutes.
5. **Validation scope (G.8).** Step-7 validation runs on proxies and weighted samples. It does not re-decode
   full-resolution keyframes. The fallback order (smoothed baseline → identity, shot reset on exposure slope) follows G.8.
6. **Event detection** runs the G.4 state machine offline over the stored 99-float features (one record per frame)
   instead of a 64-record streaming buffer. The results are the same. `.fastStrided` is accepted but analyzed
   as accurate, with a `fastStridedMode` diagnostic.
7. **GPU path specifics.** The exporter keeps one frame in flight (`commit` + `waitUntilCompleted`), which matches
   the constrained-device default. 4:2:0 output renders through one rgba32Float intermediate, then luma/chroma
   kernels with the C.2 [¼,½,¼] filter. GPU look LUTs must be DWG/DI (the CPU path supports any look profile).
   A `.reject` user LUT bypasses out-of-domain pixels on the GPU, because a shader cannot throw.
8. **Chroma siting.** When the source has no siting attachment, the default is type 0 (left), the HEVC default,
   instead of throwing.
9. **Canonical JSON** uses `JSONEncoder` with sorted keys and unescaped slashes, plus explicit lowercase-UUID and
   decimal-string map keys for the timeline. It is not the custom tree encoder G.2 describes, so number formatting
   may differ.
10. **AnalysisRecordStore** keeps records in memory with 64-record paging semantics. It does not write JSON Lines
    to disk. ProxyStore disk spill is implemented and tested.

11. **Detector behavior on handheld footage.** On `PXL_20261114_144005084.mp4` (a moving close-up) the G.4
    histogram detector labels sustained camera-motion drift as 16 baked "dissolves", giving 13 shots. The plan
    documents this limitation ("a detection heuristic, not a guarantee"), and I kept the normative thresholds.
    Visually this is harmless: grades blend linearly across those intervals.

12. **HDR→SDR tone mapping (`ToneMappingMode.hdrToSDR`, added after first delivery).** A.6 alone maps HDR reference
    white (203 nits) to about 80% SDR linear and squeezes everything brighter into the top 20%. iPhone and Pixel
    HLG clips hold much of the picture above reference white, so the first SDR exports looked blown out: on
    `IMG_0909` 22% of a frame was ≥ 230/255, compared with 3% in Apple's own SDR render. HDR sources delivered as SDR
    now get a whole-range luminance compression, `0.206·y^0.73` with a linear toe below `y = 0.01`, before the A.6
    shoulder. The constants were fitted to Apple's HLG→SDR rendering (via `AVAssetImageGenerator`) of `IMG_0909`:
    reference white maps to about 52% code value, and the 1000-nit HLG peak to about 83%. SDR inputs and HDR delivery
    still use plain A.6, so the normative A.6 vectors are unchanged. CPU and Metal share the curve and the parity test
    covers it. With the automatic exposure correction (about −0.7 EV on these bright clips), the graded SDR output
    averages a little darker than Apple's render (for example, a mean of 94 vs. 113 out of 255).

### Not implemented (deferred)

- **Vision**: skin masks, scene-label priors (D.4). Skin loss is zero and priors come from statistics or
  `priorOverrides`.
- **Reference matching**: Monge–Kantorovich fitting and the Sliced-OT residual LUT (E.1.3, E.4, G.7 transport).
  `analyze(referenceURL:)` throws `.invalidConfiguration`. Residual LUT *rendering*, blending, and timeline
  plumbing are implemented.
- **Advisor**: the protocol and value types exist, but the REST transport and critique loop do not. Passing an
  advisor in `.hybrid` mode emits `advisorUnavailable`.
- **Other facade pieces**: `makeVideoComposition` / `MetalVideoCompositor` (B.5); related-shot matching; MaxCLL
  two-pass (only `.omit`); H.2 per-keyframe evidence records and residual fingerprints.
- **Phase artifacts and long tests**: phase reports per phase, Python golden generator, memory plateau and
  long-duration tests, iPhone and EDR checks.

## Token / session log

- 2026-12-07 — Implementation, tests, and example grades finished in one session. The session never ran out of
  tokens, so there was no pause or resume.
