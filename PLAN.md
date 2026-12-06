# AutoColorKit — Automatic Video Color Correction Swift Library Plan

## Goal Description

Build a native **Swift 6** automatic video color correction library (**AutoColorKit**) for **macOS 14+ and iOS 17+**, suitable for integration into professional NLEs. Prioritize correct color management, conservative automatic correction, temporal stability, editable grades, and bounded streaming memory. Resolve-inspired controls and workflows are design references; exact Resolve rendering equivalence is not assumed.

The library supports automatic balance, scene-aware low-light correction, reference matching, optional semantic direction, non-destructive primary controls, LUTs, and SDR/HDR delivery. Preserve intentional darkness and colored lighting when evidence for correction is weak. Low-light correction cannot recover clipped or absent information; control noise amplification and report confidence.

### Confirmed Decisions

- **Working space:** DaVinci Wide Gamut (DWG) / DaVinci Intermediate (DI), with linear DWG for appropriate operations and ACEScg as an optional interchange space.
- **Targets:** Swift 6, iOS 17+, macOS 14+. Detect GPU, codec, and optional API capabilities independently of OS version.
- **Package:** AutoColorKit, distributed with SwiftPM.
- **Execution:** Once approved for implementation, implement all five phases autonomously, with verification gates in each phase. Record hardware-dependent or manual checks that cannot run; do not claim full verification based only on unit tests. Each gate criterion is labeled **[blocking]** (must pass on available hardware or synthetic fixtures before the next phase starts) or **[deferrable]** (requires unavailable hardware, displays, or human review; recorded as open and does not block). When a deferrable measurement is missing, later phases use the documented conservative default, never an assumed value.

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
- Content light level metadata (MaxCLL/MaxFALL) describes the graded output, but writer/encoder settings are fixed before the first frame, so a single streaming pass cannot measure it in time. Select one policy explicitly per export: (a) two-pass export (measure, then encode), (b) a conservative estimate from full-resolution analysis maxima passed through the final grade and output transform (never from area-averaged proxies), or (c) omit the values. Record the chosen policy in export diagnostics.
- Offer HEVC Main10 and supported ProRes modes after checking runtime encoder capabilities. Validate the decoded export, not just requested writer settings.
- `MetalVideoCompositor` declares HDR/wide-color support and negotiates actual source/render-context formats. Validate playback against export on EDR hardware; support flags alone do not establish correct presentation.

---

## Analysis and Automatic Strategies

### Scene Detection and Bounded Analysis

- Decode continuously and generate low-resolution cut-detection measurements for every decoded frame in the accuracy mode. Use histogram change with adaptive thresholds and optional feature verification; retain original presentation timestamps.
- Sample richer 256×144 rgba16Float grading proxies within detected shots, preserving HDR headroom. Bound the active proxy window and per-shot sample reservoir. Persist compact scene summaries/keyframes or spill them to disk for long assets.
- Proxies are for tone/color distribution only. Area-averaged downsampling hides noise and specular clipping, and makes faces too small for landmarks. Therefore:
  - **Noise:** estimate from full-resolution tiles (e.g., flat-region or high-pass residual statistics in shadows/midtones) collected during decode, stored as per-keyframe noise profiles keyed by luminance band.
  - **Clipping/headroom:** compute max and high-percentile (e.g., 99.9th) channel statistics from full-resolution or max-pooled reductions during decode, not from area-averaged proxies.
  - **Vision/skin:** run Vision on a separate, larger per-keyframe sample (initially long edge ≥ 1024 px, orientation-aware), then map masks down to proxy resolution for loss evaluation. These samples count against the analysis memory budget and are released after mask extraction.
  - Loss evaluation in Strategy 2 uses these full-resolution-derived statistics for the noise and clipping terms, with the proxy used only to predict how the candidate grade shifts them.
- An optional fast strided mode must report its reduced cut-detection guarantees. Refining suspected intervals can localize detected cuts, but cannot guarantee discovery of a short shot entirely between samples.
- Treat dissolves, flashes, camera motion, and gradual exposure changes separately from hard cuts. ±1-frame localization applies to specified detectable hard-cut fixtures in accuracy mode; also measure missed cuts and false positives.

### Transition and Keyframe Grade Policy

Each detected event type has a defined grade behavior:

- **Hard cut:** reset; no smoothing or interpolation across the boundary.
- **Dissolve/fade:** treat the outgoing and incoming segments as separate shots. Each source keeps its own grade. During the transition interval, blend the two *graded outputs* by the detected mix ratio when per-source frames are available (composition-level dissolves). For baked-in dissolves in a single source, interpolate grade parameters linearly across the detected interval, from the outgoing grade to the incoming grade. Never derive a grade by analyzing the mixed frames themselves.
- **Flash/strobe:** exclude flagged frames from statistics and optimization. Hold the surrounding grade through the flash rather than reacting to it.
- **Gradual exposure/illuminant change (e.g., auto-exposure ramp, walking between rooms):** place additional keyframes within the shot at measured change points. Correction follows the ramp only to the degree that it counteracts an unintended change (bounded by confidence); otherwise preserve it.
- **Per-frame evaluation:** grades are defined at keyframes and interpolated per frame within a shot using a documented, monotone, overshoot-free scheme (initially linear in parameter space, with parameters in their normalized units). Interpolation never crosses a hard cut. Interpolation lives in Core so playback and export evaluate identical per-frame grades.
- `AnalyzedScene` includes statistics, sample timestamps, confidence, input interpretation, semantic priors, and references to bounded proxy storage. Whole-video processing must not require all proxies in RAM.

### Strategy 1: Analytical Baseline

- Aggregate scene-relative luminance and DI percentiles, Oklab moments, illuminant estimates, darkness/noise indicators, and output-aware headroom metrics.
- Produce a conservative exposure/white-balance/contrast baseline with bounded changes. Low-confidence illuminant estimates reduce correction strength. Darkness tiers modulate exposure and shadow recovery subject to noise and intent constraints.
- For references, fit an Oklab Monge-Kantorovich linear transfer and project approximately into supported controls. Track approximation error and optionally retain a residual LUT.
- This strategy is deterministic and offline. Speed is measured separately for analysis and solving; gray-world assumptions are not treated as reliable artistic intent detection.

### Strategy 2: Bounded Iterative Refinement

- Start with a documented 10-scalar optimization subset chosen to avoid redundant parameters: exposure, contrast, temperature, tint, saturation, vibrance, shadows, highlights, scalar master lift, and scalar master gamma. The following are fixed during optimization:
  - **Pivot** stays at DI 0.336043 (linear 0.18). In the DI log segment, moving the pivot with contrast ≠ 1 is equivalent to an offset, which is equivalent to exposure.
  - **Master gain** stays at identity, because it overlaps exposure.
  - **Tone-map knee and all other output-rendering parameters** belong to the delivery configuration and stay constant across the timeline. Optimizing them would make the output transform vary per scene and mix creative-grade and output-rendering parameters. Fit headroom with highlights/exposure instead.
  - **LUT intensity** applies only to a caller-supplied look LUT. It is optimized only when one is present and the caller opts in. It never refers to the residual LUT, which is synthesized after refinement (Strategy 4).
  - RGB wheel components, master gain, pivot, and the 3×3 matrix remain user-editable but outside the optimization subset.
- Document the subset's residual couplings (shadows/highlights vs. lift/gamma) and verify on fixtures that solutions are stable to evaluation order (e.g., two different fixed orders produce losses within tolerance). If not, drop or tie the coupled parameter.
- Define each parameter's units, bounds, normalization, and identity in Core. Evaluate the same transform implementation used for rendering, including the fixed output mapping and any user LUT context.
- Minimize weighted exposure, neutral-color, confidence-weighted skin, output-clipping, reference-distance, noise-amplification, within-shot temporal, and **baseline-deviation** terms. Normalize losses so weight meanings are stable across HDR/SDR targets.
- **Intent preservation:** the exposure and neutral-color terms push dark scenes brighter and colored light toward neutral. The baseline's conservativeness must therefore bind the refinement:
  - The baseline-deviation term penalizes normalized distance from the analytical baseline. Its weight increases as illuminant, darkness-intent, and semantic confidence decrease.
  - A confidence-scaled trust region bounds each parameter's deviation from the baseline; at low confidence, the trust region shrinks toward the baseline.
  - The exposure and neutral-color terms are themselves scaled by the corresponding confidence, so a low-confidence cast or deliberate darkness contributes little pull.
- Define the **intent-preservation metric** used in final validation: per keyframe, the change in mean DI luminance and in Oklab chroma offset of the dominant illuminant relative to the source, compared against per-confidence-tier limits. Exceeding a limit is a regression that triggers fallback.
- Initially use bounded coordinate descent with a fixed evaluation order, a configurable evaluation budget, improvement tolerance, and early stopping. Size the budget for at least 3 full sweeps (≈ 2 evaluations per active parameter per sweep; initially 60–100 evaluations for 10 parameters) and verify convergence on fixtures before lowering it. Alternative Nelder-Mead/SPSA implementations require separate evaluation; stochastic methods use recorded seeds.
- Return the best validated candidate or the analytical baseline on failure/regression. This is local refinement, not a guarantee of global optimality. Report convergence, confidence, and evaluation counts.
- Temporal penalties apply only between keyframes in the same shot, with time-aware scaling. Optional cross-shot matching uses appearance constraints between explicitly related shots; equal grade parameters are not a matching objective.

### Strategy 3: Optional Semantic Advisor

