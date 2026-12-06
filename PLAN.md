# AutoColorKit — Automatic Video Color Correction Swift Library Plan

## Goal Description

Build a native **Swift 6** automatic video color correction library (**AutoColorKit**) for **macOS 14+ and iOS 17+**, suitable for integration into professional NLEs. Prioritize correct color management, conservative automatic correction, temporal stability, editable grades, and bounded streaming memory. Resolve-inspired controls and workflows are design references; exact Resolve rendering equivalence is not assumed.

The library supports automatic balance, scene-aware low-light correction, reference matching, optional semantic direction, non-destructive primary controls, LUTs, and SDR/HDR delivery. Preserve intentional darkness and colored lighting when evidence for correction is weak. Low-light correction cannot recover clipped or absent information; control noise amplification and report confidence.

### Confirmed Decisions

- **Working space:** DaVinci Wide Gamut (DWG) / DaVinci Intermediate (DI), with linear DWG for appropriate operations and ACEScg as an optional interchange space.
- **Targets:** Swift 6, iOS 17+, macOS 14+. Detect GPU, codec, and optional API capabilities independently of OS version.
- **Package:** AutoColorKit, distributed with SwiftPM.
- **Execution:** Once approved for implementation, implement all five phases autonomously, with verification gates in each phase. Record hardware-dependent or manual checks that cannot run; do not claim full verification based only on unit tests.

---

## Color and Rendering Contracts

### 1. Working Space and Luminance Units

- Implement published Blackmagic v1.1 DWG/XYZ matrices and DI transfer functions, including their linear branches. DI constants: `A = 0.0075`, `B = 7.0`, `C = 0.07329248`, `M = 10.44426855`, `LIN_CUT = 0.00262409`, `LOG_CUT = 0.02740668`; linear 0.18 encodes to approximately 0.336043.
- DWG/DI does not define an absolute nits scale. Internal grading values are scene-relative linear DWG, with nominal middle grey 0.18 and reference white 1.0 under the selected normalization. Preserve finite negative and above-one values through intermediate transforms; do not assume every source conversion produces positive channels or clamp to a LUT domain globally.
- Every input transform declares whether its source is scene-referred or display-referred. PQ decoding yields absolute display luminance; its conversion into the grading domain must use an explicit normalization and rendering assumption. HLG requires a declared reference display peak, surround/system-gamma policy, and OOTF handling. Already rendered SDR also needs an explicit inverse-rendering assumption. Do not label transfer-function inversion alone as recovery of original scene light.
- `ColorPipelineConfiguration` separates input interpretation, working normalization, creative grade, and output rendering. `OutputConfiguration` contains primaries, transfer function, reference-white nits, peak nits, tone/gamut mapping, and HLG viewing assumptions.
- Default delivery targets: SDR reference white 100 nits; HDR reference white 203 nits and peak 1000 nits, with configurable peaks such as 4000 nits. In a display-linear normalization where 1.0 equals 203 nits, 10.0 equals 2030 nits, not 10,000. Scene-relative values acquire display luminance through the output rendering transform.
- Exposure and Bradford white-balance adaptation operate in linear DWG. Contrast, pivot, lift/gamma/gain, and shadows/highlights have explicitly documented DI-domain definitions. Define the operation order, parameter units, identity values, and handling of negative values before implementing strategies.
- Define Oklab conversion through the appropriate XYZ/white-point transforms, its normalization, and signed-value behavior. Define the display encoding used for vectorscope skin-hue measurements. Losses must not confuse working-space headroom with output clipping.
- Use documented, independently testable tone/gamut mapping. “DaVinci-style” is an aesthetic objective, not a claim to reproduce proprietary Resolve output transforms.

### 2. Input Profiles and Metadata

`ColorSpaceProfile` describes primaries, white point, transfer function, scene/display reference, YCbCr matrix, range, and any camera encoding variant. A transfer-curve name alone is not a complete input profile.