- `ColorAdvisorProvider` accepts structured telemetry and, for image-capable providers, a tone-mapped contact sheet/reference. Support provider-independent adapters and a reference REST implementation without mandatory SDK dependencies.
- Declare provider capabilities and availability. Optional local model adapters are gated by their actual OS/device/model requirements and supported modalities; the iOS 17/macOS 14 baseline must work without them.
- Receive validated structured diagnoses, confidence, bounded suggested parameter changes, and rationale. Semantic guidance influences target selection, constraints, and optimization weights before refinement and LUT synthesis.
- Enforce timeouts, cancellation, schema validation, bounds, and deterministic offline fallback. Semantic output is advisory and can be wrong; it does not guarantee preservation of artistic intent.
- An optional one-pass render-and-critique loop reruns affected optimization, LUT synthesis, temporal smoothing, and validation. Do not append unchecked deltas to a completed grade.

### Strategy 4: Reference LUT and Vision Priors

- Sliced Optimal Transport in normalized Oklab produces a regularized residual 17³/33³ LUT after primary fitting. Use seeded sampling, bounded sample counts, smoothness constraints, gamut checks, and explicit domain handling.
- The residual LUT is fitted only after the primaries are final (after refinement, and after advisor critique if enabled). Its intensity is fixed at 1.0 and is not an optimization parameter. Any later primary edit marks the residual LUT stale. It must then be refitted, or removed with a diagnostic, before export.
- Vision classification supplies confidence-weighted scene priors; define mappings from supported labels and handle unknown classes.
- `VNDetectFaceRectanglesRequest` supplies face boxes, not skin masks. Add face-landmark-guided candidate regions plus conservative color/texture gating to exclude eyes, hair, and background. Validate across skin tones and lighting; disable or reduce skin losses when mask confidence is inadequate. Do not force all skin pixels onto one hue under intentional colored illumination.

### Default Hybrid Order

1. Resolve input/output contracts and detect shots.
2. Gather bounded statistics, Vision priors, and candidate skin masks.
3. Compute an analytical baseline; obtain optional advisor guidance before refinement.
4. Refine primary controls with the applicable constraints, baseline-deviation regularization, and confidence-scaled trust region.
5. Smooth within shots according to the Transition and Keyframe Grade Policy, resetting at hard cuts. Optional related-shot appearance matching is a separate, explicit stage.
6. With primaries frozen, optionally synthesize the reference residual LUT.
7. Re-evaluate the final timeline for clipping, noise amplification, the defined intent-preservation metric, and temporal artifacts. On regression, fall back per keyframe to the smoothed analytical baseline (also validated), then to identity.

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

1. **Phase 1 — Contracts, Independent Math Verification, and Streaming Prototype.** Establish the dependency graph, parameter semantics, supported input-profile table, output normalization, LUT contract, and CPU reference math. Implement shared Metal transforms and a minimal SDR/HDR streaming exporter. Define the HDR content-light-level policy. Begin the fixture plan (see Test Fixtures): generate the synthetic fixture suite and record the real-footage sourcing list.
   - [blocking] Independent reference vectors and CPU/GPU agreement pass.
   - [blocking] Decoded output luminance/range/tags are correct on the host Mac.
   - [blocking] At least one supported 4K SDR and HDR path on the host Mac has a measured resource budget and documented buffer lifetimes.
   - [deferrable] iPhone and other device budgets. Until they are measured, constrained-device defaults are one in-flight frame, minimum output-pool depth, and 17³ LUTs.
2. **Phase 2 — Analysis, Analytical Correction, and Reference LUTs.** Implement continuous cut detection, transition/flash classification, keyframe interpolation, bounded proxy storage/statistics, full-resolution noise and clipping statistics, the analytical solver, transport LUT synthesis, and minimal facade.
   - [blocking] Detectable hard cuts meet localization/recall criteria on synthetic fixtures.
   - [blocking] Reference-transfer residuals are measured, and reference matching improves distribution distance while meeting tone, gamut, and temporal constraints. Skin constraints are out of scope until Phase 3.
   - [blocking] LUT domain behavior is correct.
   - [blocking] Analysis memory is bounded on long synthetic assets.
3. **Phase 3 — Vision, Iterative Refinement, and Hybrid Stability.** Implement conservative skin masks on dedicated Vision samples, semantic priors, bounded optimization with baseline-deviation regularization and trust region, transition-aware smoothing, and optional related-shot matching. Re-run Phase 2 reference-matching validation with skin constraints enabled.
   - [blocking] Refinement meets synthetic quality-fixture thresholds.
   - [blocking] On synthetic intent fixtures (deliberate casts, underexposure, colored stage light), the intent-preservation metric stays within limits.
   - [blocking] Noise amplification is limited, as measured from full-resolution statistics.
   - [blocking] No grade bleeds across cuts.
   - [blocking] Solutions are stable to evaluation order.
   - [blocking] Core/Render math tests continue to pass.
   - [deferrable] Real-footage intent and skin-tone review.
4. **Phase 4 — Advisor and NLE Playback Integration.** Implement provider adapters, guidance-before-refinement, optional critique/revalidation, and HDR compositor integration.
   - [blocking] Malformed, late, or unavailable advisor results fall back correctly.
   - [blocking] Minimum-OS builds exclude unsupported optional APIs.
   - [blocking] Playback and export produce numerically identical rendered pixels for identical configurations, including scrubbing and cancellation.
   - [deferrable] Visual agreement on EDR displays.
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
- **Test fixtures:** Fixtures are a scheduled deliverable, not an assumption. Phase 1 builds a reproducible synthetic suite, generated by script with recorded seeds:
  - exposure/WB corruptions with known targets;
  - rendered low-light scenes with modeled sensor noise;
  - colored-illuminant scenes;
  - HDR speculars;
  - hard cuts, dissolves, flashes, and ramps.

  Phase 1 also records a sourcing list for licensed real footage (night, stage lighting, sunsets, varied skin tones, camera log). Synthetic fixtures back [blocking] gates. Real footage backs [deferrable] gates and is never committed without a recorded license.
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

---

## Technical Specification Appendix

The following appendices lock down every formula, constant, Swift API contract, file schema, algorithm, and numeric tolerance required to implement AutoColorKit autonomously and deterministically across all five phases. When a specification below appears more specific than the prose above, the specification below is authoritative.

---

### Appendix A — Color Science & Math Specification

#### A.1 Gamut Primaries and Row-Major 3×3 Matrices

All matrices are 3×3 row-major (`v_out = M * v_in`, where `v` is a column vector `(R, G, B)` or `(X, Y, Z)`). White points:
- **D65:** `x = 0.3127, y = 0.3290` (`XYZ = [0.95045593, 1.00000000, 1.08905775]`)
- **D60 (ACES):** `x = 0.32168, y = 0.33767` (`XYZ = [0.95264607, 1.00000000, 1.00882518]`)

Use these exact published/derived matrices (computed in `Double`, stored as `Double` in Core reference math and `Float` in Metal):

| Space | Primaries `(Rx, Ry, Gx, Gy, Bx, By)` | White | `RGB -> XYZ` (row-major) | `XYZ -> RGB` (row-major) |
|---|---|---|---|---|
| **DWG** | `(0.8000, 0.3130, 0.1682, 0.9877, 0.0790, -0.1155)` | D65 | `[[0.70062239, 0.14877482, 0.10105872], [0.27411851, 0.87363190, -0.14775041], [-0.09896291, -0.13789533, 1.32591599]]` | `[[1.51667204, -0.28147805, -0.14696363], [-0.46491710, 1.25142378, 0.17488461], [0.06484905, 0.10913934, 0.76141462]]` |
| **Rec.709** | `(0.6400, 0.3300, 0.3000, 0.6000, 0.1500, 0.0600)` | D65 | `[[0.41239080, 0.35758434, 0.18048079], [0.21263901, 0.71516868, 0.07219232], [0.01933082, 0.11919478, 0.95053215]]` | `[[3.24096994, -1.53738318, -0.49861076], [-0.96924364, 1.87596750, 0.04155506], [0.05563008, -0.20397696, 1.05697151]]` |
| **Display P3** | `(0.6800, 0.3200, 0.2650, 0.6900, 0.1500, 0.0600)` | D65 | `[[0.48657095, 0.26566769, 0.19821729], [0.22897456, 0.69173852, 0.07928691], [0.00000000, 0.04511338, 1.04394437]]` | `[[2.49349691, -0.93138362, -0.40271078], [-0.82948897, 1.76266406, 0.02362469], [0.03584583, -0.07617239, 0.95688452]]` |
| **Rec.2020** | `(0.7080, 0.2920, 0.1700, 0.7970, 0.1310, 0.0460)` | D65 | `[[0.63695805, 0.14461690, 0.16888098], [0.26270021, 0.67799807, 0.05930172], [0.00000000, 0.02807269, 1.06098506]]` | `[[1.71665119, -0.35567078, -0.25336628], [-0.66668435, 1.61648124, 0.01576855], [0.01763986, -0.04277061, 0.94210312]]` |
| **ACEScg** | `(0.7130, 0.2930, 0.1650, 0.8300, 0.1280, 0.0440)` | D60 | `[[0.66245418, 0.13400421, 0.15618769], [0.27222872, 0.67408177, 0.05368952], [-0.00557465, 0.00406073, 1.01033910]]` | `[[1.64102338, -0.32480329, -0.23642470], [-0.66366286, 1.61533159, 0.01675635], [0.01172189, -0.00828444, 0.98839486]]` |
| **S-Gamut3** | `(0.7300, 0.2800, 0.1400, 0.8550, 0.1000, -0.0500)` | D65 | `[[0.70648271, 0.12880105, 0.11517216], [0.27097967, 0.78660641, -0.05758608], [-0.00967785, 0.00460004, 1.09413556]]` | `[[1.50739990, -0.24582214, -0.17161168], [-0.51815173, 1.35539124, 0.12587867], [0.01551170, -0.00787277, 0.91191637]]` |
| **S-Gamut3.Cine** | `(0.7660, 0.2750, 0.2250, 0.8000, 0.0890, -0.0870)` | D65 | `[[0.59908392, 0.24892552, 0.10244649], [0.21507582, 0.88506850, -0.10014432], [-0.03206585, -0.02765839, 1.14878199]]` | `[[1.84677897, -0.52598612, -0.21054521], [-0.44415326, 1.25944290, 0.14939997], [0.04085542, 0.01564089, 0.86820725]]` |
| **AWG3** | `(0.6840, 0.3130, 0.2210, 0.8480, 0.0861, -0.1020)` | D65 | `[[0.63800762, 0.21470386, 0.09774445], [0.29195378, 0.82384104, -0.11579482], [0.00279828, -0.06703424, 1.15329371]]` | `[[1.78906555, -0.48253386, -0.20007579], [-0.63984866, 1.39639996, 0.19443229], [-0.04153155, 0.08233537, 0.87886848]]` |
| **Canon Cinema Gamut** | `(0.7400, 0.2700, 0.1700, 1.1400, 0.0800, -0.1000)` | D65 | `[[0.71604965, 0.12968348, 0.10472280], [0.26126136, 0.86964215, -0.13090350], [-0.00967635, -0.23648164, 1.33521573]]` | `[[1.48981827, -0.26089590, -0.14242652], [-0.45816657, 1.26162778, 0.15962363], [-0.07034967, 0.22155767, 0.77618160]]` |

**Bradford Cone Matrix `M_B`:**
```text
M_B = [[ 0.8951000,  0.2664000, -0.1614000],
       [-0.7502000,  1.7135000,  0.0367000],
       [ 0.0389000, -0.0685000,  1.0296000]]
```
**Bradford CAT `D60 -> D65` (for ACEScg ↔ DWG):**
```text
M_D60_to_D65 = [[ 0.98722401, -0.00611323,  0.01595329],
                [-0.00759837,  1.00186148,  0.00533004],
                [ 0.00307258, -0.00509596,  1.08168060]]
```
RGB-to-DWG conversion is always `M_XYZ_to_DWG * M_CAT * M_src_to_XYZ` (with `M_CAT = I` when source white is D65). DWG luminance `Y_DWG = 0.27411851 * R + 0.87363190 * G - 0.14775041 * B`.

#### A.2 Transfer Functions

All transfer functions preserve finite negative inputs via their linear branch or signed power `copysign(pow(abs(x), p), x)` unless explicitly noted.

1. **DaVinci Intermediate (DI v1.1):**
   - Constants: `A = 0.0075`, `B = 7.0`, `C = 0.07329248`, `M = 10.44426855`, `LIN_CUT = 0.00262409`, `LOG_CUT = 0.02740668`.
   - `encodeDI(L)`: if `L <= LIN_CUT`, return `L * M`; else return `(log2(L + A) + B) * C`.
   - `decodeDI(V)`: if `V <= LOG_CUT`, return `V / M`; else return `pow(2.0, (V / C) - B) - A`.
2. **ST.2084 PQ (absolute luminance in nits `Y_nits` in `[0, 10000]`):**
   - Constants: `m1 = 2610/16384 = 0.1593017578125`, `m2 = 2523/4096 * 128 = 78.84375`, `c1 = 3424/4096 = 0.8359375`, `c2 = 2413/4096 * 32 = 18.8515625`, `c3 = 2392/4096 * 32 = 18.6875`.
   - `decodePQ_nits(N)`: clamp `N' = max(N, 0)`, `p = pow(N', 1/m2)`, `num = max(p - c1, 0)`, `den = c2 - c3 * p`, return `10000.0 * pow(num / max(den, 1e-12), 1/m1)`.
   - `encodePQ_nits(Y_nits)`: `Y = clamp(Y_nits / 10000.0, 0, 1)`, `ym = pow(Y, m1)`, return `pow((c1 + c2 * ym) / (1.0 + c3 * ym), m2)`.
3. **ARIB STD-B67 / BT.2100 HLG:**
   - Constants: `a = 0.17883277`, `b = 0.28466892`, `c = 0.55991073`.
   - `encodeHLG_OETF(E)` (`E` in `[0, 1]`): if `E <= 1/12`, return `sqrt(3 * max(E, 0))`; else return `a * ln(12 * E - b) + c`.
   - `decodeHLG_invOETF(E')`: if `E' <= 0.5`, return `(E' * E') / 3.0` (signed for `E' < 0`: `-E'*E'/3`); else return `(exp((E' - c) / a) + b) / 12.0`.
   - **HLG OOTF (forward, scene-linear `E_rgb` -> display-linear `D_rgb` in nits):** with `L_W = output.peakNits` (default `1000.0`), `gamma_sys = 1.2 + 0.42 * log10(L_W / 1000.0)` (clamped to `[1.0, 1.5]`, equals `1.2` at 1000 nits), `Y_s = max(dot(rec2020_Y, E_rgb), 0)`: `D_rgb = L_W * pow(Y_s, gamma_sys - 1.0) * E_rgb`.
   - **HLG inverse OOTF (display-linear `D_rgb` in nits -> scene-linear `E_rgb`):** `Y_d = max(dot(rec2020_Y, D_rgb), 0)`, `E_rgb = (Y_d > 0 ? pow(Y_d / L_W, (1.0 - gamma_sys) / gamma_sys) : 0) * (D_rgb / L_W)`.
4. **SDR Transfer Functions:**
   - **Pure Power 2.4 (default Rec.709 video EOTF):** `decode(V) = copysign(pow(abs(V), 2.4), V)`; `encode(L) = copysign(pow(abs(L), 1.0/2.4), L)`.
   - **sRGB (default Display P3 SDR EOTF):** `decode(V)`: if `abs(V) <= 0.04045`, `V / 12.92`; else `copysign(pow((abs(V) + 0.055) / 1.055, 2.4), V)`. `encode(L)`: if `abs(L) <= 0.0031308`, `12.92 * L`; else `copysign(1.055 * pow(abs(L), 1.0/2.4) - 0.055, L)`.
   - **BT.1886 (when explicitly requested):** `decode(V) = pow(max(V, 0), 2.4)` (zero black lift `L_B = 0, L_W = 1`, identical to pure power 2.4 on `[0, 1]`).
5. **Apple Log (Rec.2020 primaries, scene-referred):**
   - Constants: `R_0 = -0.05641088`, `R_t = 0.01`, `c = 47.28711236`, `beta = 0.00964052`, `gamma = 0.08550479`, `delta = 0.69336945`, `P_t = c * (R_t - R_0)^2 = 0.20810633`.
   - `decodeAppleLog(P)`: if `P < 0`, return `R_0`; if `P < P_t`, return `sqrt(P / c) + R_0`; else return `pow(2.0, (P - delta) / gamma) - beta`.
   - `encodeAppleLog(R)`: if `R < R_0`, return `0`; if `R < R_t`, return `c * (R - R_0)^2`; else return `gamma * log2(R + beta) + delta`.
6. **Sony S-Log3 (with S-Gamut3 or S-Gamut3.Cine, scene-referred):**
   - `decodeSLog3(V)`: if `V >= 171.2102946929 / 1023.0`, return `pow(10.0, ((V * 1023.0 - 420.0) / 261.5)) * (0.18 + 0.01) - 0.01`; else return `(V * 1023.0 - 95.0) * 0.01125000 / (171.2102946929 - 95.0)`.
   - `encodeSLog3(L)`: if `L >= 0.01125000`, return `(420.0 + log10((L + 0.01) / (0.18 + 0.01)) * 261.5) / 1023.0`; else return `(L * (171.2102946929 - 95.0) / 0.01125000 + 95.0) / 1023.0`.
7. **ARRI LogC3 (AWG3, EI 800 only in v1; other EI values return `.unsupportedProfile`):**
   - Constants (EI 800): `cut = 0.010591`, `a = 5.555556`, `b = 0.052272`, `c = 0.247190`, `d = 0.385537`, `e = 5.367655`, `f = 0.092809`, `e_cut_f = e * cut + f = 0.149658`.
   - `decodeLogC3_EI800(V)`: if `V > e_cut_f`, return `(pow(10.0, (V - d) / c) - b) / a`; else return `(V - f) / e`.
   - `encodeLogC3_EI800(L)`: if `L > cut`, return `c * log10(a * L + b) + d`; else return `e * L + f`.
8. **Canon Log 3 (Canon Cinema Gamut or Rec.2020, scene-referred):**
   - `decodeCLog3(V)`:
     - if `V < 0.097465473`: `- (pow(10.0, (0.12783901 - V) / 0.36726845) - 1.0) / 14.98325`
     - else if `V <= 0.15277891`: `(V - 0.12512219) / 1.9754798`
     - else: `(pow(10.0, (V - 0.12240537) / 0.36726845) - 1.0) / 14.98325`
   - `encodeCLog3(L)`:
     - if `L < -0.014`: `-0.36726845 * log10(1.0 - 14.98325 * L) + 0.12783901`
     - else if `L <= 0.014`: `1.9754798 * L + 0.12512219`
     - else: `0.36726845 * log10(14.98325 * L + 1.0) + 0.12240537`