- Baseline supported combinations: Rec.709 with an explicit transfer interpretation, Display P3, Rec.2020 HLG/PQ, Apple Log with its documented gamut, DWG/DI, and ACEScg with its white-point adaptation.
- Include S-Log3 with explicit S-Gamut3 or S-Gamut3.Cine, ARRI LogC3 with ARRI Wide Gamut 3 and the applicable EI variant, and Canon Log3 with explicitly supported camera-gamut combinations. Implement and independently test their transfer functions and gamut matrices before exposing a combination as supported. Unimplemented variants return an unsupported-profile error.
- Read format-description and per-buffer metadata where available. Return detection evidence/confidence and allow an explicit input override. Missing, contradictory, or ambiguous metadata must not silently select an arbitrary camera-log profile. Any caller-selected fallback is recorded in analysis/export diagnostics.
- Request 10-bit decode for HDR/log sources when supported. Validate actual decoded format, range, bit packing, chroma siting, and attachments. Do not silently fall back to 8-bit HDR processing.
- For iPhone Dolby Vision Profile 8.4, process the HLG-compatible base layer and deliver standard HLG/PQ. Dolby Vision dynamic-metadata authoring is out of scope; do not preserve stale Dolby Vision metadata after grading.

### 3. LUT Contract

- `LUTDescriptor` declares input/output color spaces and encodings, domain bounds, pipeline placement, interpolation, intensity semantics, and whether the LUT includes an output transform. Generic `.cube` files do not establish all of these semantics; require caller configuration when unknown.
- Convert into the declared LUT input space and interpret its output accordingly. DWG/DI residual look LUTs operate between primary grading and output rendering. A LUT that includes output rendering must not receive a second ODT.
- Define explicit out-of-domain behavior: reject, clamp at the LUT boundary with diagnostics, or use a supported shaper/domain mapping. Never silently clamp upstream scene-linear HDR values to [0, 1].
- Support validated 17³/33³ LUT generation, parsing/writing of supported `.cube` forms, domain metadata, CPU tetrahedral interpolation, and GPU agreement. Unsupported forms receive explicit errors.
- Reference-transfer decomposition into primary controls is approximate. Measure its residual error; represent the remaining look in a LUT. An Oklab affine transfer cannot generally be represented exactly by RGB primary sliders plus a 3×3 matrix.
- `exportLUT` requires a selected scene/time or an explicitly constant grade, input/output profiles, domain, and a choice of look-only versus complete transform. Reject requests to encode a changing timeline or spatial/temporal operations in one static LUT. Export a configuration manifest alongside the LUT so another application can reproduce its placement.

### 4. Render and Export Path

```mermaid
flowchart LR
    IN["Decoded source + explicit profile"] --> IDT["Input interpretation / normalization"]
    IDT --> GRADE["Linear DWG and DI primary grade"]
    GRADE --> LUT["Optional LUT with declared spaces"]
    LUT --> ODT["Output rendering, tone and gamut mapping"]
    ODT --> OUT["Encoded SDR or HDR + regenerated metadata"]
```

- Use CVMetalTextureCache for supported YCbCr/BGRA input and output surfaces. Aim to fuse grading and transforms without full-resolution intermediate RGB textures; prove the supported paths in Phase 1.
- Explicitly implement output RGB-to-YCbCr conversion, video/full-range scaling, chroma subsampling/siting, and 10-bit packing for planar encoder surfaces. Select verified output pixel formats and codec combinations; do not assume every encoder accepts every Metal-writable format.
- `VideoGradeExporter` streams reader → renderer → writer, preserves timing/orientation and compatible audio, handles cancellation/errors, and reports progress. Unsupported audio passthrough requires an explicit transcode policy or a clear error.
- Write output primaries, transfer, and matrix tags from the output configuration. Recompute or omit content-dependent HDR metadata invalidated by grading; copying source tags alone is not HDR correctness.
- Offer HEVC Main10 and supported ProRes modes after checking runtime encoder capabilities. Validate the decoded export, not just requested writer settings.
- `MetalVideoCompositor` declares HDR/wide-color support and negotiates actual source/render-context formats. Validate playback against export on EDR hardware; support flags alone do not establish correct presentation.

---

## Analysis and Automatic Strategies