#### A.3 Input Interpretation into Scene-Relative Linear DWG

Every input converts to scene-relative linear DWG (where nominal diffuse white = `1.0` and middle grey = `0.18`) using its declared `InputNormalization`:
- **Scene-referred log / linear** (`DWG/DI`, `ACEScg`, `Apple Log`, `S-Log3`, `ARRI LogC3`, `Canon Log3`): decode transfer function → multiply by `M_src_to_DWG`. No inverse ODT.
- **PQ display-referred (`Rec.2020 PQ`):** `L_nits = decodePQ_nits(V)` → normalize by `inputReferenceWhiteNits` (default `203.0`): `L_rel = L_nits / inputReferenceWhiteNits` → multiply by `M_Rec2020_to_DWG`.
- **HLG (`Rec.2020 HLG`):** `E_rgb = decodeHLG_invOETF(V)` → apply HLG OOTF at `inputHLGPeakNits` (default `1000.0`, `gamma_sys = 1.2`) to get display nits `D_rgb` → normalize by `inputReferenceWhiteNits` (default `203.0`): `L_rel = D_rgb / inputReferenceWhiteNits` → multiply by `M_Rec2020_to_DWG`. (At `E = 0.75` signal, `D ≈ 203 nits` → `L_rel ≈ 1.0`.)
- **SDR display-referred (`Rec.709`, `Display P3`):** decode EOTF (pure 2.4 for Rec.709; sRGB for Display P3) → `L_rel` (diffuse white `1.0`, `0.18` grey) → multiply by `M_src_to_DWG`. Do not apply an unverified inverse-filmic curve by default (`inverseRenderingMode = .directDisplayLinear`).

#### A.4 Primary Grade Operation Order, Formulas, Units, and Bounds

Operations execute in this **exact fixed order**. Let `rgb` be scene-relative linear DWG (`SIMD3<Float>`):

1. **Exposure (linear DWG):** `rgb = rgb * exp2(exposure)`.
   - Unit: stops (EV). Identity: `0.0`. Bounds: `[-4.0, +4.0]`.
2. **Bradford White Balance (linear DWG):**
   - Units: `temperature` in `[-1.0, +1.0]` (identity `0.0`, where `+1.0` warms by adapting from `4000K` toward D65 and `-1.0` cools by adapting from `10000K` toward D65, parameterized linearly in reciprocal megakelvin: `miredShift = -temperature * 95.0`, target `T_src = 1e6 / (1e6/6504.0 + miredShift)`); `tint` in `[-1.0, +1.0]` (identity `0.0`, `duv = tint * 0.03`).
   - Compute CIE daylight/Planckian chromaticity `(x_s, y_s)` for `(T_src, duv)` using Kang et al. cubic Planckian locus + perpendicular `duv` offset in CIE 1960 UCS `(u, v)`, convert to `XYZ_s`, compute Bradford CAT matrix `M_wb = M_XYZ_to_DWG * M_B^-1 * diag(LMS_D65 / LMS_s) * M_B * M_DWG_to_XYZ`, apply `rgb = M_wb * rgb`.
3. **3×3 Color Matrix (linear DWG):** `rgb = colorMatrix * rgb`.
   - Identity: `matrix_identity_float3x3`. Outside Strategy 2 optimization subset.
4. **Convert Linear DWG → DI:** `v = encodeDI(rgb)` component-wise.
5. **Contrast & Pivot (DI):** `v = pivot + (v - pivot) * contrast`.
   - `contrast`: multiplier. Identity: `1.0`. Bounds: `[0.5, 1.8]`.
   - `pivot`: DI code value. Identity: `0.33604327`. Bounds: `[0.15, 0.55]`. Fixed at identity during Strategy 2.
   - Negative values: preserved linearly (no clamp).
6. **Lift / Gamma / Gain (DI):**
   - Combine scalar master and RGB wheel offsets: `L = liftMaster + liftRGB`, `G = gammaMaster + gammaRGB`, `Gn = gainMaster * gainRGB`.
   - Identity: `liftMaster = 0.0`, `liftRGB = (0,0,0)` (bounds `[-0.25, +0.25]`); `gammaMaster = 0.0`, `gammaRGB = (0,0,0)` (bounds `[-0.35, +0.35]`); `gainMaster = 1.0`, `gainRGB = (1,1,1)` (bounds `[0.5, 1.8]`).
   - Formula (applied component-wise):
     - Gain & Lift: `v = v * Gn + L * (1.0 - v)` (anchors white `v = 1` for lift, black `v = 0` for gain).
     - Gamma: `p = exp2(-G * 1.5)`; if `v >= 0`, `v = pow(v, p)`; else `v = -pow(-v, p)` (signed power preserves negatives and continuity at 0).
7. **Shadows & Highlights (DI):**
   - Units: `shadows` in `[-1.0, +1.0]` (identity `0.0`), `highlights` in `[-1.0, +1.0]` (identity `0.0`).
   - Compute DI luma proxy `y = clamp(0.27411851 * v.r + 0.87363190 * v.g - 0.14775041 * v.b, 0.0, 1.0)`.
   - Smoothstep masks: `w_s = 1.0 - smoothstep(0.05, 0.45, y)`, `w_h = smoothstep(0.50, 0.90, y)`.
   - Adjustment (applied equally to all 3 channels to preserve DI hue): `delta = shadows * 0.12 * w_s + highlights * 0.12 * w_h`; `v = v + SIMD3(repeating: delta)`.
8. **Saturation & Vibrance (DI):**
   - Units: `saturation` in `[0.0, 2.0]` (identity `1.0`), `vibrance` in `[-1.0, +1.0]` (identity `0.0`).
   - Compute `y = 0.27411851 * v.r + 0.87363190 * v.g - 0.14775041 * v.b`, chroma `c = v - SIMD3(repeating: y)`, saturation proxy `s_est = clamp(length(c) / 0.35, 0.0, 1.0)`.
   - Effective multiplier: `satMult = max(0.0, saturation + vibrance * 0.5 * (1.0 - s_est))`.
   - `v = SIMD3(repeating: y) + c * satMult`.
9. **Optional User Look LUT / Residual LUT:** Applied in its declared `inputProfile` / `domain` (default for residual LUT: DI `[0.0, 1.0]`). If `v` is still in DI and the LUT expects DI, apply directly; otherwise convert via linear DWG to the LUT's declared input profile.
10. **Convert DI → Linear DWG** (if not already converted by a LUT that outputs another space): `rgb = decodeDI(v)`.

#### A.5 Oklab Conversion and Skin-Hue Encoding

- **XYZ (D65, Y=1.0 for reference white) → Oklab:**
  ```text
  M1 = [[ 0.8189330101,  0.3618667424, -0.1288597137],
        [ 0.0329845436,  0.9293118715,  0.0361456387],
        [ 0.0482003018,  0.2643662691,  0.6338517070]]

  M2 = [[ 0.2104542553,  0.7936177850, -0.0040720468],
        [ 1.9779984951, -2.4285922050,  0.4505937099],
        [ 0.0259040371,  0.7827717662, -0.8086757660]]
  ```
  `lms = M1 * XYZ`; `lms_c = copysign(cbrt(abs(lms)), lms)` (signed cube root preserves negative/out-of-gamut values); `Lab = M2 * lms_c`.
- **Inverse Oklab → XYZ (D65):** `lms_c = M2^-1 * Lab`; `lms = lms_c * lms_c * lms_c`; `XYZ = M1^-1 * lms`.
- **Normalization for statistics/OT:** Scene-relative linear DWG is converted to XYZ (where diffuse white = `1.0`) before Oklab.
- **Skin-hue measurement encoding:** Evaluated in **display-referred Oklab** (after the configured ODT, normalized so `output.referenceWhiteNits -> Y = 1.0`). Target skin-hue angle `h_skin = atan2(b, a)` center = `45.0°` (`0.7854 rad`), acceptable natural band `[28.0°, 62.0°]` (equivalent to the Rec.709 vectorscope I-line at `123° ± 15°`), chroma band `C = sqrt(a^2 + b^2)` in `[0.03, 0.16]`.

#### A.6 Output Rendering Transform (Tone & Gamut Mapping)

When `OutputConfiguration.toneMappingMode == .bypass`, skip tone/gamut mapping and directly convert linear DWG → output gamut → output transfer function. Otherwise (`toneMappingMode == .filmicRolloff`, the default):

1. **Tone Mapping (luminance-preserving rational shoulder in linear DWG):**
   - Let `Y_in = max(Y_DWG, 0.0)`, `W_ref = output.referenceWhiteNits`, `P_peak = output.peakNits`, `R_max = P_peak / W_ref` (equals `1.0` for SDR 100/100; `4.9261` for HDR 1000/203; `19.7044` for HDR 4000/203).
   - **SDR (`R_max <= 1.05`):** Knee `k = 0.60`, shoulder compress `Y_in > k`:
     `Y_out = (Y_in <= k) ? Y_in : k + (R_max - k) * ((Y_in - k) / ((Y_in - k) + (R_max - k)))`.
   - **HDR (`R_max > 1.05`):** Knee `k = 0.80 * R_max`:
     `Y_out = (Y_in <= k) ? Y_in : k + (R_max - k) * ((Y_in - k) / ((Y_in - k) + (R_max - k)))`.
   - Scale RGB: `rgb_tm = (Y_in > 1e-6) ? rgb * (Y_out / Y_in) : rgb`.
   - Highlight desaturation (prevents hue skew near peak): `t = smoothstep(0.75 * R_max, R_max, Y_out)`; `rgb_tm = mix(rgb_tm, SIMD3(repeating: Y_out), 0.35 * t)`.
2. **Gamut Mapping (to `output.primaries`):**
   - Convert `rgb_tm` from linear DWG to linear `output.primaries` (`rgb_out`).
   - If `min(rgb_out.r, rgb_out.g, rgb_out.b) < 0.0`: compute `Y_o = max(dot(output_Y_weights, rgb_out), 0.0)`; find maximum `alpha` in `[0, 1]` such that `mix(Y_o, rgb_out, alpha) >= 0` (`alpha = min_c(Y_o / max(Y_o - c, 1e-6))` over negative channels `c`), and set `rgb_out = mix(SIMD3(repeating: Y_o), rgb_out, alpha)`.
   - Clamp final `rgb_out = clamp(rgb_out, 0.0, R_max)`.
3. **Output Transfer Encoding:**
   - **SDR (`Rec.709` / `Display P3`):** encode `rgb_out` with configured SDR transfer (`pure24` or `sRGB`).
   - **PQ (`Rec.2020 PQ`):** `Y_nits = rgb_out * W_ref` → `encodePQ_nits(Y_nits)`.
   - **HLG (`Rec.2020 HLG`):** `D_nits = rgb_out * W_ref` → `decodeHLG_invOOTF(D_nits, peak: P_peak, gamma_sys)` → `encodeHLG_OETF(E_rgb)`.

---

### Appendix B — Swift Public API, Module Ownership, Errors, and Serialization

#### B.1 `Package.swift` and SwiftPM Metal Shader Loading

- `swift-tools-version: 6.0`. Platforms: `.macOS(.v14), .iOS(.v17)`.
- Targets: `AutoColorCore`, `AutoColorRender` (depends on `AutoColorCore`, `resources: [.process("Shaders")]`), `AutoColorAnalysis` (depends on `AutoColorCore`, `AutoColorRender`), `AutoColorStrategies` (depends on `AutoColorCore`, `AutoColorAnalysis`, `AutoColorRender`), `AutoColorKit` (depends on all four).
- **Metal Shader Loading (deterministic across `swift test` and Xcode):** Place all `.metal` source files under `Sources/AutoColorRender/Shaders/` with `.process("Shaders")`. At initialization, `MetalShaderLibrary` first checks `try? device.makeDefaultLibrary(bundle: Bundle.module)`; if nil (the standard `swift test` CLI case), it concatenates/loads the bundled `.metal` source files from `Bundle.module` in deterministic sorted filename order and compiles them once via `device.makeLibrary(source:options:)` with `MTLCompileOptions.fastMathEnabled = false` (preserves NaN/Inf/sign fidelity).

#### B.2 Core Public Types and Module Placement

- **`AutoColorCore`:**
  - `public struct ColorSpaceProfile: Sendable, Codable, Hashable`: `primaries: ColorPrimaries`, `transferFunction: TransferFunction`, `isSceneReferred: Bool`, `ycbcrMatrix: YCbCrMatrix?`, `range: SignalRange`, `cameraVariant: CameraVariant?`.
    - `ColorPrimaries`: `.rec709`, `.displayP3`, `.rec2020`, `.dwg`, `.acesCG`, `.sGamut3`, `.sGamut3Cine`, `.arriWideGamut3`, `.canonCinemaGamut`.
    - `TransferFunction`: `.linear`, `.sRGB`, `.rec709Power24`, `.bt1886`, `.pq`, `.hlg`, `.davinciIntermediate`, `.appleLog`, `.sLog3`, `.arriLogC3`, `.canonLog3`.
    - `YCbCrMatrix`: `.bt709`, `.bt2020NCL`. `SignalRange`: `.video`, `.full`. `CameraVariant`: `.arriEI800`.
  - `public struct InputNormalization: Sendable, Codable, Hashable`: `referenceWhiteNits: Float` (default `203.0`), `hlgPeakNits: Float` (default `1000.0`), `hlgSystemGamma: Float` (default `1.2`), `inverseRenderingMode: InverseRenderingMode` (default `.directDisplayLinear`).
  - `public struct OutputConfiguration: Sendable, Codable, Hashable`: `profile: ColorSpaceProfile`, `referenceWhiteNits: Float` (SDR `100.0`, HDR `203.0`), `peakNits: Float` (SDR `100.0`, HDR `1000.0`), `toneMappingMode: ToneMappingMode` (`.filmicRolloff`, `.bypass`), `hlgSystemGamma: Float` (default `1.2`).
  - `public struct ColorPipelineConfiguration: Sendable, Codable, Hashable`: `inputProfile: ColorSpaceProfile?` (`nil` = auto-detect), `inputNormalization: InputNormalization`, `output: OutputConfiguration`, `userLookLUT: LUTDescriptor?`, `maxCLLPolicy: MaxCLLPolicy` (default `.estimatedFromAnalysis`), `audioPolicy: AudioExportPolicy` (default `.passthroughOrAAC`).
  - `public struct GradeParameters: Sendable, Codable, Hashable`: `exposure: Float`, `temperature: Float`, `tint: Float`, `contrast: Float`, `pivot: Float`, `liftMaster: Float`, `liftRGB: SIMD3<Float>`, `gammaMaster: Float`, `gammaRGB: SIMD3<Float>`, `gainMaster: Float`, `gainRGB: SIMD3<Float>`, `shadows: Float`, `highlights: Float`, `saturation: Float`, `vibrance: Float`, `colorMatrix: [Float]` (9 row-major elements), `userLUTIntensity: Float`. Static `identity`, `clamped()`, `interpolated(to:t:)`.
  - `public struct GradeKeyframe: Sendable, Codable, Hashable`: `timeSeconds: Double`, `parameters: GradeParameters`, `isHardCutStart: Bool`.
  - `public struct GradeTimeline: Sendable, Codable, Hashable`: `schemaVersion: Int` (`= 1`), `keyframes: [GradeKeyframe]`, `shotBoundaries: [ShotBoundary]`, `residualLUTs: [UUID: LUTAssetReference]`, `shotResidualLUTMap: [Int: UUID]`, `isResidualLUTStale: Bool`. Method `public func evaluate(at timeSeconds: Double) -> GradeParameters` (linear in parameter space between adjacent keyframes in the same shot; hard reset at `isHardCutStart`).
  - `public struct LUTDescriptor: Sendable, Codable, Hashable`: `id: UUID`, `size: Int` (`17` or `33`), `inputProfile: ColorSpaceProfile`, `outputProfile: ColorSpaceProfile`, `domainMin: SIMD3<Float>`, `domainMax: SIMD3<Float>`, `shaper: LUTShaper` (`.none`, `.davinciIntermediate`), `placement: LUTPlacement` (`.postPrimaryLook`, `.completeOutputTransform`), `outOfDomainBehavior: LUTOutOfDomainBehavior` (`.reject`, `.clampWithDiagnostic`), `intensity: Float`.
  - `public struct DeviceBudget: Sendable, Codable, Hashable`: `tier: DeviceMemoryTier`, `maxInFlightFrames: Int`, `outputPoolDepth: Int`, `maxProxyCountInRAM: Int`, `defaultLUTSize: Int`, `visionMaxEdge: Int`.
- **`AutoColorRender`:** `MetalColorProcessor`, `VideoGradeExporter`, `MetalVideoCompositor`, `MetalLossEvaluator`, `MetalProxyDownsampler`.
- **`AutoColorAnalysis`:** `VideoAnalyzer`, `AnalyzedScene`, `ShotBoundary`, `KeyframeStatistics`, `ProxyStore`, `VisionSemanticAnalyzer`.
- **`AutoColorStrategies`:** `ColorCorrectionStrategy` protocol (`func solve(scene: AnalyzedScene, config: ColorPipelineConfiguration, reference: AnalyzedScene?) async throws -> GradeTimeline`), `AnalyticalBaselineStrategy`, `IterativeRefinementStrategy`, `SlicedOTLUTSynthesizer`, `ColorAdvisorProvider` protocol, `RESTColorAdvisor`, `HybridColorStrategy`.
- **`AutoColorKit`:** `public actor AutoColorPipeline` exposing:
  - `analyze(assetURL: URL, config: ColorPipelineConfiguration, mode: AnalysisMode, strategy: StrategySelection, referenceURL: URL?, advisor: (any ColorAdvisorProvider)?) async throws -> (AnalyzedScene, GradeTimeline, AnalysisDiagnostics)`
  - `makeVideoComposition(asset: AVAsset, timeline: GradeTimeline, config: ColorPipelineConfiguration) async throws -> AVVideoComposition`
  - `export(assetURL: URL, outputURL: URL, timeline: GradeTimeline, config: ColorPipelineConfiguration, codec: ExportCodec, progress: (@Sendable (Double) -> Void)?) async throws -> ExportDiagnostics`
  - `exportLUT(timeline: GradeTimeline, at timeSeconds: Double?, config: ColorPipelineConfiguration, descriptor: LUTDescriptor, outputCubeURL: URL, manifestURL: URL) throws`

#### B.3 Error Taxonomy (`AutoColorError`)