### Scene Detection and Bounded Analysis

- Decode continuously and generate low-resolution cut-detection measurements for every decoded frame in the accuracy mode. Use histogram change with adaptive thresholds and optional feature verification; retain original presentation timestamps.
- Sample richer 256×144 rgba16Float grading proxies within detected shots, preserving HDR headroom. Bound the active proxy window and per-shot sample reservoir. Persist compact scene summaries/keyframes or spill them to disk for long assets.
- An optional fast strided mode must report its reduced cut-detection guarantees. Refining suspected intervals can localize detected cuts, but cannot guarantee discovery of a short shot entirely between samples.
- Treat dissolves, flashes, camera motion, and gradual exposure changes separately from hard cuts. ±1-frame localization applies to specified detectable hard-cut fixtures in accuracy mode; also measure missed cuts and false positives.
- `AnalyzedScene` includes statistics, sample timestamps, confidence, input interpretation, semantic priors, and references to bounded proxy storage. Whole-video processing must not require all proxies in RAM.

### Strategy 1: Analytical Baseline

- Aggregate scene-relative luminance and DI percentiles, Oklab moments, illuminant estimates, darkness/noise indicators, and output-aware headroom metrics.
- Produce a conservative exposure/white-balance/contrast baseline with bounded changes. Low-confidence illuminant estimates reduce correction strength. Darkness tiers modulate exposure and shadow recovery subject to noise and intent constraints.
- For references, fit an Oklab Monge-Kantorovich linear transfer and project approximately into supported controls. Track approximation error and optionally retain a residual LUT.
- This strategy is deterministic and offline. Speed is measured separately for analysis and solving; gray-world assumptions are not treated as reliable artistic intent detection.

### Strategy 2: Bounded Iterative Refinement

- Start with a documented 14-scalar optimization subset: exposure, contrast, pivot, temperature, tint, saturation, vibrance, shadows, highlights, scalar master lift/gamma/gain, tone-map knee, and LUT intensity. Fix inactive controls, including LUT intensity when no LUT is present. RGB wheel components and the 3×3 matrix remain editable but outside this initial subset.
- Define each parameter's units, bounds, normalization, and identity in Core. Evaluate the same transform implementation used for rendering, including the selected output mapping and LUT context.
- Minimize weighted exposure, neutral-color, confidence-weighted skin, output-clipping, reference-distance, noise-amplification, and within-shot temporal terms. Normalize losses so weight meanings are stable across HDR/SDR targets.
- Initially use bounded coordinate descent with a fixed evaluation order, a configurable evaluation budget (initial target 40–80 evaluations), improvement tolerance, and early stopping. Alternative Nelder-Mead/SPSA implementations require separate evaluation; stochastic methods use recorded seeds.
- Return the best validated candidate or the analytical baseline on failure/regression. This is local refinement, not a guarantee of global optimality. Report convergence, confidence, and evaluation counts.
- Temporal penalties apply only between keyframes in the same shot, with time-aware scaling. Optional cross-shot matching uses appearance constraints between explicitly related shots; equal grade parameters are not a matching objective.

### Strategy 3: Optional Semantic Advisor

- `ColorAdvisorProvider` accepts structured telemetry and, for image-capable providers, a tone-mapped contact sheet/reference. Support provider-independent adapters and a reference REST implementation without mandatory SDK dependencies.
- Declare provider capabilities and availability. Optional local model adapters are gated by their actual OS/device/model requirements and supported modalities; the iOS 17/macOS 14 baseline must work without them.
- Receive validated structured diagnoses, confidence, bounded suggested parameter changes, and rationale. Semantic guidance influences target selection, constraints, and optimization weights before refinement and LUT synthesis.
- Enforce timeouts, cancellation, schema validation, bounds, and deterministic offline fallback. Semantic output is advisory and can be wrong; it does not guarantee preservation of artistic intent.
- An optional one-pass render-and-critique loop reruns affected optimization, LUT synthesis, temporal smoothing, and validation. Do not append unchecked deltas to a completed grade.

### Strategy 4: Reference LUT and Vision Priors

- Sliced Optimal Transport in normalized Oklab produces a regularized residual 17³/33³ LUT after primary fitting. Use seeded sampling, bounded sample counts, smoothness constraints, gamut checks, and explicit domain handling. Revalidate after primary edits that invalidate the decomposition.
- Vision classification supplies confidence-weighted scene priors; define mappings from supported labels and handle unknown classes.
- `VNDetectFaceRectanglesRequest` supplies face boxes, not skin masks. Add face-landmark-guided candidate regions plus conservative color/texture gating to exclude eyes, hair, and background. Validate across skin tones and lighting; disable or reduce skin losses when mask confidence is inadequate. Do not force all skin pixels onto one hue under intentional colored illumination.

### Default Hybrid Order

1. Resolve input/output contracts and detect shots.
2. Gather bounded statistics, Vision priors, and candidate skin masks.
3. Compute an analytical baseline; obtain optional advisor guidance before refinement.
4. Refine primary controls with the applicable constraints; optionally synthesize a reference residual LUT.
5. Smooth within shots, resetting at hard cuts. Optional related-shot appearance matching is a separate, explicit stage before final validation.
6. Re-evaluate the final timeline after smoothing/matching for clipping, noise amplification, intent preservation, and temporal artifacts; retain a validated fallback on regression.

### Performance Targets

No latency, peak-RAM, or “best quality” figures are established benchmarks yet. Record decoding/cut detection, rich analysis, solving, LUT synthesis, advisor latency, playback, and export separately, plus end-to-end totals. Identify device/OS, codec, resolution, frame rate, duration, shot count, sampling policy, thermal state, and cold/warm caches. Use representative low-memory iPhone and Mac profiles before publishing targets. Local strategies are offline and editable; residual LUTs contain color changes that are not fully expressible as sliders.

---

## Streaming Memory and Resource Lifetimes

- A 3840×2160 rgba16Float frame is approximately 66.3 MB. A tightly packed 4K x420 surface is approximately 24.9 MB before alignment; two concurrent input/output pairs already approach 100 MB. Decoder references, encoder queues, Vision, caches, and runtime overhead add to this.
- Treat the former 80–120 MB ceiling as an unverified aspiration, not a universal guarantee. Phase 1 establishes measured total and incremental process-footprint budgets per device/codec path, including a documented baseline and headroom.
- Bound decoder consumption, GPU submissions, output pools, encoder handoff, proxy reservoirs, LUT caches, and progress-event buffering. Writer readiness alone does not cap all retained surfaces. Prefer asynchronous capacity control compatible with Swift concurrency.
- Retain source buffers, CVMetalTexture wrappers, and other required resources until GPU completion; retain outputs until downstream ownership ends. An autoreleasepool only limits temporary-object lifetimes and is not GPU synchronization.
- Start with one in-flight frame on constrained devices and raise concurrency only within the measured budget. Handle cancellation and failures by releasing every capacity token and owned resource.
- Query available memory/GPU/thermal capabilities with availability checks. Reduce proxy/LUT sizes and concurrency as needed; report unsupported configurations when correctness cannot be preserved within the selected budget.
- Keep live image memory bounded with duration. Timeline metadata may grow with shot count; explicitly account for it and provide disk-backed storage for large projects. Long-clip verification distinguishes intended metadata growth from retained-frame leaks.

---

## Swift Package Structure and Dependencies

```text
color-correction/
├── PLAN.md
├── Package.swift
├── Sources/
│   ├── AutoColorCore/
│   ├── AutoColorRender/
│   ├── AutoColorAnalysis/
│   ├── AutoColorStrategies/
│   └── AutoColorKit/
└── Tests/
    ├── AutoColorCoreTests/
    ├── AutoColorRenderTests/
    ├── AutoColorAnalysisTests/
    └── AutoColorStrategiesTests/
```

Dependency direction (left imports right):

```text
AutoColorRender     -> AutoColorCore
AutoColorAnalysis   -> AutoColorCore, AutoColorRender
AutoColorStrategies -> AutoColorCore, AutoColorAnalysis, AutoColorRender
AutoColorKit        -> all lower-level modules
```