```swift
public enum AutoColorError: Error, Sendable, Equatable {
    case unsupportedProfile(String)
    case ambiguousInputMetadata(String)
    case unsupportedPixelFormat(OSType)
    case unsupportedLUTFormat(String)
    case lutDomainViolation(min: SIMD3<Float>, max: SIMD3<Float>)
    case duplicateOutputTransform
    case staleResidualLUT
    case nonStaticTimelineForLUTExport
    case unsupportedAudioTrack(String)
    case encoderUnavailable(String)
    case shaderCompilationFailed(String)
    case memoryBudgetExceeded(String)
    case invalidConfiguration(String)
    case cancelled
}
```

#### B.4 Versioned Serialization and LUT Manifest Schema

- `GradeTimeline` encodes as UTF-8 JSON with `"schemaVersion": 1`. Unknown future `schemaVersion > 1` throws `AutoColorError.invalidConfiguration`.
- `LUTAssetReference` stores `{ "id": "<UUID>", "relativePath": "luts/<UUID>.cube", "sha256": "<64-hex>", "descriptor": { ... } }`.
- `exportLUT` writes `<name>.cube` and `<name>.manifest.json` containing: `{ "schemaVersion": 1, "cubeFile": "<basename>", "sha256": "<64-hex>", "sourceTimeSeconds": <Double|null>, "descriptor": <LUTDescriptor>, "pipelineConfig": <ColorPipelineConfiguration> }`.

---

### Appendix C — LUT, Pixel Format, YCbCr, Export, and Memory Contracts

#### C.1 `.cube` Parsing, Writing, and Interpolation

- **Supported directives:** `#` comments, `TITLE "<str>"`, `LUT_3D_SIZE <17|33>`, `DOMAIN_MIN <r> <g> <b>`, `DOMAIN_MAX <r> <g> <b>`. Default domain if omitted: `[0, 0, 0]` to `[1, 1, 1]`.
- **Unsupported directives:** `LUT_1D_SIZE`, `LUT_3D_INPUT_RANGE`, sizes other than `17` or `33`, non-finite numbers, or `domainMin >= domainMax` → throw `AutoColorError.unsupportedLUTFormat`.
- **Table ordering:** Standard `.cube` order: R varies fastest, then G, then B (`index = r + size * (g + size * b)`).
- **CPU & GPU interpolation:** Exact tetrahedral interpolation (6-tetrahedra simplex decomposition on fractional `(dr, dg, db)`). Intensity blend: `mix(input_in_lut_output_space, lut_out, intensity)` when `placement == .postPrimaryLook`; when `placement == .completeOutputTransform`, `intensity` must be `1.0` and no second ODT runs (enforced; otherwise throw `.duplicateOutputTransform`).

#### C.2 Pixel Formats, YCbCr Conversion, and 10-bit Packing

- **Supported input/output `OSType` formats:**
  - `kCVPixelFormatType_32BGRA` (8-bit SDR)
  - `kCVPixelFormatType_64RGBAHalf` (16-bit float linear/intermediate)
  - `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` (`420v`) & `FullRange` (`420f`)
  - `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange` (`x420`) & `FullRange` (`xf20`)
- **YCbCr matrices (normalized `Y` in `[0, 1]`, `Cb/Cr` in `[-0.5, +0.5]`):**
  - **BT.709:** `Kr = 0.2126, Kb = 0.0722, Kg = 0.7152`.
  - **BT.2020 NCL:** `Kr = 0.2627, Kb = 0.0593, Kg = 0.6780`.
  - `Y = Kr*R + Kg*G + Kb*B`; `Cb = 0.5 * (B - Y) / (1 - Kb)`; `Cr = 0.5 * (R - Y) / (1 - Kr)`.
- **Range scaling & 10-bit packing:**
  - 8-bit video range: `Y_code = round(16 + 219 * Y)`, `C_code = round(128 + 224 * C)`. Full range: `Y_code = round(255 * Y)`, `C_code = round(128 + 255 * C)`.
  - 10-bit video range (`x420`): `Y_10 = clamp(round(64 + 876 * Y), 0, 1023)`, `C_10 = clamp(round(512 + 896 * C), 0, 1023)`. **CoreVideo `x420` stores 10-bit samples MSB-aligned in 16-bit unsigned integers:** `u16 = UInt16(val10) << 6` (read via `val10 = u16 >> 6`, or normalized Metal `r16Unorm` / `rg16Unorm` where `1023 << 6 = 65472 / 65535`).
- **4:2:0 Chroma siting:** Top-left co-sited (MPEG-2 / HEVC type 0). Output chroma downsampling uses a 2×2 box average of the 4 luma-grid pixels in linear/encoded output space `(0,0), (1,0), (0,1), (1,1)` with edge clamping.

#### C.3 Export Policies and Metadata

- **`ExportCodec`:** `.hevcMain10` (`AVVideoCodecType.hevc`, `kVTProfileLevel_HEVC_Main10_AutoLevel`), `.hevc8Bit`, `.proRes422`, `.proRes422HQ`, `.proRes4444`. Check `VTCopyVideoEncoderList` / `AVAssetWriter.canApply(outputSettings:forMediaType:)` before starting; throw `.encoderUnavailable` if absent.
- **`AudioExportPolicy`:** `.passthroughOrAAC` (default: passthrough if `AVAssetWriter` accepts source format; else AAC stereo/source-channels 48 kHz 256 kbps), `.passthroughOnly` (throw `.unsupportedAudioTrack` if incompatible), `.omit`.
- **`MaxCLLPolicy`:** `.estimatedFromAnalysis` (default), `.twoPass`, `.omit`.
  - Exact definition (ST.2086 / CTA-861.3): for each graded output pixel in display-linear nits `(R_n, G_n, B_n)`, `M_pixel = max(R_n, G_n, B_n)`. `MaxCLL = ceil(max_frames(max_pixels(M_pixel)))`, `MaxFALL = ceil(max_frames(mean_pixels(M_pixel)))`.
  - In `.estimatedFromAnalysis`, compute `MaxCLL` by passing each keyframe's full-resolution `max(R, G, B)` through the final grade + ODT, and `MaxFALL` from the graded proxy mean luminance in nits.
- **Output color tags:** Always write `AVVideoColorPrimariesKey`, `AVVideoTransferFunctionKey`, and `AVVideoYCbCrMatrixKey` matching `OutputConfiguration`. Strip all Dolby Vision RPU / `kCMFormatDescriptionExtension_VerbatimISOSampleEntry` / ambient viewing tags.

#### C.4 Device Memory Tiers and Concurrency Backpressure

Determine tier at runtime from `ProcessInfo.processInfo.physicalMemory`:
- **Constrained (`< 8 GB` RAM, e.g., baseline iPhone):** `maxInFlightFrames = 1`, `outputPoolDepth = 2`, `maxProxyCountInRAM = 64`, `defaultLUTSize = 17`, `visionMaxEdge = 1024`.
- **Standard (`8 GB ..< 24 GB` RAM):** `maxInFlightFrames = 2`, `outputPoolDepth = 3`, `maxProxyCountInRAM = 256`, `defaultLUTSize = 33`, `visionMaxEdge = 1280`.
- **High (`>= 24 GB` RAM):** `maxInFlightFrames = 3`, `outputPoolDepth = 4`, `maxProxyCountInRAM = 512`, `defaultLUTSize = 33`, `visionMaxEdge = 1536`.

Use an actor-based `AsyncSemaphore(limit: budget.maxInFlightFrames)` that releases its permit in `defer` and inside the `MTLCommandBuffer.addCompletedHandler` callback so cancellation or GPU errors never leak permits.

#### C.5 Input Metadata Detection Rules

Inspect `CMFormatDescription` extensions (`ColorPrimaries`, `TransferFunction`, `YCbCrMatrix`, `FullRangeVideo`) and QuickTime metadata (`com.apple.quicktime.camera.color-space` / Apple Log tags):
- All 3 core tags present & consistent → `confidence = 1.0`.
- Apple Log QuickTime metadata present → `.appleLog` + `.rec2020`, `confidence = 0.95`.
- Rec.2020 + HLG with Dolby Vision Profile 8.4 track box → `.rec2020` + `.hlg`, `confidence = 0.95`, diagnostic `.dolbyVisionBaseLayerUsed`.
- Missing tags on 8-bit SDR → fallback only if caller enables `allowSDRFallback = true` (default `true` for 8-bit `420v`/`420f`/`BGRA` → Rec.709 `rec709Power24`, `confidence = 0.5`, recorded in diagnostics); for 10-bit sources with missing/contradictory tags → throw `AutoColorError.ambiguousInputMetadata`.

---

### Appendix D — Analysis, Cut Detection, Statistics, and Vision Masking

#### D.1 Cut and Transition Detection Algorithm

- **Input:** Every decoded frame (in `.accurate` mode) downsampled on GPU to `64 × 36` in DI `[0, 1]`.
- **Feature:** 3-channel 32-bin normalized histogram `H_t` (`96` floats summing to `3.0`) + mean DI luminance `μ_t`.
- **Distance:** `d_t = 0.5 * sum_i |H_t[i] - H_{t-1}[i]|` (in `[0.0, 3.0]`).
- **Adaptive threshold:** Over sliding window `W = 15` previous non-event frames, `T_cut = max(0.45, mean(d) + 4.5 * std(d))`.
- **Event classification state machine:**
  - **Flash/Strobe:** `d_t >= T_cut` followed within `<= 3` frames by `0.5 * sum |H_{t+k} - H_{t-1}| < 0.25`. Mark frames `t ..< t+k` as `.flash` (excluded from stats).
  - **Hard Cut:** `d_t >= T_cut` and not a flash. Record `.hardCut` at frame `t`.
  - **Dissolve/Fade:** `d_t` stays in `[0.08, T_cut)` for `>= 6` consecutive frames while cumulative drift `0.5 * sum |H_{t_end} - H_{t_start}| >= 0.40`. Record `.dissolve(start, end)` with linear mix ratio `(t - start) / (end - start)`.
  - **Gradual Exposure Ramp:** Within a shot (no cut/dissolve), `|μ_t - μ_{lastKF}| >= 0.08` DI over `>= 15` frames → insert an interior keyframe.
- **Fast strided mode (`.fastStrided`):** Decode every `0.5s` (`step = max(1, round(fps * 0.5))`); whenever `d >= 0.35`, decode the bracketed interval `[t - step, t]` frame-by-frame to localize the cut. Report `AnalysisMode.fastStrided` in diagnostics.

#### D.2 Proxy Sampling and Disk Spill

- **Per-shot keyframe placement:** Skip the first and last `min(2, shotFrames / 4)` frames of each shot. Sample at most `1` keyframe every `2.0s`, minimum `1` (midpoint) and maximum `8` per shot, plus any interior exposure-ramp keyframes.
- **Proxy format:** `256 × 144` `rgba16Float` in scene-relative linear DWG (`294,912 bytes` per proxy).
- **Disk spill:** When in-memory proxy count reaches `budget.maxProxyCountInRAM`, flush oldest proxies to `<NSTemporaryDirectory>/AutoColorKit-<UUID>/proxies.bin` (raw packed float16 at byte offset `index * 294912`) + `index.json`. Clean up temp directory on `ProxyStore` deinit.

#### D.3 Full-Resolution Noise and Clipping Statistics

Computed on the full-resolution linear DWG (or DI) frame during decode via Metal compute reduction:
- **Noise estimator:** Convert full-res luminance to DI `Y_DI`. Apply 3×3 Laplacian kernel `[[0, 1, 0], [1, -4, 1], [0, 1, 0]]` scaled by `1 / sqrt(20)` on a strided 2×2 grid. Exclude edge pixels where `|Sobel(Y_DI)| > 0.05`. Bucket residuals by `Y_DI` into 3 bands: `shadows (< 0.25)`, `midtones (0.25 ..< 0.65)`, `highlights (>= 0.65)`. Estimate `sigma_band = 1.4826 * median(|r|)` per band (approximated via 256-bin histogram of `|r|` in `[0, 0.1]`).
- **Clipping & headroom:** Compute exact min, max, and 256-bin DI + log2-headroom percentiles: `p0.1, p1, p5, p50, p95, p99, p99.9, p100` for `R, G, B, Y_DWG`, plus fraction of pixels exceeding `R_max = output.peakNits / output.referenceWhiteNits`.

#### D.4 Vision Skin Masking and Scene Label Mapping

- **Skin mask:** Run `VNDetectFaceLandmarksRequest` (revision 3) on orientation-corrected `visionMaxEdge` sample. For each face with `confidence >= 0.6`, build polygon from `faceContour`, subtract polygons for `leftEye`, `rightEye`, `leftEyebrow`, `rightEyebrow`, `outerLips`, erode by `4%` of face width, rasterize to `256 × 144`. Gate each candidate pixel in display Oklab: `L in [0.22, 0.88]`, `hue in [15°, 75°]`, `C in [0.02, 0.22]`. `skinMaskConfidence = (passingPixels / polygonPixels) * meanFaceConfidence`. Disable skin loss when `skinMaskConfidence < 0.35` or `passingPixels < 40`.
- **`VNClassifyImageRequest` label → `SceneSemanticPriors` mapping** (take max confidence across matching labels; unknown labels ignored):
  - `darknessIntent`: `night`, `nightclub`, `fireworks`, `astronomy`, `candle`, `silhouette`, `dark` (weight `1.0`).
  - `coloredLightIntent`: `stage`, `concert`, `neon`, `sunset`, `sunrise`, `disco`, `theater` (weight `1.0`).
  - `highKeyIntent`: `snow`, `beach`, `sky`, `clouds`, `studio` (weight `0.8`).

---

### Appendix E — Automatic Correction Strategies & Optimization Constants

#### E.1 Strategy 1 — Analytical Baseline

1. **Illuminant estimation (Shades-of-Gray `p = 6` in linear DWG):**
   - Over non-clipped midtone pixels (`Y_DI in [0.15, 0.85]`), compute `e_c = (mean(max(c, 0)^6))^(1/6)` for `c in {R, G, B}`. Normalize `e /= mean(e)`.
   - Convert `e` to Oklab `(a_e, b_e)`; `castMag = sqrt(a_e^2 + b_e^2)`.
   - **Illuminant confidence:** `conf_wb = clamp(1.0 - priors.coloredLightIntent, 0.1, 1.0) * smoothstep(0.015, 0.06, castMag) * clamp(1.0 - chromaVariance / 0.08, 0.2, 1.0)`.
   - Fit `(temperature, tint)` analytically to minimize `||M_wb(temp, tint) * e - (1, 1, 1)||^2` via 2D Gauss-Newton (5 iterations), then scale by `0.75 * conf_wb` and clamp `|temperature| <= 0.6`, `|tint| <= 0.4`.
2. **Darkness tiers & exposure/shadow caps:**
   - Classify from source `p50_DI`, `p90_DI`, and `priors.darknessIntent`:
     - **Tier 0 (Normal):** `p50_DI >= 0.28` → target `p50_DI = 0.38`, `maxExpBoost = +1.5 EV`, `maxShadows = +0.35`.
     - **Tier 1 (Dim):** `0.18 <= p50_DI < 0.28` and `darknessIntent < 0.5` → target `p50_DI = 0.33`, `maxExpBoost = +1.2 EV`, `maxShadows = +0.40`.
     - **Tier 2 (Dark / Low-Key):** `0.10 <= p50_DI < 0.18` or (`p50_DI < 0.28` and `darknessIntent >= 0.5`) → target `p50_DI = max(p50_DI, 0.22)`, `maxExpBoost = +0.6 EV`, `maxShadows = +0.25`.
     - **Tier 3 (Intentional Night):** `p50_DI < 0.10` or `darknessIntent >= 0.75` → `maxExpBoost = +0.25 EV`, `maxShadows = +0.15`.
   - **Noise gating:** `noiseGate = clamp(1.0 - (sigma_shadows - 0.008) / 0.025, 0.15, 1.0)`. Multiply positive exposure boost and shadow lift by `noiseGate`.
   - **Headroom cap:** Never push `p99.9` above `0.95 * R_max` unless already clipped in source.
   - **Contrast:** Target `p90_DI - p10_DI = 0.55`; `contrast = clamp(1.0 + 0.5 * (0.55 / max(p90_DI - p10_DI, 0.15) - 1.0), 0.85, 1.25)`.
3. **Reference matching (Oklab Monge-Kantorovich):**
   - Compute source and reference Oklab means `μ_s, μ_r` and 3×3 covariances `Σ_s, Σ_r` on proxies. Regularize `Σ' = Σ + 1e-4 * I`.
   - Compute `A = Σ_s'^{-1/2} (Σ_s'^{1/2} Σ_r' Σ_s'^{1/2})^{1/2} Σ_s'^{-1/2}` via symmetric 3×3 Jacobi eigendecomposition.
   - Target Oklab mapping: `x' = A * (x - μ_s) + μ_r`.
   - Project into `(exposure, contrast, temperature, tint, saturation)` by minimizing MSE `mean(||Oklab(PrimaryGrade(p)) - x'(p)||^2)` over 512 stratified proxy samples via 20 iterations of coordinate descent; record `residualRMSE = sqrt(MSE)`.

#### E.2 Strategy 2 — Bounded Iterative Refinement

- **Optimizer:** Deterministic bounded coordinate descent (golden-section / ±step probe).
  - **Fixed 10-parameter order:** `[exposure, contrast, temperature, tint, highlights, shadows, liftMaster, gammaMaster, saturation, vibrance]`.
  - **Initial steps:** `[0.25, 0.08, 0.10, 0.08, 0.12, 0.12, 0.03, 0.04, 0.10, 0.10]`.
  - **Hyperparameters:** `stepShrink = 0.5`, `minStepScale = 0.05`, `convergenceDeltaL = 1e-4`, `defaultBudget = 80` evaluations (minimum 3 full sweeps).