- **Core:** Sendable/Codable grade and timeline models; complete input/output profiles; pipeline configuration; parameter bounds; LUT descriptors/I/O; CPU reference math; device-budget configuration. Separate correction intent/reference from delivery configuration. Define a versioned serialization format and LUT asset references rather than duplicating LUT data per keyframe.
- **Render:** Shared Metal transforms, proxy downsampling, generic loss primitives, texture/pipeline caches, processor, streaming exporter, and compositor. Loss inputs/descriptors live in Core so Render never imports Analysis or Strategies. Package shader resources and verify SwiftPM loading early.
- **Analysis:** Proxy extraction, cut detection, statistics, semantic/mask analysis, and `AnalyzedScene`/proxy-store contracts. Analysis never imports Strategies.
- **Strategies:** Async strategy protocol/configuration, analytical fitting, optimizer, transport LUT synthesis, optional advisor, and hybrid orchestration. Scene detection has one owner in Analysis; standalone strategies consume analyzed scenes.
- **Facade:** `analyze`, `makeVideoComposition`, `export`, and `exportLUT`, with explicit configuration, cancellation, diagnostics, and access to lower-level APIs. Provide a minimal analyze/export facade in Phase 2 so integration is exercised before the final phase.

---

## Phased Implementation Roadmap and Gates

1. **Phase 1 — Contracts, Independent Math Verification, and Streaming Prototype.** Establish the dependency graph, parameter semantics, supported input-profile table, output normalization, LUT contract, and CPU reference math. Implement shared Metal transforms and a minimal SDR/HDR streaming exporter. Gate: independent reference vectors and CPU/GPU agreement pass; decoded output luminance/range/tags are correct; at least one supported 4K SDR and HDR path has a measured resource budget and documented buffer lifetimes. Unavailable device checks remain explicitly open.
2. **Phase 2 — Analysis, Analytical Correction, and Reference LUTs.** Implement continuous cut detection, bounded proxy storage/statistics, the analytical solver, transport LUT synthesis, and minimal facade. Gate: detectable hard cuts meet localization/recall criteria, reference-transfer residuals are measured, LUT domain behavior is correct, and analysis memory is bounded on long assets.
3. **Phase 3 — Vision, Iterative Refinement, and Hybrid Stability.** Implement conservative skin masks, semantic priors, bounded optimization, within-shot smoothing, and optional related-shot matching. Gate: refinement meets the quality fixture thresholds, preserves intentional casts/darkness, limits noise amplification, and avoids cross-cut grade bleeding. Core/Render math tests continue to pass.
4. **Phase 4 — Advisor and NLE Playback Integration.** Implement provider adapters, guidance-before-refinement, optional critique/revalidation, and HDR compositor integration. Gate: malformed/late/unavailable advisor results fall back correctly; minimum-OS builds exclude unsupported optional APIs; playback and export agree for identical configurations, including scrubbing and cancellation.
5. **Phase 5 — Broad Device/Codec Hardening.** Run long-duration SDR/HLG/PQ/log workflows at 480p/1080p/4K, real-footage quality assessment, timeline/LUT interoperability checks, and hardware memory/performance profiling. Publish measured limits and outstanding limitations. Do not defer basic color correctness or resource-lifetime validation to this phase.

---

## Verification Plan

### Automated Correctness and Integration