- **Confidence-scaled trust region:** Let `c_exp = clamp(1.0 - priors.darknessIntent, 0.15, 1.0)`, `c_wb = conf_wb`. For each parameter `p` with base radius `r_p` (`exposure: 1.0, contrast: 0.25, temperature: 0.35, tint: 0.25, shadows: 0.35, highlights: 0.35, liftMaster: 0.08, gammaMaster: 0.12, saturation: 0.30, vibrance: 0.30`), clamp `|p - p_baseline| <= r_p * (0.2 + 0.8 * c_group)` (where `c_group` is `c_exp` for tonal params and `c_wb` for color params).
- **Loss function `L = sum_k (w_k * L_k)`** (all `L_k` dimensionless, normalized to `~O(1)` across SDR/HDR):
  1. `L_exposure = c_exp * ((mean_DI - target_DI) / 0.25)^2`, `w = 1.0`.
  2. `L_neutral = c_wb * (a_mean^2 + b_mean^2) / (0.04^2)`, `w = 1.0` (over midtone pixels).
  3. `L_skin = skinMaskConfidence * (hueErr^2 / (17°)^2 + chromaErr^2 / (0.06^2))`, `w = 1.2` (0 if mask disabled).
  4. `L_clip = max(0, clipFrac_graded - clipFrac_src - 0.002) / 0.01`, `w = 3.0` (derived from full-res `p99.9` shifted by candidate grade + ODT).
  5. `L_noise = max(0, gain_shadow_linear - noiseGainCap)^2`, `w = 2.5` (where `noiseGainCap = clamp(0.035 / max(sigma_shadows, 0.002), 1.1, 4.0)`).
  6. `L_ref = mean(||Oklab(graded) - x_target||^2) / (0.05^2)`, `w = 2.0` (0 when no reference).
  7. `L_temporal = mean_j(((p_j - p_prev_j) / r_j)^2) / max(dt, 0.5)`, `w = 0.5` (within-shot only).
  8. `L_baseline = (1.5 - min(c_exp, c_wb)) * mean_j(((p_j - p_base_j) / r_j)^2)`, `w = 1.0`.
- **Intent-preservation metric limits** (measured per keyframe relative to source):

| Confidence Tier | Condition | Max `\|Δ mean DI luma\|` | Max `Δ Oklab chroma offset` |
|---|---|---|---|
| **Low** | `conf < 0.35` | `0.06` | `0.015` |
| **Medium** | `0.35 <= conf < 0.70` | `0.14` | `0.035` |
| **High** | `conf >= 0.70` | `0.28` | `0.070` |

#### E.3 Strategy 3 — Semantic Advisor Contract

- **Contact sheet:** `4 × 2` grid (up to 8 representative keyframes), each tile `320 × 180` tone-mapped to SDR sRGB (`1280 × 360` total), JPEG quality `0.80`.
- **Request JSON:** `{ "schemaVersion": 1, "shotId": Int, "telemetry": { "p10DI": Float, "p50DI": Float, "p90DI": Float, "castOklab": [Float, Float], "shadowNoise": Float, "clipFraction": Float, "visionPriors": { ... } }, "baselineGrade": <GradeParameters>, "contactSheetJPEG": "<base64|null>" }`.
- **Response JSON:** `{ "schemaVersion": 1, "sceneType": String, "darknessIntent": Float (0..1), "coloredLightIntent": Float (0..1), "confidence": Float (0..1), "suggestedDeltas": { "exposure": Float?, "temperature": Float?, "tint": Float?, "contrast": Float?, "shadows": Float?, "highlights": Float?, "saturation": Float? }, "rationale": String }`.
- **Validation & application:** Default timeout `10.0s`, `0` retries. Any network/timeout/JSON/range failure falls back deterministically to `nil` (offline). Validated `darknessIntent` and `coloredLightIntent` blend into `SceneSemanticPriors` by `advisor.confidence`; `suggestedDeltas` are clamped to `50%` of Strategy 2 trust-region radii and shift Strategy 2's starting point (not the baseline anchor).
- **Critique loop (optional, max 1 pass):** Triggered only if enabled and post-refinement `L_total > 0.5`; sends a 2-tile before/after JPEG (`640 × 180`), receives bounded delta adjustments, and reruns Strategy 2 + smoothing + validation.

#### E.4 Strategy 4 — Sliced Optimal Transport Residual LUT

- **PRNG:** Deterministic `SplitMix64` initialized with fixed seed `0x5A17_C010_7E57_0001`.
- **Parameters:** Sample up to `N = 4096` stratified pixels from source (post-primary-grade) and reference proxies in Oklab; `numIterations = 20`, `projectionsPerIter = 64` (uniformly sampled unit vectors on `S^2` via Box-Muller), `stepSize = 0.25`.
- **Lattice fitting & regularization:** Map the `17³` or `33³` DI lattice through `DI -> linear DWG -> Oklab`, apply nearest-neighbor / RBF-interpolated OT displacement (`sigma = 0.04`), apply 3 passes of 3D 6-neighbor Laplacian smoothing with `lambda = 0.15` (holding lattice corners/boundary monotonic), convert back `Oklab -> linear DWG -> DI`, and clamp to `[0.0, 1.0]` with gamut check.

#### E.5 Hybrid Temporal Smoothing and Step-7 Fallback

- **Within-shot smoothing:** Gaussian-weighted moving average over keyframes in the same shot with `sigma_t = 1.5s`, preserving hard cuts strictly (never averaging across a `ShotBoundary.hardCut`).
- **Related-shot matching:** Triggered only when caller supplies explicit `shotGroups: [[Int]]` in configuration; aligns group target `mean_DI` and Oklab `(a, b)` mean to the group median before Step 7.
- **Step-7 validation thresholds (per keyframe):**
  - `clipFrac_graded > clipFrac_src + 0.01` OR
  - `gain_shadow_linear > noiseGainCap * 1.15` OR
  - intent-preservation limit exceeded (per Appendix E.2 table) OR
  - adjacent within-shot keyframe `|Δ exposure| > 0.6 EV/sec`.
  - On violation: fall back that keyframe to the smoothed Strategy 1 baseline and re-validate; if still violating, fall back to `GradeParameters.identity`. Record every fallback in diagnostics.

---

### Appendix F — Verification Tolerances & Synthetic Fixture Suite

#### F.1 Numeric Tolerance Table

| Test Category | Metric | Tolerance |
|---|---|---|
| Core `Double` reference math vs. spec vectors | Max abs error | `1e-6` |
| CPU (`Double`) vs. GPU (`Float`) full pipeline | Max abs error in `[0, 1]` DI | `1e-3` (`2e-3` for `rgba16Float`) |
| CPU vs. GPU tetrahedral LUT interpolation | Max abs error | `5e-4` |
| 8-bit SDR bypass export round-trip (`BGRA`/`420v`) | Max channel code diff / PSNR | `<= 2` code values (lossless) / `>= 45 dB` (HEVC) |
| 10-bit HDR bypass export round-trip (`x420` HEVC Main10) | Max 10-bit code diff / PSNR | `<= 4` code values / `>= 48 dB` |
| Strategy 2 evaluation-order stability (forward vs. reversed order) | Relative loss diff `\|L1 - L2\| / max(L1, 1e-4)` | `<= 0.05` |
| Playback (`MetalVideoCompositor`) vs. Export (`VideoGradeExporter`) | Max abs pixel diff (pre-encode) | `0.0` (exact same Metal pipeline) / `<= 1e-4` |

#### F.2 Deterministic Synthetic Fixture Suite & Blocking Gate Thresholds

Generated by a Swift test utility in `Tests/AutoColorTestSupport/` using `SplitMix64(seed: 0x0000_0000_2026_AC01)`:

1. **Exposure/WB Corruption Fixture (`320 × 180`, 24 fps, 60 frames):** Neutral Macbeth-like 24-patch chart + grey ramp corrupted by `-2.0 EV`, `+1.5 EV`, and `+1800K` WB shift.
   - **[blocking] Gate:** Strategy 1 + 2 reduces Oklab `ΔE` to target by `>= 50%` and exposure error to `<= 0.35 EV`.
2. **Low-Light Noisy Fixture (`320 × 180`, 24 fps, 48 frames):** Mean DI `0.14` with additive Gaussian sensor noise `sigma = 0.025`.
   - **[blocking] Gate:** Shadow noise amplification `<= 2.0x` (measured on full-res Laplacian MAD) and `Δ mean DI <= 0.14`.
3. **Intentional Colored-Light / Night Fixture (`320 × 180`, 24 fps, 48 frames):** Stage blue/magenta wash (`C = 0.14`) and night scene (`mean DI = 0.08`, `darknessIntent = 0.85`).
   - **[blocking] Gate:** Both fixtures stay within Appendix E.2 Low-confidence intent-preservation limits (`|Δ mean DI| <= 0.06`, `Δ chroma <= 0.015`).
4. **HDR Specular Fixture (`320 × 180`, 24 fps, 48 frames, Rec.2020 PQ):** Midtones at `100 nits` + specular highlights at `950 nits`.
   - **[blocking] Gate:** Graded output preserves `p99.9` specular luminance within `[800, 1000]` nits and `clipFrac <= 0.002`.
5. **Cut / Transition / Flash Fixture (`320 × 180`, 24 fps, 240 frames):** 4 hard cuts (at frames `40, 100, 165, 210`), 1 2-frame white flash (frames `70–71`), 1 16-frame dissolve (frames `120–135`), 1 gradual `+1.0 EV` ramp (frames `170–205`).
   - **[blocking] Gate:** Hard-cut recall `= 100%` (4/4 within `±1` frame), false-positive hard cuts `= 0` (flash and dissolve must not trigger hard cuts), and zero parameter blending across hard-cut frames.
6. **Reference-Matching Fixture (`320 × 180`, 24 fps, 48 frames):** Warm teal-orange target reference.
   - **[blocking] Gate:** Post-LUT 1D-sliced Wasserstein distance in Oklab decreases by `>= 40%` vs. ungraded source while meeting clipping and gamut constraints.
7. **Long-Asset Memory Fixture (`1920 × 1080`, 24 fps, 1440 frames / 60s synthetic stream):**
   - **[blocking] Gate:** `phys_footprint` plateau after warm-up (first 10s) grows by `<= 25 MB` over remaining 50s; disk spill activates cleanly when `maxProxyCountInRAM` is exceeded and temp files are removed on deinit.