- **Independent color references:** Store provenance and expected values from published specifications/reference implementations for matrices, transfer functions, camera variants, reference-white normalization, and HLG viewing assumptions. Round trips supplement these tests; they cannot establish correctness alone. Include negative values, breakpoints, HDR peaks, legal-range endpoints, and out-of-gamut colors.
- **Tolerances:** Define per-test absolute/relative numeric tolerances, perceptual metric/scaling, and separate float32, half-float, and encoded-output tolerances before implementation. Avoid one universal Delta-E threshold for unrelated transforms.
- **CPU/GPU parity:** Compare rendering and loss evaluation against independently checked CPU vectors. Verify shader resources load in supported package consumers.
- **Output transforms:** Test monotonic luminance, neutral-axis behavior, hue/gamut behavior, configured white/peak luminance, and finite outputs. Decode exports and inspect actual pixels as well as metadata.
- **LUTs:** Test domain bounds, interpolation, declared-space conversion, shapers where supported, serialization, unsupported-form errors, snapshot export semantics, and prevention of duplicate output transforms.
- **Cuts/timelines:** Test hard cuts at all offsets relative to sampling, short shots, flashes, fades/dissolves, variable frame rates, and smooth exposure changes. Assert ±1-frame localization on designated accuracy-mode hard-cut fixtures, and separately track recall/false positives. Test hard resets and no parameter blending across cuts.
- **Correction quality:** Use known exposure/WB corruption with known targets and fixed quantitative improvement thresholds. Add intentional night scenes, sunsets, stage lighting, varied skin tones, noisy shadows, HDR speculars, and camera motion. Specify acceptable clipping, noise amplification, cast/exposure change, and flicker thresholds per fixture before tuning strategies. Use real-footage review to assess aesthetic intent beyond synthetic recovery.
- **References:** Verify distribution-distance improvement alongside skin, tone, gamut, and temporal constraints; reduced Wasserstein distance alone is not success. Measure primary-projection and LUT approximation errors.
- **Advisor:** Mock capability differences, unavailable models, timeouts, invalid JSON, extreme proposals, and critique loops. Assert deterministic fallback and final validation after all proposed changes.
- **Export identity:** Test a defined same-space bypass configuration with neutral controls and no tone/gamut change. Use codec-specific error limits (initial PSNR target >45 dB only where appropriate). For active ODTs and cross-conversion, compare with expected transformed output instead of source identity.
- **Media integrity:** Verify dimensions, orientation, presentation timing/duration, audio synchronization/passthrough, color tags, cancellation, and writer/reader failure cleanup.

### Hardware Memory and Performance

- Run macOS unit tests with `swift test`; use appropriate Xcode/device integration runs for iOS, Metal/codec capabilities, and EDR. A host-only test run does not verify iPhone behavior.
- Retain 60-frame smoke fixtures, then compare fixed-shot and increasing-shot 1-, 10-, and 30-minute clips with bounded/disk-backed metadata. Measure analysis and export independently and together.
- Sample total `phys_footprint`, growth from the documented baseline, retained surfaces, cache sizes, and in-flight work. Assert Phase 1 device-specific budgets and a steady-state plateau after warm-up, allowing explicitly accounted metadata growth.
- Exercise multiple frame rates/codecs, SDR/HLG/PQ, constrained pool depths, cancellation, and thermal/memory-pressure adaptation. Report unavailable hardware paths rather than silently skipping them as passing.
- Record performance methodology and measured percentiles; replace aspirational timings only with reproducible benchmark results.

### Manual and External Verification

- Inspect real SDR, Apple Log, other supported camera-log, and iPhone HDR footage with scopes and on suitable SDR/HDR displays.
- Load exported LUTs in Resolve with exactly matched input/output spaces, domain, node placement, and rendering configuration. Compare within declared interpolation/encoding tolerances; do not assert equivalence to unrelated Resolve controls or proprietary transforms.
- Profile iPhone and Mac export using Instruments and Metal System Trace. Confirm the measured allocation/lifetime model and identify any codec-required extra surfaces.

### Reference Sources

- [Blackmagic DWG/DI specification v1.1](https://documents.blackmagicdesign.com/InformationNotes/DaVinci_Resolve_17_Wide_Gamut_Intermediate.pdf): matrices, transfer functions, and absence of an intrinsic nits scale.
- [ITU-R BT.2408](https://www.itu.int/pub/R-REP-BT.2408): HDR operational reference-white guidance; record the exact edition used for test fixtures.
- [Apple face-rectangle request](https://developer.apple.com/documentation/vision/vndetectfacerectanglesrequest): face boxes, not skin segmentation.
- [Metal command-buffer resource retention](https://developer.apple.com/documentation/metal/mtlcommandbuffer/retainedreferences): resource lifetime requirements.
