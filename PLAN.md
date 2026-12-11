# AutoColorKit — Automatic Video Color Correction Swift Library Plan

## Goal Description

Build a native **Swift 6** automatic video color correction library (**AutoColorKit**) for **macOS 14+ and iOS 17+**, suitable for integration into professional NLEs. Prioritize correct color management, conservative automatic correction, temporal stability, editable grades, and bounded streaming memory. Resolve-inspired controls and workflows are design references; exact Resolve rendering equivalence is not assumed.

The library supports automatic balance, scene-aware low-light correction, reference matching, optional semantic direction, non-destructive primary controls, LUTs, and SDR/HDR delivery. Preserve intentional darkness and colored lighting when evidence for correction is weak. Low-light correction cannot recover clipped or absent information; control noise amplification and report confidence.

### Confirmed Decisions

- **Working space:** DaVinci Wide Gamut (DWG) / DaVinci Intermediate (DI), with linear DWG for appropriate operations and ACEScg as an optional interchange space.
- **Targets:** Swift 6, iOS 17+, macOS 14+. Detect GPU, codec, and optional API capabilities independently of OS version.
- **Package:** AutoColorKit, distributed with SwiftPM.
- **Execution:** Once approved for implementation, implement all five phases autonomously, with verification gates in each phase. Record hardware-dependent or manual checks that cannot run; do not claim full verification based only on unit tests. Each gate criterion is labeled **[blocking]** (must pass on available hardware or synthetic fixtures before the next phase starts) or **[deferrable]** (requires unavailable hardware, displays, or human review; recorded as open and does not block). When a deferrable measurement is missing, later phases use the documented conservative default, never an assumed value.
- **Normative precedence:** The appendices are normative. The execution, coverage, roadmap, and reporting requirements are restated normatively in Appendix H; all other material before the Technical Specification Appendix is explanatory and non-normative. Where it states a number, algorithm, or default, the appendix value governs; if the appendix is silent, the narrative is a requirement to be specified, not a license to choose. Implementers cite appendix clauses, not narrative sections, in code comments and test names.
- **Test coverage:** Each library target keeps at least 80% line coverage under `swift test --enable-code-coverage` on the host Mac, excluding Metal shader source and code paths that require unavailable hardware (those are listed in the phase report). Write tests for each appendix clause before implementing it.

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
- Define explicit out-of-domain behavior: reject, clamp at the LUT boundary with diagnostics, or preserve input for generated same-profile residuals as specified in G.7. V1 does not expose shapers. Never silently clamp upstream scene-linear HDR values to [0, 1].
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
- Content light level metadata (MaxCLL/MaxFALL) describes the graded output, but writer/encoder settings are fixed before the first frame, so a single streaming pass cannot measure it in time. Select one policy explicitly per export: (a) two-pass export (measure, then encode), (b) omit the values. Estimated content-light metadata is not supported in v1: sparse extrema and proxy means cannot provide the promised conservative bounds. Record the chosen policy in export diagnostics.
- Offer HEVC Main10 and supported ProRes modes after checking runtime encoder capabilities. Validate the decoded export, not just requested writer settings.
- `MetalVideoCompositor` declares HDR/wide-color support and negotiates actual source/render-context formats. Validate playback against export on EDR hardware; support flags alone do not establish correct presentation.

---

## Analysis and Automatic Strategies

### Scene Detection and Bounded Analysis

- Decode continuously and generate low-resolution cut-detection measurements for every decoded frame in the accuracy mode. Apply the buffered event state machine in Appendix G.4. Use histogram change with adaptive thresholds and optional feature verification; retain original presentation timestamps.
- Sample richer 256×144 rgba16Float grading proxies within detected shots, preserving HDR headroom. Bound the active proxy window and per-shot sample reservoir. Persist compact scene summaries/keyframes or spill them to disk for long assets.
- Proxies are for tone/color distribution only. Area-averaged downsampling hides noise and specular clipping, and makes faces too small for landmarks. Therefore:
  - **Noise:** estimate from full-resolution tiles (e.g., flat-region or high-pass residual statistics in shadows/midtones) collected during decode, stored as per-keyframe noise profiles keyed by luminance band.
  - **Clipping/headroom:** compute max and high-percentile (e.g., 99.9th) channel statistics from full-resolution reductions during decode, not from area-averaged proxies.
  - **Vision/skin:** run Vision on a separate, larger per-keyframe sample (initially long edge ≥ 1024 px, orientation-aware), then map masks down to proxy resolution for loss evaluation. These samples count against the analysis memory budget and are released after mask extraction.
  - Loss evaluation in Strategy 2 uses the weighted RGB samples and DI noise-propagation measurement in Appendix G.5. Percentiles alone must never be used to infer clipping fractions. Final validation re-decodes full-resolution keyframes and evaluates actual pixels.
- An optional fast strided mode must report its reduced cut-detection guarantees. Refining suspected intervals can localize detected cuts, but cannot guarantee discovery of a short shot entirely between samples.
- Treat dissolves, flashes, camera motion, and gradual exposure changes separately from hard cuts. ±1-frame localization applies to specified detectable hard-cut fixtures in accuracy mode; also measure missed cuts and false positives.

### Transition and Keyframe Grade Policy

Each detected event type has a defined grade behavior:

- **Hard cut:** reset; no smoothing or interpolation across the boundary.
- **Dissolve/fade:** treat the outgoing and incoming segments as separate shots. Each source keeps its own grade. For composition-level dissolves, the integrating NLE must blend the two *graded outputs* using its authored mix ratio; this is not inferred from a flattened asset. For baked-in dissolves in a single source, interpolate grade parameters linearly across the detected interval, from the outgoing grade to the incoming grade. The v1 facade accepts a single video track; composition-level, two-source dissolves are an integration responsibility and are not implemented by this library. Reject multi-video-track inputs with `.unsupportedComposition` instead of selecting a track implicitly. Appendix G.3 defines residual-LUT blending for baked transitions. Never derive a grade by analyzing the mixed frames themselves.
- **Flash/strobe:** exclude flagged frames from statistics and optimization. Hold the surrounding grade through the flash rather than reacting to it.
- **Gradual exposure/illuminant change (e.g., auto-exposure ramp, walking between rooms):** place additional keyframes within the shot at measured change points. Correction follows the ramp only within the confidence-scaled baseline and trust bounds; otherwise preserve it. Image statistics are evidence, not proof that a ramp is unintended.
- **Per-frame evaluation:** grades are defined at keyframes and interpolated per frame within a shot using a documented, monotone, overshoot-free scheme (initially linear in parameter space, with parameters in their normalized units). Interpolation never crosses a hard cut. Interpolation lives in Core so playback and export evaluate identical per-frame grades.
- `AnalyzedScene` includes statistics, sample timestamps, confidence, input interpretation, semantic priors, and references to bounded proxy storage. Whole-video processing must not require all proxies in RAM.

### Strategy 1: Analytical Baseline

- Aggregate scene-relative luminance and DI percentiles, Oklab moments, illuminant estimates, darkness/noise indicators, and output-aware headroom metrics.
- Produce a conservative exposure/white-balance/contrast baseline with bounded changes. Low-confidence illuminant estimates reduce correction strength. Darkness tiers modulate exposure and shadow recovery subject to noise and intent constraints.
- For references, fit an Oklab Monge-Kantorovich linear transfer and project approximately into supported controls using Appendix G.6. Track approximation error and optionally retain a residual LUT.
- This strategy is deterministic and offline. Speed is measured separately for analysis and solving; gray-world assumptions are not treated as reliable artistic intent detection.

### Strategy 2: Bounded Iterative Refinement

- Start with a documented 10-scalar optimization subset chosen to avoid redundant parameters: exposure, contrast, temperature, tint, saturation, vibrance, shadows, highlights, scalar master lift, and scalar master gamma. The following are fixed during optimization:
  - **Pivot** stays at DI 0.336043 (linear 0.18). In the DI log segment, moving the pivot with contrast ≠ 1 is equivalent to an offset, which is equivalent to exposure.
  - **Master gain** stays at identity, because it overlaps exposure.
  - **Tone-map knee and all other output-rendering parameters** belong to the delivery configuration and stay constant across the timeline. Optimizing them would make the output transform vary per scene and mix creative-grade and output-rendering parameters. Fit headroom with highlights/exposure instead.
  - **LUT intensity** applies only to a caller-supplied look LUT. An optional eleventh coordinate is enabled only for a `.postPrimaryLook` user LUT and `optimizeUserLUTIntensity=true`: append it after vibrance with step `0.10`, radius `0.25`, confidence `c_wb`, bounds `[0,1]`; minimum budget becomes 67. It never refers to the residual LUT, which is synthesized after refinement (Strategy 4).
  - RGB wheel components, master gain, pivot, and the 3×3 matrix remain user-editable but outside the optimization subset.
- Document the subset's residual couplings (shadows/highlights vs. lift/gamma) and verify on fixtures that solutions are stable to evaluation order (e.g., two different fixed orders produce losses within tolerance). If not, drop or tie the coupled parameter.
- Use the units, bounds, normalization, and identity in A.4 and Core. Evaluate the same transform implementation used for rendering, including the fixed output mapping and any user LUT context.
- Minimize weighted exposure, neutral-color, confidence-weighted skin, output-clipping, reference-distance, noise-amplification, within-shot temporal, and **baseline-deviation** terms. Normalize losses so weight meanings are stable across HDR/SDR targets.
- **Intent preservation:** the exposure and neutral-color terms push dark scenes brighter and colored light toward neutral. The baseline's conservativeness must therefore bind the refinement:
  - The baseline-deviation term penalizes normalized distance from the analytical baseline. Its weight increases as correction-evidence confidence decreases.
  - A confidence-scaled trust region bounds each parameter's deviation from the baseline; at low confidence, the trust region shrinks toward the baseline.
  - The exposure and neutral-color terms are themselves scaled by the corresponding confidence, so a low-confidence cast or deliberate darkness contributes little pull.
- Define the **intent-preservation metric** used in final validation: per keyframe, the source-relative change in rendered mean DI luminance and in masked display-Oklab mean chroma offset, measured exactly as G.5 defines, compared against per-confidence-tier limits. Exceeding a limit is a regression that triggers fallback.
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

- Sliced Optimal Transport in normalized Oklab produces a regularized residual 17³/33³ LUT after primary fitting. Use the exact seeded sampling, transport, smoothness, and domain rules in Appendix G.7.
- The residual LUT is fitted only after the primaries are final (after refinement, and after advisor critique if enabled). Its intensity is fixed at 1.0 and is not an optimization parameter. Any later primary edit marks the affected shot residual LUT stale. Automatic fallback removes it for the whole affected shot, with a diagnostic, before revalidation. Caller edits invalidate the grade fingerprint; playback/export throws `.staleResidualLUT` until the caller refits or explicitly removes the affected LUT.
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
- Keep live image memory bounded with duration. Timeline metadata may grow with shot count; explicitly account for it, persist analysis records to disk, and enforce the published v1 shot/keyframe limits in G.2. Long-clip verification distinguishes intended metadata growth from retained-frame leaks.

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

- **Core:** Sendable/Codable grade, boundary, advisor-message, diagnostic, statistics, and timeline value models; complete input/output profiles; pipeline configuration; parameter bounds; LUT descriptors/I/O; CPU reference math; device-budget configuration. Separate correction intent/reference from delivery configuration. Define a versioned serialization format and LUT asset references rather than duplicating LUT data per keyframe.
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
3. **Phase 3 — Vision, Iterative Refinement, and Hybrid Stability.** Implement conservative skin masks on dedicated Vision samples, semantic priors, bounded optimization with baseline-deviation regularization and trust region, transition-aware smoothing, and optional related-shot matching as defined in Appendix G.6. Re-run Phase 2 reference-matching validation with skin constraints enabled.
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
   - [blocking] Playback and export produce rendered pixels within the F.1 playback/export tolerance for identical configurations, including scrubbing and cancellation.
   - [deferrable] Visual agreement on EDR displays.
   - The playback/export gate uses the F.1 tolerance (`<= 1e-4` pre-encode); "identical" means within that tolerance, not bit-identical.
5. **Phase 5 — Broad Device/Codec Hardening.** Run long-duration SDR/HLG/PQ/log workflows at 480p/1080p/4K, real-footage quality assessment, timeline/LUT interoperability checks, and hardware memory/performance profiling. Publish measured limits and outstanding limitations. Do not defer basic color correctness or resource-lifetime validation to this phase.

**Appendix ownership by phase.** Phase 1: A, B (all public declarations, including Phase 2–4 types), C.1–C.4, G.1, G.2 (canonical JSON, frame sources, diagnostics registry), G.3, G.7 tetrahedral interpolation and `.cube` I/O, G.9, G.10 golden vectors. Phase 2: C.5, D.1–D.3, E.1 (without Vision priors), E.4, G.4, G.5 (except skin), G.6 baseline and reference fitting, G.7 transport/lattice, G.8, F.2 fixtures 5–7. Phase 3: D.4, E.2, E.5, G.5 skin, G.6 coordinate descent and related shots, F.2 fixtures 1–4 and 6 rerun. Phase 4: E.3, B.5 compositor. Each phase ends with a written phase report (`Docs/phase-N-report.md`) listing every gate, its result, and unavailable hardware paths.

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

The appendices are normative implementation contracts. Equations, schemas, and pseudocode take precedence over descriptive prose; an implementation must not choose between alternative algorithms. Appendix G supplies the detailed execution contracts referenced by A–F. Contradictions discovered during implementation are specification defects: record the conflicting clauses and stop the affected gate rather than silently choosing an interpretation.

**Reproducibility means equivalent observable behavior within Appendix F tolerances**, not identical compressed files or identical results across different Vision models, remote advisors, or resource tiers. The deterministic conformance mode fixes the device budget to constrained, LUT size to 17, Vision/advisor priors to recorded inputs, PRNG seeds, input sample order, and CPU reduction order. It uses no network. Production diagnostics record effective settings, OS/Vision revision, advisor response, and asset/configuration hashes. Test serialization byte equality separately from numerical image equivalence. Do not change numerical defaults in response to a failed fixture; report the failure and its cause.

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

**Signal normalization.** Every encoded value `V`, `P`, `N`, or `E'` below is a full-range normalized code value: `0.0` is code 0 and `1.0` is the maximum code (`1023` at 10 bits, `255` at 8 bits), obtained after C.2 integer decode and range expansion. Video-range YCbCr is therefore first expanded by C.2, then passed to these functions. The only exception is Canon Log 3, whose published equations are in IRE and are wrapped as stated in item 8.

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
   - **HLG OOTF (forward, scene-linear `E_rgb` -> display-linear `D_rgb` in nits):** with `L_W = output.peakNits` (default `1000.0`), `gamma_sys = resolvedHLGGamma(peakNits: L_W, override: configuration.hlgSystemGamma)` as defined in Appendix G.1 (default peak-derived, equals `1.2` at 1000 nits), `Y_s = max(dot(rec2020_Y, E_rgb), 0)`: `D_rgb = L_W * pow(Y_s, gamma_sys - 1.0) * E_rgb`.
   - **HLG inverse OOTF (display-linear `D_rgb` in nits -> scene-linear `E_rgb`):** `Y_d = max(dot(rec2020_Y, D_rgb), 0)`, `E_rgb = (Y_d > 0 ? pow(Y_d / L_W, (1.0 - gamma_sys) / gamma_sys) : 0) * (D_rgb / L_W)`.
4. **SDR Transfer Functions:**
   - **Pure Power 2.4 (default Rec.709 video EOTF):** `decode(V) = copysign(pow(abs(V), 2.4), V)`; `encode(L) = copysign(pow(abs(L), 1.0/2.4), L)`.
   - **sRGB (default Display P3 SDR EOTF):** `decode(V)`: if `abs(V) <= 0.04045`, `V / 12.92`; else `copysign(pow((abs(V) + 0.055) / 1.055, 2.4), V)`. `encode(L)`: if `abs(L) <= 0.0031308`, `12.92 * L`; else `copysign(1.055 * pow(abs(L), 1.0/2.4) - 0.055, L)`.
   - **BT.1886 (when explicitly requested):** `decode(V) = pow(max(V, 0), 2.4)` (zero black lift `L_B = 0, L_W = 1`, identical to pure power 2.4 on `[0, 1]`).
5. **Apple Log (Rec.2020 primaries, scene-referred):**
   - Constants: `R_0 = -0.05641088`, `R_t = 0.01`, `c = 47.28711236`, `beta = 0.00964052`, `gamma = 0.08550479`, `delta = 0.69336945`, `P_t = c * (R_t - R_0)^2 = 0.20855532` (compute in Double from the constants; do not hard-code a rounded literal; the log branch evaluated at `R_t` agrees to 1e-8).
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
   - The piecewise equations below map **reflection-normalized** linear `x = L / 0.9` to **IRE** `I`. Wrap them exactly as `colour.models.log_encoding_CanonLog3` does with its defaults (`in_reflection=True`, `out_normalised_code_value=True`, `bit_depth=10`): encode `x = L / 0.9`, `I = encodeCLog3(x)`, `V = (I * 876.0 + 64.0) / 1023.0`; decode `I = (V * 1023.0 - 64.0) / 876.0`, `L = 0.9 * decodeCLog3(I)`. Anchor: linear `0.18` → `I = 0.34338937` → `V = 0.35660712`. If the pinned colour-science reference disagrees with this wrapping by more than `1e-6`, Canon Log 3 stays `.unsupportedProfile` and the discrepancy is recorded in the Phase 1 report.
   - `decodeCLog3(V)` (here `V` is IRE `I`):
     - if `V < 0.097465473`: `- (pow(10.0, (0.12783901 - V) / 0.36726845) - 1.0) / 14.98325`
     - else if `V <= 0.15277891`: `(V - 0.12512219) / 1.9754798`
     - else: `(pow(10.0, (V - 0.12240537) / 0.36726845) - 1.0) / 14.98325`
   - `encodeCLog3(L)` (here `L` is reflection-normalized `x`, result is IRE):
     - if `L < -0.014`: `-0.36726845 * log10(1.0 - 14.98325 * L) + 0.12783901`
     - else if `L <= 0.014`: `1.9754798 * L + 0.12512219`
     - else: `0.36726845 * log10(14.98325 * L + 1.0) + 0.12240537`

#### A.3 Input Interpretation into Scene-Relative Linear DWG

Every input converts to scene-relative linear DWG (where nominal diffuse white = `1.0` and middle grey = `0.18`) using its declared `InputNormalization`:
- **Scene-referred log / linear** (`DWG/DI`, `ACEScg`, `Apple Log`, `S-Log3`, `ARRI LogC3`, `Canon Log3`): decode transfer function → multiply by `M_src_to_DWG`. No inverse ODT.
- **PQ display-referred (`Rec.2020 PQ`):** `L_nits = decodePQ_nits(V)` → normalize by `inputReferenceWhiteNits` (default `203.0`): `L_rel = L_nits / inputReferenceWhiteNits` → multiply by `M_Rec2020_to_DWG`.
- **HLG (`Rec.2020 HLG`):** `E_rgb = decodeHLG_invOETF(V)` → apply HLG OOTF at `inputHLGPeakNits` (default `1000.0`; gamma resolved from the input peak and optional override) to get display nits `D_rgb` → normalize by `inputReferenceWhiteNits` (default `203.0`): `L_rel = D_rgb / inputReferenceWhiteNits` → multiply by `M_Rec2020_to_DWG`. (At `E = 0.75` signal, `D ≈ 203 nits` → `L_rel ≈ 1.0`.)
- **SDR display-referred (`Rec.709`, `Display P3`):** decode EOTF (pure 2.4 for Rec.709; sRGB for Display P3) → `L_rel` (diffuse white `1.0`, `0.18` grey) → multiply by `M_src_to_DWG`. Do not apply an unverified inverse-filmic curve by default (`inverseRenderingMode = .directDisplayLinear`).
- **Scene-linear DWG (`.dwg` + `.linear`):** identity conversion. Used by synthetic test frame sources (G.2) and LUT profiles.

**Supported profile combinations (exhaustive for v1).** Any `(primaries, transferFunction)` pair not listed returns `.unsupportedProfile` in the role where it is used.

| Primaries | Transfer | Scene-referred | Input | Output (delivery) | Look-LUT profile | Notes |
|---|---|---|---|---|---|---|
| `.rec709` | `.rec709Power24` | no | yes | yes (SDR) | no | |
| `.rec709` | `.bt1886` | no | yes | yes (SDR) | no | identical math to power 2.4 on `[0,1]`, negatives clamp per A.2 |
| `.displayP3` | `.sRGB` | no | yes | yes (SDR) | no | |
| `.rec2020` | `.pq` | no | yes | yes (HDR) | no | |
| `.rec2020` | `.hlg` | no | yes | yes (HDR) | no | |
| `.rec2020` | `.appleLog` | yes | yes | no | yes | |
| `.dwg` | `.davinciIntermediate` | yes | yes | no | yes | residual LUT profile |
| `.dwg` | `.linear` | yes | yes | no | yes | |
| `.acesCG` | `.linear` | yes | yes | no | yes | D60, Bradford to D65 |
| `.sGamut3` / `.sGamut3Cine` | `.sLog3` | yes | yes | no | yes | |
| `.arriWideGamut3` | `.arriLogC3` | yes | yes (`cameraVariant == .arriEI800` required) | no | yes | |
| `.canonCinemaGamut` / `.rec2020` | `.canonLog3` | yes | yes, subject to item 8 verification | no | yes | |

`isSceneReferred` must equal the table value; a mismatch is `.invalidConfiguration`. `ycbcrMatrix` is required for YCbCr pixel formats and must be `nil` for RGB formats; `.bt709` pairs with `.rec709`/`.displayP3` primaries and `.bt2020NCL` with `.rec2020`; camera-log YCbCr sources use the matrix declared in their container metadata or the caller override.

#### A.4 Primary Grade Operation Order, Formulas, Units, and Bounds

Operations execute in this **exact fixed order**. Let `rgb` be scene-relative linear DWG (`SIMD3<Float>`):

1. **Exposure (linear DWG):** `rgb = rgb * exp2(exposure)`.
   - Unit: stops (EV). Identity: `0.0`. Bounds: `[-4.0, +4.0]`.
2. **Bradford White Balance (linear DWG):**
   - Units: `temperature` in `[-1.0, +1.0]` (identity `0.0`; positive warms by adapting a higher-CCT source toward D65). Let `m0 = 1e6 / 6504`, `m = temperature >= 0 ? m0 + temperature * (100 - m0) : m0 + (-temperature) * (250 - m0)` and `T_src = 1e6 / m`. Thus `-1 -> 4000 K`, `0 -> 6504 K`, `+1 -> 10000 K`; `tint` in `[-1.0, +1.0]` (identity `0.0`, `duv = tint * 0.03`).
   - Compute the D65-anchored Planckian-locus approximation and signed perpendicular offset exactly as specified in Appendix G.1 (zero temperature/tint must produce identity), convert to `XYZ_s`, compute Bradford CAT matrix `M_wb = M_XYZ_to_DWG * M_B^-1 * diag(LMS_D65 / LMS_s) * M_B * M_DWG_to_XYZ`, apply `rgb = M_wb * rgb`.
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
9. **Optional User Look LUT, then Residual LUT(s) (G.3 order):**
   - A `.postPrimaryLook` user LUT must have `inputProfile == outputProfile`, and that profile must be a scene-referred "Look-LUT profile" from the A.3 table; otherwise `.invalidConfiguration`. If the profile is DWG/DI, apply to `v` directly. Otherwise: `rgb = decodeDI(v)`, convert linear DWG → LUT primaries (inverse of the A.1 path, including CAT for ACEScg), encode with the LUT transfer, apply the LUT (with C.1 intensity blend in that encoded space), decode the LUT transfer, convert back to linear DWG, and `v = encodeDI(rgb)`.
   - Residual LUTs are always DWG/DI and apply to `v` directly, blended per G.3 during baked dissolves.
   - A `.completeOutputTransform` user LUT is supported only for rendering/exporting existing timelines, not automatic analysis/solving (H.3). It replaces steps 10 and all of A.6. Its `inputProfile` must be a scene-referred Look-LUT profile, converted from `v` as above; its `outputProfile` must equal `OutputConfiguration.profile`. Its output is the final transfer-encoded RGB: clipping (G.5) counts output channels outside `[-1e-6, 1+1e-6]`, then values are clamped to `[0,1]` and passed to C.2 YCbCr conversion.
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

When `OutputConfiguration.toneMappingMode == .bypass`, skip tone/gamut mapping and directly convert linear DWG → output gamut → output transfer function. Bypass is the same-space identity-test configuration; any encoding clamp is still counted as clipping. `referenceWhiteNits` is a display-linear unit scale, not a promise that the default shoulder preserves scene white. For SDR 100/100, neutral linear `1.0` maps to `0.8` (80 nits), `0.18` maps to 18 nits, and the shoulder approaches 100 nits asymptotically. Store these as normative vectors. HDR 1000/203 preserves linear `1.0` at 203 nits. `output_Y_weights` below is the middle row of the output primaries' `RGB -> XYZ` matrix from A.1. Otherwise (`toneMappingMode == .filmicRolloff`):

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
- **Metal Shader Loading (deterministic across `swift test` and Xcode):** Place all `.metal` source files under `Sources/AutoColorRender/Shaders/` with `.process("Shaders")`. At initialization, `MetalShaderLibrary` first checks `try? device.makeDefaultLibrary(bundle: Bundle.module)`; if nil (the standard `swift test` CLI case), it concatenates/loads the bundled `.metal` source files from `Bundle.module` in deterministic sorted filename order and compiles them once via `device.makeLibrary(source:options:)` with safe math: `options.mathMode = .safe` under `if #available(macOS 15, iOS 18, *)`, else `options.fastMathEnabled = false` (preserves NaN/Inf/sign fidelity). To make source compilation unambiguous, v1 has exactly one shader file, `Shaders/AutoColor.metal`, holding all kernels and helpers in one translation unit (no headers, no additional `.metal` files).
- **Test targets:** `.target(name: "AutoColorTestSupport", dependencies: ["AutoColorCore", "AutoColorRender", "AutoColorAnalysis"], path: "Tests/AutoColorTestSupport")` (fixture generators, `SyntheticFrameSource`, mocks); test targets `AutoColorCoreTests` (with `resources: [.copy("Golden")]`), `AutoColorRenderTests`, `AutoColorAnalysisTests`, `AutoColorStrategiesTests` (with `resources: [.copy("Golden")]`), and `AutoColorKitTests`, each depending on its module plus `AutoColorTestSupport`. Use `swiftLanguageModes: [.v6]` for all targets. No third-party package dependencies.

#### B.2 Core Public Types and Module Placement

- **`AutoColorCore`:**
  - `public struct ColorSpaceProfile: Sendable, Codable, Hashable`: `primaries: ColorPrimaries`, `transferFunction: TransferFunction`, `isSceneReferred: Bool`, `ycbcrMatrix: YCbCrMatrix?`, `range: SignalRange`, `cameraVariant: CameraVariant?`.
    - `ColorPrimaries`: `.rec709`, `.displayP3`, `.rec2020`, `.dwg`, `.acesCG`, `.sGamut3`, `.sGamut3Cine`, `.arriWideGamut3`, `.canonCinemaGamut`.
    - `TransferFunction`: `.linear`, `.sRGB`, `.rec709Power24`, `.bt1886`, `.pq`, `.hlg`, `.davinciIntermediate`, `.appleLog`, `.sLog3`, `.arriLogC3`, `.canonLog3`.
    - `YCbCrMatrix`: `.bt709`, `.bt2020NCL`. `SignalRange`: `.video`, `.full`. `CameraVariant`: `.arriEI800`.
  - `public struct InputNormalization: Sendable, Codable, Hashable`: `referenceWhiteNits: Float` (default `203.0`), `hlgPeakNits: Float` (default `1000.0`), `hlgSystemGamma: Float?` (default `nil` = peak-derived; explicit override must be in `[1.0, 1.5]`), `inverseRenderingMode: InverseRenderingMode` (default `.directDisplayLinear`).
  - `public struct OutputConfiguration: Sendable, Codable, Hashable`: `profile: ColorSpaceProfile`, `referenceWhiteNits: Float` (SDR `100.0`, HDR `203.0`), `peakNits: Float` (SDR `100.0`, HDR `1000.0`), `toneMappingMode: ToneMappingMode` (`.filmicRolloff`, `.bypass`; no default value — the caller always states it), `static func recommended(input: ColorSpaceProfile, output: ColorSpaceProfile) -> OutputConfiguration` (returns `.bypass` when the input is display-referred SDR and the output is SDR, so an identity grade leaves SDR→SDR footage unchanged; otherwise `.filmicRolloff`; SDR uses 100/100 and HDR 203/1000), `hlgSystemGamma: Float?` (default `nil` = peak-derived; explicit override must be in `[1.0, 1.5]`).
  - `public struct ColorPipelineConfiguration: Sendable, Codable, Hashable`: `inputProfile: ColorSpaceProfile?` (`nil` = auto-detect), `inputNormalization: InputNormalization`, `output: OutputConfiguration`, `userLookLUT: LUTAssetReference?`, `maxCLLPolicy: MaxCLLPolicy` (default `.omit`), `audioPolicy: AudioExportPolicy` (default `.passthroughOnly`), `allowSDRFallback: Bool` (default `false`), `strategy: StrategyConfiguration` (Appendix G.2).
  - `public struct GradeParameters: Sendable, Codable, Hashable`: `exposure: Float`, `temperature: Float`, `tint: Float`, `contrast: Float`, `pivot: Float`, `liftMaster: Float`, `liftRGB: SIMD3<Float>`, `gammaMaster: Float`, `gammaRGB: SIMD3<Float>`, `gainMaster: Float`, `gainRGB: SIMD3<Float>`, `shadows: Float`, `highlights: Float`, `saturation: Float`, `vibrance: Float`, `colorMatrix: [Float]` (9 row-major elements), `userLUTIntensity: Float` (identity `1`, bounds `[0,1]`; effective look intensity is descriptor intensity multiplied by this value). Static `identity`, `clamped()`, `interpolated(to:t:)`.
  - `public struct GradeKeyframe: Sendable, Codable, Hashable`: `shotID: Int`, `timeSeconds: Double`, `parameters: GradeParameters`. Hard cuts are owned solely by `ShotBoundary`; do not duplicate a hard-cut flag in keyframes.
  - `public struct GradeTimeline: Sendable, Codable, Hashable`: `schemaVersion: Int` (`= 1`), `keyframes: [GradeKeyframe]`, `shotBoundaries: [ShotBoundary]`, `shots: [ShotRange]`, `residualLUTs: [UUID: LUTAssetReference]`, `shotResidualLUTMap: [Int: UUID]`, `residualGradeFingerprints: [Int: String]`, `provenance: TimelineProvenance`, `residualProvenance: [Int: ResidualProvenance]` (H.2). Methods `public func evaluate(at timeSeconds: Double) throws -> GradeParameters` and `public func renderState(at timeSeconds: Double) throws -> FrameRenderState`, following Appendix G.3. Staleness is derived by comparing fingerprints, never trusted from a caller-maintained boolean. `ShotBoundary`, `ShotRange`, `FrameRenderState`, statistics value types, and diagnostic value types belong to Core; Core must not import Analysis.
  - `public struct LUTDescriptor: Sendable, Codable, Hashable`: `id: UUID`, `size: Int` (`17` or `33`), `inputProfile: ColorSpaceProfile`, `outputProfile: ColorSpaceProfile`, `domainMin: SIMD3<Float>`, `domainMax: SIMD3<Float>`, `shaper: LUTShaper` (`.none` in v1), `placement: LUTPlacement` (`.postPrimaryLook`, `.completeOutputTransform`), `outOfDomainBehavior: LUTOutOfDomainBehavior` (`.reject`, `.clampWithDiagnostic`, `.preserveInput` for same-profile residuals only), `intensity: Float` (bounds `[0,1]`).
  - `public struct DeviceBudget: Sendable, Codable, Hashable`: `tier: DeviceMemoryTier`, `maxInFlightFrames: Int`, `outputPoolDepth: Int`, `maxProxyCountInRAM: Int`, `defaultLUTSize: Int`, `visionMaxEdge: Int`.
- **`AutoColorRender`:** `MetalColorProcessor`, `VideoGradeExporter`, `MetalVideoCompositor`, `MetalLossEvaluator`, `MetalProxyDownsampler`.
- **`AutoColorAnalysis`:** `VideoAnalyzer`, `AnalyzedScene`, `ProxyStore`, `AnalysisRecordStore`, `VisionSemanticAnalyzer`. `ShotBoundary` and `KeyframeStatistics` are Core value types imported here, not declared in Analysis.
- **`AutoColorStrategies`:** `ColorCorrectionStrategy` protocol (`func solve(scene: AnalyzedScene, config: ColorPipelineConfiguration, reference: AnalyzedScene?) async throws -> GradeTimeline`), `AnalyticalBaselineStrategy`, `IterativeRefinementStrategy`, `SlicedOTLUTSynthesizer`, `ColorAdvisorProvider` protocol, `RESTColorAdvisor`, `HybridColorStrategy`.
- **`AutoColorKit`:** `public actor AutoColorPipeline` exposing:
  - `analyze(assetURL: URL, config: ColorPipelineConfiguration, mode: AnalysisMode, strategy: StrategySelection, referenceURL: URL?, referenceInterpretation: ReferenceInterpretation? = nil, advisor: (any ColorAdvisorProvider)?) async throws -> (AnalyzedScene, GradeTimeline, AnalysisDiagnostics)`
  - `makeVideoComposition(asset: AVAsset, timeline: GradeTimeline, config: ColorPipelineConfiguration) async throws -> AVVideoComposition`
  - `export(assetURL: URL, outputURL: URL, timeline: GradeTimeline, config: ColorPipelineConfiguration, codec: ExportCodec, progress: (@Sendable (Double) -> Void)?) async throws -> ExportDiagnostics`
  - `exportLUT(timeline: GradeTimeline, at timeSeconds: Double?, config: ColorPipelineConfiguration, descriptor: LUTDescriptor, outputCubeURL: URL, manifestURL: URL) throws` (semantics in B.4)
  - `init(lutAssetRoot: URL)` (G.2), plus `package` overloads `analyze(source: any VideoFrameSource, ...)` and `export(source: any VideoFrameSource, outputURL: URL, ...)` with otherwise identical parameters and semantics (G.2 frame sources). The public URL APIs wrap `AVAssetFrameSource`.

#### B.3 Error Taxonomy (`AutoColorError`)

```swift
public enum AutoColorError: Error, Sendable, Equatable {
    case unsupportedComposition(String)
    case validationFailed(String)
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
- `exportLUT` writes the cube to `outputCubeURL` and the manifest to `manifestURL`. Both URLs must be file URLs in the same directory (otherwise `.invalidConfiguration`); the caller chooses the names. The manifest contains: `{ "schemaVersion": 1, "cubeFile": "<basename of outputCubeURL>", "sha256": "<64-hex of cube bytes>", "sourceTimeSeconds": <Double|null>, "descriptor": <LUTDescriptor>, "pipelineConfig": <ColorPipelineConfiguration> }`. All SHA-256 values in this plan are 64 lowercase hex characters.
- **Exported lattice semantics.** `descriptor.size` nodes per axis span `[domainMin, domainMax]` uniformly; node `(i,j,k)` has coordinates `domainMin + (i,j,k)/(size-1) * (domainMax-domainMin)` and is written in C.1 R-fastest order. Node values are computed on CPU in Double with the frame render state at the selected time (G.3):
  - `.postPrimaryLook` (look-only): `descriptor.inputProfile` and `outputProfile` must both be DWG/DI. Treat the node as DI `v`, apply `decodeDI`, A.4 steps 1–9 (primaries, user look, residual blend), and write the resulting DI. No input interpretation and no output rendering.
  - `.completeOutputTransform`: `descriptor.inputProfile` is any A.3 input profile and `descriptor.outputProfile` must equal `config.output.profile`. Treat the node as encoded input RGB, apply A.3 input interpretation with `config.inputNormalization`, A.4 steps 1–10, then A.6 with `config.output` unless an existing complete-output user LUT has already supplied final encoded RGB (H.3), and write the transfer-encoded output RGB (after A.6's clamp). The exported LUT itself has `intensity = 1`.
  - Shapers are never written. The exported `.cube` contains `TITLE "AutoColorKit <descriptor.id lowercase>"`.

#### B.5 Concurrency Model and Playback Compositor

- **Isolation (Swift 6 language mode).** Value models are `Sendable` structs. Stateful owners are actors: `AutoColorPipeline`, `VideoGradeExporter`, `CapacityController` (C.4), `ProxyStore`, `AnalysisRecordStore`, `VideoAnalyzer`. `MetalColorProcessor`, `MetalLossEvaluator`, and `MetalProxyDownsampler` are `final class ...: @unchecked Sendable` whose stored properties are immutable after `init` (device, queue, pipeline states); their bounded caches are guarded by one `OSAllocatedUnfairLock` each. Strategies are `Sendable` structs with `async` methods.
- **Non-Sendable framework objects.** `CVPixelBuffer`, `CVMetalTexture`, `MTLTexture`, and `CMSampleBuffer` cross isolation boundaries only inside `package struct` wrappers marked `@unchecked Sendable` (`SourceFrame`, `RenderedFrame`), each documented with its single owner at every point in time per C.4. Do not mark AVFoundation reader/writer objects Sendable; they are created and used only inside the owning actor. Do not use `nonisolated(unsafe)` or `@preconcurrency import` except `@preconcurrency import AVFoundation` where the SDK lacks annotations.
- **Compositor.** `MetalVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable` processes requests on one private serial `DispatchQueue` and declares `supportsHDRSourceFrames = true`, `supportsWideColorSourceFrames = true`, and source/render pixel buffer attributes of `x420` (HDR) or `BGRA` (SDR) per `OutputConfiguration`. `GradeCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable` stores immutable `timeline`, `config`, loaded LUT tables, and the source `trackID`; `timeRange` covers the whole track, `requiredSourceTrackIDs = [trackID]`, `passthroughTrackID = kCMPersistentTrackID_Invalid`, `enablePostProcessing = false`, `containsTweening = true`. `makeVideoComposition` builds one `AVMutableVideoComposition` with `customVideoCompositorClass = MetalVideoCompositor.self`, that single instruction, `renderSize = naturalSize`, `frameDuration = track.minFrameDuration` (fallback `1/30`), and color primaries/transfer/matrix keys from `OutputConfiguration`. The compositor converts composition time to media time with the G.3 first-PTS offset and calls `timeline.renderState(at:)`; it shares the exact render code used by `VideoGradeExporter`. Cancelled requests call `finishCancelledRequest()`.

---

### Appendix C — LUT, Pixel Format, YCbCr, Export, and Memory Contracts

#### C.1 `.cube` Parsing, Writing, and Interpolation

- **Supported directives:** `#` comments, `TITLE "<str>"`, `LUT_3D_SIZE <17|33>`, `DOMAIN_MIN <r> <g> <b>`, `DOMAIN_MAX <r> <g> <b>`. Default domain if omitted: `[0, 0, 0]` to `[1, 1, 1]`.
- **Unsupported directives:** `LUT_1D_SIZE`, `LUT_3D_INPUT_RANGE`, sizes other than `17` or `33`, non-finite numbers, or `domainMin >= domainMax` → throw `AutoColorError.unsupportedLUTFormat`.
- **Table ordering:** Standard `.cube` order: R varies fastest, then G, then B (`index = r + size * (g + size * b)`).
- **CPU & GPU interpolation:** Exact tetrahedral interpolation using Appendix G.7 (including ties and endpoint indexing). Intensity blend: `mix(input_in_lut_output_space, lut_out, intensity)` when `placement == .postPrimaryLook`; when `placement == .completeOutputTransform`, both descriptor intensity and grade `userLUTIntensity` must be `1.0`, no residual LUT may be attached and no second ODT runs (enforced; otherwise throw `.duplicateOutputTransform`).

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
- **4:2:0 Chroma siting:** Output uses top-left co-sited chroma (type 2, offsets `(0,0)`), signaled consistently in buffer attachments and encoded output. Compute YCbCr from **transfer-encoded RGB**, never linear RGB. At chroma index `(i,j)`, filter Cb/Cr centered at luma `(2i,2j)` with separable taps `[1/4, 1/2, 1/4]` at offsets `[-1,0,1]`, edge-clamped; quantize only after filtering. Input chroma reconstruction is bilinear at its declared sample positions (type 0 `(0,0.5)`, type 1 `(0.5,0.5)`, type 2 `(0,0)`), with edge clamping. Honor attachments; if absent, require `inputChromaSiting` for YCbCr inputs. Other sitings return `.unsupportedPixelFormat`. Do not infer siting from codec alone. See [ITU H.273 Table 8](https://www.itu.int/rec/dologin_pub.asp?id=T-REC-H.273-202309-T%21%21PDF-E&lang=e&type=items).
- **10-bit full range (`xf20`):** `Y_10 = clamp(round(1023*Y),0,1023)`, `C_10 = clamp(round(512+1023*C),0,1023)`, with the same MSB packing. All quantization uses nearest, ties away from zero; clamp 8-bit results to `[0,255]`. Integer decode exactly reverses the corresponding scale/offset before chroma reconstruction. Normalized `r16Unorm` reads recover `code10 = round(sample*65535)/64`, not `sample*1023`.
- `inputChromaSiting: ChromaSiting?` is a pipeline configuration field (default `nil`); `.left`, `.center`, `.topLeft` correspond to types 0, 1, 2. Conflicting explicit override wins and is diagnosed. Require even output dimensions for 4:2:0; reject instead of silently resizing.

#### C.3 Export Policies and Metadata

- **`ExportCodec`:** `.hevcMain10` (`AVVideoCodecType.hevc`, `kVTProfileLevel_HEVC_Main10_AutoLevel`), `.hevc8Bit`, `.proRes422`, `.proRes422HQ`, `.proRes4444`. Check `VTCopyVideoEncoderList` / `AVAssetWriter.canApply(outputSettings:forMediaType:)` before starting; throw `.encoderUnavailable` if absent.
- **`AudioExportPolicy`:** `.passthroughOnly` (default; preserve every compatible audio track and its timing, otherwise throw `.unsupportedAudioTrack`), `.passthroughOrAAC` (only mono/stereo tracks may fall back to AAC-LC, preserving channel count, 48 kHz, 128 kbps mono / 256 kbps stereo; reject other layouts), `.omit`. Do not silently downmix. Preserve track start offsets and trim to the video time range; do not stretch audio.
- **`MaxCLLPolicy`:** `.twoPass`, `.omit` (default). No estimated mode in v1.
  - For each actual graded output pixel in display-linear nits `(R_n,G_n,B_n)` after tone/gamut mapping, let `M_pixel = max(R_n,G_n,B_n)`. `MaxCLL = ceil(max_frames(max_pixels(M_pixel)))`; `MaxFALL = ceil(max_frames(mean_pixels(M_pixel)))`. Measure every frame, including transitions, using the final frozen timeline; use full-resolution pixels, not proxies or marginal percentiles.
  - `.twoPass`: finish validation and freeze configuration/timeline/LUT hashes, scan rendered frames for these values, then encode with the same render state. Abort if hashes or the source change between passes. Serialize the fields only for PQ/HLG exports; SDR rejects `.twoPass`. If the encoder cannot write the measured metadata, throw `.invalidConfiguration`; the caller may explicitly select `.omit`.
- **Output color tags:** Always write `AVVideoColorPrimariesKey`, `AVVideoTransferFunctionKey`, and `AVVideoYCbCrMatrixKey` matching `OutputConfiguration`. Strip all Dolby Vision RPU / `kCMFormatDescriptionExtension_VerbatimISOSampleEntry` / ambient viewing tags.

#### C.4 Device Memory Tiers and Concurrency Backpressure

Determine tier at runtime from `ProcessInfo.processInfo.physicalMemory`:
- **Constrained (`< 8 GB` RAM, e.g., baseline iPhone):** `maxInFlightFrames = 1`, `outputPoolDepth = 2`, `maxProxyCountInRAM = 64`, `defaultLUTSize = 17`, `visionMaxEdge = 1024`.
- **Standard (`8 GB ..< 24 GB` RAM):** `maxInFlightFrames = 2`, `outputPoolDepth = 3`, `maxProxyCountInRAM = 256`, `defaultLUTSize = 33`, `visionMaxEdge = 1280`.
- **High (`>= 24 GB` RAM):** `maxInFlightFrames = 3`, `outputPoolDepth = 4`, `maxProxyCountInRAM = 512`, `defaultLUTSize = 33`, `visionMaxEdge = 1536`.

Use an actor-based capacity controller with an exactly-once permit object. Acquisition is cancellable. Until command-buffer submission, the submitting task owns the permit and releases it on all early exits. Before `commit`, install the completion handler and transfer ownership of the permit and retained input/CVMetalTexture resources to the submitted-work record. Only GPU completion releases that permit; cancellation after submission requests no further work but does not release GPU-owned resources early. The completion handler schedules an actor release and records errors. Never release the same permit in both `defer` and completion. Output-pool capacity is separately held until encoder/downstream ownership ends. Test pre-submit failure, post-submit cancellation, GPU failure, and duplicate callback defense with a mocked completion queue; assert available capacity never exceeds its configured limit.

#### C.5 Input Metadata Detection Rules

Inspect `CMFormatDescription` extensions (`ColorPrimaries`, `TransferFunction`, `YCbCrMatrix`, `FullRangeVideo`) and QuickTime metadata (`com.apple.quicktime.camera.color-space` / Apple Log tags):
- Resolve explicit profile override first, supported camera/log metadata second, then consistent core tags; never let generic core tags mask a camera-log tag. All 3 core tags present & consistent with a supported combination → `confidence = 1.0`. Contradictory metadata without an override throws `.ambiguousInputMetadata` at any bit depth. Profile confidence is separate from correction/intent confidence.
- Apple Log QuickTime metadata present → `.appleLog` + `.rec2020`, `confidence = 0.95`.
- Rec.2020 + HLG with Dolby Vision Profile 8.4 track box → `.rec2020` + `.hlg`, `confidence = 0.95`, diagnostic `.dolbyVisionBaseLayerUsed`.
- Missing tags on 8-bit SDR → fallback only if caller enables `allowSDRFallback = true` (default `false`; opt-in for 8-bit `420v`/`420f`/`BGRA` → Rec.709 `rec709Power24`, `confidence = 0.5`, recorded in diagnostics); for 10-bit sources with missing/contradictory tags → throw `AutoColorError.ambiguousInputMetadata`.

---

### Appendix D — Analysis, Cut Detection, Statistics, and Vision Masking

#### D.1 Cut and Transition Detection Algorithm

- **Input:** Every decoded frame (in `.accurate` mode) downsampled on GPU to `64 × 36` in DI `[0, 1]`.
- **Feature:** 3-channel 32-bin normalized histogram `H_t` (`96` floats summing to `3.0`) + mean DI luminance `μ_t`.
- **Distance:** `d_t = 0.5 * sum_i |H_t[i] - H_{t-1}[i]|` (in `[0.0, 3.0]`).
- **Adaptive threshold:** Over sliding window `W = 15` previous non-event frames, `T_cut = max(0.45, mean(d) + 4.5 * std(d))`.
- **Event classification features (commit rules and precedence are in Appendix G.4):**
  - **Flash/Strobe:** `d_t >= T_cut`, brightness increase `μ_t - μ_{t-1} >= 0.20`, and return within `<= 3` frames satisfying `0.5 * sum |H_{t+k} - H_{t-1}| < 0.25`. Mark frames `t ..< t+k` as `.flash` (excluded from stats).
  - **Hard Cut:** `d_t >= T_cut` and not a flash. Record `.hardCut` at frame `t`.
  - **Dissolve/Fade:** Initiate with `d_t` in `[0.08, T_cut)` for `>= 6` consecutive frames while cumulative drift `0.5 * sum |H_{t_end} - H_{t_start}| >= 0.40`. After confirmation use G.4’s `[0.08,1.25)` continuation band. Record `.dissolve(start, end)` with linear mix ratio `(t - start) / (end - start)`.
  - **Gradual Exposure Ramp:** Within a shot (no cut/dissolve), `|μ_t - μ_{lastKF}| >= 0.06` DI over `>= 15` frames → insert an interior keyframe. (Near DI 0.24, 1 EV moves `μ` by about 0.066 DI because of the DI `A` offset, so a 1 EV ramp crosses this threshold once. A ramp's per-frame distance must stay below the 0.08 dissolve floor to be classified as a ramp.)
- **Fast strided mode (`.fastStrided`):** Decode continuously but measure the first frame at or after each media-time multiple of `0.5s`; whenever `d >= 0.35`, re-decode the bracket between retained sample timestamps frame-by-frame to localize the cut. Do not assume constant frame rate or that inter-frame codecs permit isolated frame decoding. Report `AnalysisMode.fastStrided` in diagnostics.

#### D.2 Proxy Sampling and Disk Spill

- **Per-shot keyframe placement:** Skip the first and last `min(2, shotFrames / 4)` frames of each shot. Sample ordinary keyframes by the exact G.4 two-second midpoint schedule, minimum `1` and maximum `8` per shot, plus any interior exposure-ramp keyframes.
- **Proxy format:** `256 × 144` `rgba16Float` in scene-relative linear DWG (`294,912 bytes` per proxy).
- **Analysis image geometry (proxies, 64×36 detector features, Vision samples).** Proxies and detector features are always exactly `256 × 144` and `64 × 36` regardless of source aspect ratio: the whole stored source rectangle is stretched non-uniformly, never cropped or padded, so every destination pixel covers equal source area. They use stored buffer orientation (no rotation). Downsampling is an exact area-weighted box filter in linear DWG: destination pixel `(x,y)` averages the source rectangle `[x*W/w, (x+1)*W/w) × [y*H/h, (y+1)*H/h)`, weighting each source pixel by its fractional overlap; alpha is set to 1. Vision samples apply the preferred transform's 90° rotation, preserve aspect ratio, and scale so the long edge is `min(visionMaxEdge, sourceLongEdge)` with the short edge `round(short * scale)`, using the same box filter. Vision-derived masks are rotated back to stored orientation before they are area-averaged to proxy size.
- **Disk spill:** When in-memory proxy count reaches `budget.maxProxyCountInRAM`, flush oldest proxies to `<NSTemporaryDirectory>/AutoColorKit-<UUID>/proxies.bin` (raw packed float16 at byte offset `index * 294912`) + `index.json`. Clean up temp directory on `ProxyStore` deinit.

#### D.3 Full-Resolution Noise and Clipping Statistics

Computed from full-resolution scene-relative linear DWG during decode. Define `Y_DI = encodeDI(dot(DWG_Y, rgb))`; this is not `dot(DWG_Y, encodeDI(rgb))`. CPU reference reductions run in row-major order in Double; GPU reductions use the fixed tiles and reduction trees in H.4; solver decisions use CPU Double measurements as specified there. Histogram ranges and sample storage follow Appendix G.5:
- **Noise estimator:** Convert full-res luminance to DI `Y_DI`. Apply 3×3 Laplacian kernel `[[0, 1, 0], [1, -4, 1], [0, 1, 0]]` scaled by `1 / sqrt(20)` on a strided 2×2 grid. Exclude edge pixels where `|Sobel(Y_DI)| > 0.05`. Bucket residuals by `Y_DI` into 3 bands: `shadows (< 0.25)`, `midtones (0.25 ..< 0.65)`, `highlights (>= 0.65)`. Estimate `sigma_band = 1.4826 * median(|r|)` per band (approximated via 256-bin histogram of `|r|` in `[0, 0.1]`).
- **Clipping & headroom:** Compute exact min, max, and 256-bin DI + log2-headroom percentiles: `p0.1, p1, p5, p10, p50, p90, p95, p99, p99.9, p100` for `R, G, B, Y_DWG`, plus output-clipping measurements defined in Appendix G.5. Working-space values exceeding `R_max` are not themselves output clipping.

#### D.4 Vision Skin Masking and Scene Label Mapping

- **Skin mask (all steps in this order, at Vision-sample resolution until step 5):**
  1. Run `VNDetectFaceLandmarksRequest` with `revision = VNDetectFaceLandmarksRequestRevision3` on the D.2 Vision sample. Keep faces with `confidence >= 0.6`; `faceWidth` is the bounding-box width in Vision-sample pixels.
  2. Per face, build the `faceContour` polygon (closed by joining endpoints) and subtract the closed polygons `leftEye`, `rightEye`, `leftEyebrow`, `rightEyebrow`, `outerLips`. Rasterize at pixel centers with even-odd filling; union across faces.
  3. Erode the union by a disk of radius `ceil(0.04 * faceWidth)` using each face's own radius within its bounding box (largest radius where boxes overlap). `polygonPixels` is the eroded count.
  4. Render the Vision sample with **identity primaries** under the configured output transform, convert to display Oklab (G.5), and keep pixels with `L in [0.22, 0.88]`, hue in `[15°, 75°]`, `C in [0.02, 0.22]`. `passingPixels` is that count. `skinMaskConfidence = (passingPixels / max(polygonPixels,1)) * meanFaceConfidence` over kept faces.
  5. Rotate the passing mask to stored orientation, area-average to `256 × 144` with the D.2 box filter, and threshold at `>= 0.5`. Disable skin loss (all-zero mask, confidence 0) when no face is kept, `skinMaskConfidence < 0.35`, or the proxy mask has fewer than `40` set pixels.
  The mask stays fixed during candidate evaluation.
- **`VNClassifyImageRequest` label → `SceneSemanticPriors` mapping** (take max confidence across matching labels; unknown labels provide no evidence, rather than evidence of ordinary lighting; see Appendix G.5):
  - `darknessIntent`: `night`, `nightclub`, `fireworks`, `astronomy`, `candle`, `silhouette`, `dark` (weight `1.0`).
  - `coloredLightIntent`: `stage`, `concert`, `neon`, `sunset`, `sunrise`, `disco`, `theater` (weight `1.0`).
  - `highKeyIntent`: `snow`, `beach`, `sky`, `clouds`, `studio` (weight `0.8`).
  - Matching is exact, case-sensitive identifier equality; prior value = `weight * max(confidence)` over matching observations, clamped to `[0,1]`. Phase 3 includes a test that intersects these lists with `VNClassifyImageRequest().supportedIdentifiers()` on the host and records the result in the phase report. Identifiers absent from the host taxonomy are dropped (diagnostic `unknownVisionLabel` once per analysis); do not substitute synonyms or substrings. Use the request's default revision and record it as `visionRevision`.

---

### Appendix E — Automatic Correction Strategies & Optimization Constants

#### E.1 Strategy 1 — Analytical Baseline

1. **Illuminant estimation (Shades-of-Gray `p = 6` in linear DWG):**
   - Over non-clipped midtone pixels (`Y_DI in [0.15, 0.85]`), compute `e_c = (mean(max(c, 0)^6))^(1/6)` for `c in {R, G, B}`. Normalize `e /= mean(e)`.
   - Convert `e` to Oklab `(a_e, b_e)`; `castMag = sqrt(a_e^2 + b_e^2)`.
   - **Illuminant confidence:** `conf_wb = clamp(1.0 - priors.coloredLightIntent, 0.1, 1.0) * smoothstep(0.015, 0.06, castMag) * clamp(1.0 - chromaVariance / 0.08, 0.2, 1.0)`.
   - Fit `(temperature, tint)` analytically to minimize `||M_wb(temp, tint) * e - (1, 1, 1)||^2` via 2D Gauss-Newton (5 iterations), then scale by `0.75 * c_wb` and clamp `|temperature| <= 0.6`, `|tint| <= 0.4`.
2. **Darkness tiers & exposure/shadow caps:**
   - All `p10_DI`, `p50_DI`, and `p90_DI` used by strategies (tiers, targets, contrast, evidence, `L_exposure`) are G.5 **proxy order statistics** of the keyframe; full-resolution histogram percentiles (D.3) are used only for clipping/headroom diagnostics.
   - Classify from source `p50_DI` and `priors.darknessIntent`, testing Tier 3 first, then Tier 2, then Tier 1, then Tier 0. Appendix G.6 defines the actual exposure/shadow solution:
     - **Tier 0 (Normal):** `p50_DI >= 0.28` → target `p50_DI = 0.38`, `maxExpBoost = +1.5 EV`, `maxShadows = +0.35`.
     - **Tier 1 (Dim):** `0.18 <= p50_DI < 0.28` and `darknessIntent < 0.5` → target `p50_DI = 0.33`, `maxExpBoost = +1.2 EV`, `maxShadows = +0.40`.
     - **Tier 2 (Dark / Low-Key):** `0.10 <= p50_DI < 0.18` or (`p50_DI < 0.28` and `darknessIntent >= 0.5`) → target `p50_DI = max(p50_DI, 0.22)`, `maxExpBoost = +0.6 EV`, `maxShadows = +0.25`.
     - **Tier 3 (Intentional Night):** `p50_DI < 0.10` or `darknessIntent >= 0.75` → target `p50_DI = p50_DI` (preserve darkness), `maxExpBoost = +0.25 EV`, `maxShadows = +0.15`.
   - **Noise gating:** `noiseGate = clamp(1.0 - (sigma_shadows - 0.008) / 0.025, 0.15, 1.0)`. Multiply positive exposure boost and shadow lift by `noiseGate`.
   - **Headroom constraint:** Reduce the proposed correction toward identity using Appendix G.6 if output clipping increases by more than `0.002`. Do not cap scene-relative values using an output-space percentile threshold.
   - **Contrast:** Target `p90_DI - p10_DI = 0.55`; `contrast = clamp(1.0 + 0.5 * (0.55 / max(p90_DI - p10_DI, 0.15) - 1.0), 0.85, 1.25)`.
3. **Reference matching (Oklab Monge-Kantorovich):**
   - Compute source and reference Oklab means `μ_s, μ_r` and 3×3 covariances `Σ_s, Σ_r` on proxies. Regularize `Σ' = Σ + 1e-4 * I`.
   - Compute `A = Σ_s'^{-1/2} (Σ_s'^{1/2} Σ_r' Σ_s'^{1/2})^{1/2} Σ_s'^{-1/2}` via symmetric 3×3 Jacobi eigendecomposition.
   - Target Oklab mapping: `x' = A * (x - μ_s) + μ_r`.
   - Project into `(exposure, contrast, temperature, tint, saturation)` by minimizing MSE `mean(||Oklab(PrimaryGrade(p)) - x'(p)||^2)` over 512 stratified proxy samples using Appendix G.6 (20 sweeps, fixed steps and ties); record `residualRMSE = sqrt(MSE)`.

#### E.2 Strategy 2 — Bounded Iterative Refinement

- **Optimizer:** Deterministic bounded coordinate descent with exactly two ±step probes per coordinate, as specified in Appendix G.6. Golden-section search is not used.
  - **Fixed 10-parameter order:** `[exposure, contrast, temperature, tint, highlights, shadows, liftMaster, gammaMaster, saturation, vibrance]`.
  - **Initial steps:** `[0.25, 0.08, 0.10, 0.08, 0.12, 0.12, 0.03, 0.04, 0.10, 0.10]`.
  - **Hyperparameters:** `stepShrink = 0.5`, `minStepScale = 0.05`, `convergenceDeltaL = 1e-4`, `defaultBudget = 80` evaluations (minimum 3 full sweeps).
- **Confidence-scaled trust region:** Let `c_exp = priors.exposureEvidenceConfidence * (1.0 - priors.darknessIntent)`, `c_wb = conf_wb * priors.illuminantEvidenceConfidence`. Missing evidence sets the respective evidence confidence to `0`, not `1`. For each parameter `p` with base radius `r_p` (`exposure: 1.0, contrast: 0.25, temperature: 0.35, tint: 0.25, shadows: 0.35, highlights: 0.35, liftMaster: 0.08, gammaMaster: 0.12, saturation: 0.30, vibrance: 0.30`), clamp `|p - p_baseline| <= r_p * c_group`. `c_group = c_exp` for the tonal group `{exposure, contrast, shadows, highlights, liftMaster, gammaMaster}`; `c_group = c_wb` for the color group `{temperature, tint, saturation, vibrance, userLUTIntensity}`.
- **Baseline anchor with a reference.** When a reference is supplied, the G.6 reference-fitted primaries replace the automatic baseline as `p_baseline` for the trust region, `L_baseline`, smoothing reprojection, and the Step-7 fallback, and the weights of `L_exposure` and `L_neutral` are `0` (the reference replaces automatic balance targets). The confidences `c_exp`/`c_wb` and intent limits are unchanged.
- **Measurement domains for the loss terms.** Unless stated otherwise, each term is computed on the keyframe proxy after the candidate primaries, user look, and residual LUT (when present) and **before output rendering**: `p50_DI_graded` is the G.5 proxy order statistic of `Y_DI` of the graded linear DWG; `a_mean`, `b_mean` are means of scene Oklab (A.5) over the fixed midtone mask. `L_skin` uses display Oklab after the configured output transform (G.5). `L_clip` and `L_noise` use the G.5 weighted RGB samples through the full pipeline including output rendering. `L_ref` is computed on the 512 G.6 reference-fitting samples: `x_target` is the E.1 Monge–Kantorovich map applied to each sample's **source** (identity-primary) scene Oklab value, and the graded value is the same sample after the candidate pipeline, in scene Oklab before output rendering.
- **Loss function `L = sum_k (w_k * L_k)`** (all `L_k` dimensionless, normalized to `~O(1)` across SDR/HDR):
  1. `L_exposure = c_exp * ((p50_DI_graded - target_DI) / 0.25)^2`, `w = 1.0`.
  2. `L_neutral = c_wb * (a_mean^2 + b_mean^2) / (0.04^2)`, `w = 1.0` (over midtone pixels).
  3. `L_skin = skinMaskConfidence * (hueErr^2 / (17°)^2 + chromaErr^2 / (0.06^2))`, `w = 1.2` (0 if mask disabled).
  4. `L_clip = max(0, clipFrac_graded - clipFrac_src - 0.002) / 0.01`, `w = 3.0` (weighted RGB-sample estimate during optimization; exact pixel count during final validation, per Appendix G.5).
  5. `L_noise = max(0, gain_shadow_DI - noiseGainCap)^2`, `w = 2.5` (where `noiseGainCap = clamp(0.035 / max(sigma_shadows, 0.002), 1.1, 4.0)`).
  6. `L_ref = mean(||Oklab(graded) - x_target||^2) / (0.05^2)`, `w = 2.0` (0 when no reference).
  7. `L_temporal = mean_j(((p_j - p_prev_j) / r_j)^2) / max(dt, 0.5)`, `w = 0.5` (within-shot only).
  8. `L_baseline = (1.5 - min(c_exp, c_wb)) * mean_j(((p_j - p_base_j) / r_j)^2)`, `w = 1.0`.
- **Intent-preservation metric limits** (measured per keyframe against identity primaries under the same output transform, per Appendix G.5). Use `conf = c_exp` for the DI-luminance limit and `conf = c_wb` for the chroma-offset limit. A neutral image with no WB correction needed must not inadvertently disable a well-supported exposure correction:

| Confidence Tier | Condition | Max `\|Δ mean DI luma\|` | Max `Δ Oklab chroma offset` |
|---|---|---|---|
| **Low** | `conf < 0.35` | `0.06` | `0.015` |
| **Medium** | `0.35 <= conf < 0.70` | `0.14` | `0.035` |
| **High** | `conf >= 0.70` | `0.28` | `0.070` |

#### E.3 Strategy 3 — Semantic Advisor Contract

- **Contact sheet:** `4 × 2` grid (up to 8 representative keyframes), each tile `320 × 180` tone-mapped to SDR sRGB (`1280 × 360` total), JPEG quality `0.80`.
- **Request JSON:** `{ "schemaVersion": 1, "requestKind": "initial|critique", "shotId": Int, "telemetry": { "p10DI": Float, "p50DI": Float, "p90DI": Float, "castOklab": [Float, Float], "shadowNoise": Float, "clipFraction": Float, "visionPriors": <SceneSemanticPriors> }, "baselineGrade": <GradeParameters>, "contactSheetJPEG": "<base64|null>" }`.
- **Response JSON:** `{ "schemaVersion": 1, "sceneType": String, "darknessIntent": Float (0..1), "coloredLightIntent": Float (0..1), "highKeyIntent": Float (0..1), "exposureEvidenceConfidence": Float (0..1), "illuminantEvidenceConfidence": Float (0..1), "confidence": Float (0..1), "suggestedDeltas": { "exposure": Float?, "temperature": Float?, "tint": Float?, "contrast": Float?, "shadows": Float?, "highlights": Float?, "saturation": Float? }, "rationale": String }`.
- **Request scheduling and imagery:** Send one initial request per shot, sequentially in ascending shot order; the `10.0s` timeout applies to each request. The shot's contact sheet holds up to 8 of its keyframes: if it has more than 8, use indices `floor(i*(n-1)/7)` for `i=0...7`. Tiles are filled row-major in time order; each frame is rendered from its full-resolution re-decode with the shot's preliminary baseline grade through the internal advisor-image renderer defined in H.3 (Rec.709 linear primaries, 100/100 filmic followed by sRGB encoding), then fit inside its tile preserving aspect ratio (centered, black padding); unused tiles are black. Encode with ImageIO JPEG at quality `0.80`, no metadata.
- **Validation & application:** Default timeout `10.0s`, `0` retries. Any network/timeout/JSON/range failure falls back deterministically to `nil` (offline). Validated five prior fields blend into `SceneSemanticPriors` by `advisor.confidence` before the final baseline; `suggestedDeltas` are clamped to `0.5 * r_p * c_group` (half of the confidence-scaled E.2 trust radius, so zero when confidence is zero), applied identically to every keyframe of the shot, and shift Strategy 2's starting point (not the baseline anchor).
- **Critique loop (optional, max 1 pass per shot):** Triggered for a shot only if enabled and the mean over its keyframes of final post-refinement `L` exceeds `0.5`; sends a 2-tile JPEG (`640 × 180`) of the shot's middle keyframe (index `floor((n-1)/2)`), left tile identity primaries and right tile the graded result, both rendered as in the contact sheet, receives bounded delta adjustments, and reruns Strategy 2 + smoothing + residual LUT synthesis + validation.

#### E.4 Strategy 4 — Sliced Optimal Transport Residual LUT

- **PRNG:** Deterministic `SplitMix64` initialized with fixed seed `0x5A17_C010_7E57_0001`.
- **Parameters:** Select `N = 4096` deterministic stratified pixels (repeat indices for smaller images) from source (post-primary-grade) and reference proxies in Oklab; `numIterations = 20`, `projectionsPerIter = 64` (uniformly sampled unit vectors on `S^2` via Box-Muller), `stepSize = 0.25`.
- **Lattice fitting & regularization:** Use Gaussian RBF displacement interpolation (`sigma = 0.04`) and the exact lattice/domain rules in Appendix G.7; nearest-neighbor interpolation is not an alternative. Keep boundary nodes identity; smooth displacement with 3 Jacobi passes of the 6-neighbor Laplacian at `lambda = 0.15`. Validate the resulting look and remove it on regression. A DI-domain clamp is not a display-gamut check.

#### E.5 Hybrid Temporal Smoothing and Step-7 Fallback

- **Within-shot smoothing:** Runs in every `StrategySelection` (`.analytical`, `.refined`, `.hybrid`). It smooths only the optimization-subset fields (the ten E.2 coordinates, plus `userLUTIntensity` when the eleventh coordinate is enabled); every other `GradeParameters` field is copied unchanged from the keyframe. Gaussian-weighted moving average over keyframes in the same shot with `|Δt| <= 3*sigma_t` (inclusive), with `sigma_t = 1.5s`; normalize retained weights at endpoints. Read all unsmoothed values before writing any results (Jacobi, not in-place). Project each smoothed parameter back into that keyframe’s bounds/trust region. Never average across a shot boundary or a baked transition.
- **Related-shot matching:** Triggered only when caller supplies explicit `shotGroups: [[Int]]` in configuration; runs the bounded group-target solve in Appendix G.6 before LUT synthesis (Step 6), never after primaries have been frozen.
- **Step-7 validation thresholds (per keyframe):**
  - `clipFrac_graded > clipFrac_src + 0.01` OR
  - `gain_shadow_DI > noiseGainCap * 1.15` OR
  - intent-preservation limit exceeded (per Appendix E.2 table) OR
  - adjacent within-shot keyframe `|Δ exposure| > 0.6 EV/sec`.
  - On violation: follow Appendix G.8: invalidate/remove the entire affected shot’s residual LUT, fall back to the validated smoothed baseline, then identity; revalidate affected neighbors and transitions. Identity is not assumed safe. If it still violates source-relative clipping/noise/intent limits, return `.validationFailed` instead of claiming success. Record every fallback.

---

### Appendix F — Verification Tolerances & Synthetic Fixture Suite

#### F.1 Numeric Tolerance Table

| Test Category | Metric | Tolerance |
|---|---|---|
| Core `Double` reference math vs. spec vectors | Max abs error | `1e-6` |
| CPU (`Double`) vs. GPU (`Float`) full pipeline | Max abs error in `[0, 1]` DI | `1e-3` (`2e-3` for `rgba16Float`) |
| CPU vs. GPU tetrahedral LUT interpolation | Max abs error | `5e-4` |
| 8-bit SDR code conversion / encoded smooth fixture | Pre-encode code error / decoded Y-plane PSNR | `<= 1` code value versus independent quantization vectors / `>= 45 dB` HEVC at G.9 settings; Cb/Cr `>= 40 dB` |
| 10-bit HDR code conversion / encoded smooth fixture | Pre-encode code error / decoded Y-plane PSNR | `<= 1` 10-bit code value versus independent quantization vectors / `>= 48 dB` Main10 at G.9 settings; Cb/Cr `>= 43 dB` |
| Strategy 2 evaluation-order stability (forward vs. reversed order) | Relative loss diff `\|L1 - L2\| / max(L1, 1e-4)` | `<= 0.05` |
| Playback (`MetalVideoCompositor`) vs. Export (`VideoGradeExporter`) | Max abs pixel diff (pre-encode) | `<= 1e-4` (same device, pixel format, configuration, and source surfaces) |

#### F.2 Deterministic Synthetic Fixture Suite & Blocking Gate Thresholds

Generated by a Swift test utility in `Tests/AutoColorTestSupport/` using `SplitMix64(seed: 0x0000_0000_2026_AC01)`:

1. **Exposure/WB Corruption Fixture (`320 × 180`, 24 fps, 60 frames):** The exact G.10 synthetic 24-patch chart + grey ramp in three variants: `-2.0 EV`, `+1.5 EV`, and a `10000 K` source white (A.4 `temperature = +1.0`). Run with `.refined`.
   - **[blocking] Gate (exposure variants):** graded proxy `p50_DI` (G.5 order statistic, working DI before output rendering) is within `±0.026` DI (≈ ±0.35 EV) of the E.1 tier target selected from the corrupted image (expected: `-2.0 EV` → Tier 1, target `0.33`; `+1.5 EV` → Tier 0, target `0.38`). Ground-truth recovery is not gated because tier targets are absolute, not source-relative.
   - **[blocking] Gate (WB variant):** the G.10 normalized neutral chroma metric of the graded result is `<= 0.5 ×` that of the corrupted input.
2. **Low-Light Noisy Fixture (`320 × 180`, 24 fps, 48 frames):** Mean DI `0.14` with additive DI-domain Gaussian noise `sigma = 0.025`, as specified in G.10.
   - **[blocking] Gate:** Shadow noise amplification `<= 2.0x` (measured on full-res Laplacian MAD) and `Δ mean DI <= 0.14`.
3. **Intentional Colored-Light / Night Fixture (`320 × 180`, 24 fps, 48 frames):** Stage blue/magenta wash (`C = 0.14`) and night scene (`mean DI = 0.08`, `darknessIntent = 0.85`).
   - **[blocking] Gate:** Both fixtures stay within Appendix E.2 Low-confidence intent-preservation limits (`|Δ mean DI| <= 0.06`, `Δ chroma <= 0.015`).
4. **HDR Specular Fixture (`320 × 180`, 24 fps, 48 frames, Rec.2020 PQ):** Midtones at `100 nits` + specular highlights at `950 nits`.
   - **[blocking] Gate:** Graded output preserves `p99.9` specular luminance within `[800, 1000]` nits and `clipFrac <= 0.002`.
5. **Cut / Transition / Flash Fixture (`320 × 180`, 24 fps, 240 frames):** 4 hard cuts (at frames `40, 100, 165, 210`), 1 2-frame white flash (frames `70–71`), 1 16-frame dissolve (frames `120–135`), 1 gradual `+1.0 EV` ramp (frames `170–205`).
   - **[blocking] Gate:** Hard-cut recall `= 100%` (4/4 within `±1` frame), false-positive hard cuts `= 0` (flash and dissolve must not trigger hard cuts), zero parameter blending across hard-cut frames, exactly one `.dissolve` boundary whose interval contains frames `121–134`, flash frames `70–71` excluded, and exactly one ramp keyframe in shot D at a frame in `[190, 209]` (no ramp keyframe elsewhere).
6. **Reference-Matching Fixture (`320 × 180`, 24 fps, 48 frames):** The exact G.10 primary-plus-residual target reference.
   - **[blocking] Gate:** Post-LUT 1D-sliced Wasserstein distance in Oklab decreases by `>= 40%` vs. ungraded source while meeting clipping and gamut constraints.
7. **Long-Asset Memory Fixture (`1920 × 1080`, 24 fps, 1440 frames / 60s synthetic stream):**
   - **[blocking] Gate:** `phys_footprint` plateau after warm-up (first 10s) grows by `<= 25 MB` over remaining 50s; disk spill activates cleanly when `maxProxyCountInRAM` is exceeded and temp files are removed on deinit.

---

### Appendix G — Normative Execution, Reproducibility, and Completion Contracts

#### G.1 White Balance, HLG, and Configuration Validation

**White-balance locus.** The A.4 mired mapping is authoritative. Polynomial coefficients follow the [Colour reference implementation of Kang 2002](https://colour.readthedocs.io/en/v0.4.7/_modules/colour/temperature/kang2002.html); the D65 anchoring and tint convention below are AutoColorKit-specific. Compute the following in Double (Float for the GPU implementation), with temperatures in kelvin:

```text
x(T) = T <= 4000
  ? -0.2661239e9/T^3 - 0.2343589e6/T^2 + 0.8776956e3/T + 0.179910
  : -3.0258469e9/T^3 + 2.1070379e6/T^2 + 0.2226347e3/T + 0.240390
# The only supported temperature interval is [4000,10000].
y(T) = T <= 4000
  ? -0.9549476*x^3 - 1.37418593*x^2 + 2.09137015*x - 0.16748867
  :  3.0817580*x^3 - 5.87338670*x^2 + 3.75112997*x - 0.37001483
uv(x,y) = (4*x,6*y)/(-2*x+12*y+3)
q(T) = uv(x(T),y(T))
a(T) = uv(D65) + q(T) - q(6504)
d = q(min(T+1,10001)) - q(max(T-1,3999))
# Evaluate the same polynomial branches for the derivative's two guard samples.
n = normalize((-d.v,d.u)); if n.v < 0 then n = -n
(u,v) = a(T) + tint*0.03*n
x_s = 3*u/(2*u-8*v+4); y_s = 2*v/(2*u-8*v+4)
XYZ_s = (x_s/y_s,1,(1-x_s-y_s)/y_s)
```

At `(temperature,tint)=(0,0)`, return the exact identity CAT, avoiding roundoff from approximate white coordinates. Positive tint moves toward positive v before adaptation; specify UI wording as this mathematical direction, not an assumed green/magenta equivalence. Test zero, both temperature endpoints, both tint endpoints, and mixed endpoints. Inverse Bradford is the mathematical inverse of the supplied matrix, computed once in Double; do not substitute unrelated published rounded constants.

**HLG.** `resolvedHLGGamma(peakNits, override)` returns the override when present; otherwise `clamp(1.2 + 0.42*log10(peakNits/1000),1,1.5)`. Input and output peaks resolve independently. The inverse and forward OOTFs use the same resolved value. Baseline v1 assumes the reference viewing environment represented by this equation; no separate surround controls are exposed.

**Validation before processing.** Reject non-finite numbers, invalid matrix lengths, nonpositive input reference white, output peak below reference white, HDR peak above 10000 nits, SDR peak/reference-white mismatch, unsupported profile combinations, invalid domains, and negative/non-finite media times. HDR outputs require Rec.2020 PQ/HLG; SDR outputs are Rec.709 power24/BT.1886 or Display P3 sRGB. DWG/DI, ACEScg linear, and camera encodings are supported working/input/LUT profiles, not encoded-video delivery profiles. `inverseRenderingMode` has only `.directDisplayLinear` in v1. `.clamped()` is an explicit convenience for finite grade values; deserialization and export do not silently repair invalid configurations. Matrix coefficients must be finite; optimization never changes the user matrix.

#### G.2 Public Value Models, Options, and Serialization

These field lists are normative Swift declarations in compact notation: all value models are `public struct`, `Sendable`, `Codable`, and `Hashable`, unless specified otherwise. Use stored properties with the stated types, public memberwise initializers, and defaults only where listed. Enums without associated values are `String`-backed with case names as wire values. Core owns the value types in this subsection, including advisor request/response/capability values. `AnalyzedScene`, `ProxyStore`, and `AnalysisRecordStore` belong to Analysis; the advisor protocol and REST adapter belong to Strategies. No Core signature may refer to an Analysis type.

| Type | Required fields / cases |
|---|---|
| `AnalysisMode` | `.accurate`, `.fastStrided` |
| `StrategySelection` | `.analytical`, `.refined`, `.hybrid` |
| `StrategyConfiguration` | `evaluationBudget: Int = 80` (minimum `1+6*activeCoordinateCount`), `enableVision: Bool = true`, `enableAdvisorCritique: Bool = false`, `shotGroups: [[Int]] = []`, `priorOverrides: [Int: SceneSemanticPriors] = [:]`, `optimizeUserLUTIntensity: Bool = false` (optional eleventh coordinate per Strategy 2), `enableResidualLUT: Bool = true` (a residual LUT is synthesized for every shot if and only if a reference is supplied and this is `true`), `deviceBudget: DeviceBudget? = nil` |
| `SceneSemanticPriors` | `darknessIntent: Float = 0`, `coloredLightIntent: Float = 0`, `highKeyIntent: Float = 0`, `exposureEvidenceConfidence: Float = 0`, `illuminantEvidenceConfidence: Float = 0`; all in `[0,1]` |
| `ShotRange` | `id: Int`, `startSeconds: Double`, `endSeconds: Double` (half-open); IDs sequential from zero |
| `ShotBoundary` | `kind: BoundaryKind`, `startSeconds: Double`, `endSeconds: Double`, `outgoingShotID: Int`, `incomingShotID: Int`; `.hardCut` has equal start/end; `.dissolve` has positive duration |
| `BoundaryKind` | `.hardCut`, `.dissolve` |
| `FrameRenderState` | `parameters: GradeParameters`, `leftResidualLUT: UUID?`, `rightResidualLUT: UUID?`, `residualMix: Float`, `shotID: Int` |
| `MediaTimestamp` | `value: Int64`, `timescale: Int32` (positive); preserve decoder PTS exactly here, derive seconds only for evaluation |
| `PercentileSummary` | `minimum: Double`, `maximum: Double`, `values: [Double]` in the ten-percentile order listed in D.3; arrays have exactly ten entries |
| `RGBSample` | `linearDWG: SIMD3<Float>`, `weight: Double`, `pixelIndex: Int` |
| `NoiseProfile` | `sigmaDI: SIMD3<Float>`, `sampleCount: SIMD3<Int>` in shadow/midtone/highlight order |
| `KeyframeStatistics` | `shotID: Int`, `timestamp: MediaTimestamp`, `channelDI: [PercentileSummary]` (R,G,B,Y), `meanDI: Double`, `oklabMean: SIMD3<Double>`, `oklabCovariance: [Double]` (9 row-major), `noise: NoiseProfile`, `rgbSamples: [RGBSample]`, `identityClipFraction: Double`, `priors: SceneSemanticPriors`, `skinMaskConfidence: Float`, `skinMask: [UInt8]` (256×144 row-major 0/1; all zero when disabled), `headroomLog2: [PercentileSummary]` (R,G,B,Y, D.3 log2-headroom histograms), `proxyLumaDI: PercentileSummary` (G.5 proxy order statistics of `Y_DI`; `values` in the D.3 ten-percentile order), `proxyPixelCount: Int`, `eligibleMidtonePixelCount: Int` (proxy), `chromaVariance: Double` (proxy, G.5), `shadesOfGray: SIMD3<Double>` (E.1 `e` after normalization; `(1,1,1)` when fewer than 16 eligible pixels) |
| `ProxyReference` | `index: Int`, `timestamp: MediaTimestamp`, `shotID: Int`; store-relative, not an absolute serialized file path |
| `Diagnostic` | `code: String` (one of the registry codes below; no others), `severity: DiagnosticSeverity`, `shotID: Int?`, `timeSeconds: Double?`, `message: String` |
| `DiagnosticSeverity` | `.info`, `.warning`, `.error` |
| `AnalysisDiagnostics` | `events: [Diagnostic]`, `effectiveConfiguration: ColorPipelineConfiguration`, `mode: AnalysisMode`, `sourceSHA256: String`, `visionRevision: Int?`, `advisorResponses: [AdvisorResponse]`, `evaluationsByShot: [Int: Int]` |
| `ExportDiagnostics` | `events: [Diagnostic]`, `frameCount: Int`, `maxCLL: Int?`, `maxFALL: Int?`, `timelineSHA256: String`, `effectiveConfiguration: ColorPipelineConfiguration` |
| `LUTAssetReference` | `id: UUID`, `relativePath: String`, `sha256: String`, `descriptor: LUTDescriptor` |

**Diagnostic code registry (exhaustive; `severity` fixed per code).**

| Code | Severity | Emitted when |
|---|---|---|
| `sdrFallbackUsed` | warning | C.5 8-bit SDR fallback applied |
| `inputProfileOverridden` | info | caller profile override differs from detected metadata |
| `chromaSitingOverride` | warning | explicit `inputChromaSiting` conflicts with attachments |
| `dolbyVisionBaseLayerUsed` | info | C.5 Dolby Vision 8.4 base layer |
| `fastStridedMode` | warning | `.fastStrided` analysis (D.1) |
| `noUsableAnalysisFrames` | warning | G.3 no eligible frame in asset/shot |
| `emptyStatistic` | info | G.10 empty mean/quantile disabled a term |
| `missingNoiseEvidence` | info | G.5 empty noise band |
| `wbSolveFailed` | warning | G.6 singular/non-finite WB solve |
| `unknownVisionLabel` | info | D.4 identifier missing from host taxonomy |
| `skinMaskDisabled` | info | D.4 step 5 disabled skin loss |
| `advisorUnavailable` | warning | advisor threw, timed out, or was unavailable |
| `advisorInvalidResponse` | warning | advisor response failed schema/range validation |
| `residualDomainFailure` | warning | G.7 more than 1% of nodes clamped |
| `residualOutOfDomainBypass` | info | G.7 finite inputs bypassed the residual (message carries the count) |
| `lutClampedOutOfDomain` | warning | user LUT `.clampWithDiagnostic` clamped inputs (message carries the count) |
| `residualLUTRemoved` | warning | G.8 fallback removed a shot residual |
| `fallbackToBaseline` | warning | G.8 keyframe fell back to smoothed baseline |
| `fallbackToIdentity` | warning | G.8 keyframe or shot fell back to identity |
| `validationCoverage` | info | G.8 coverage statement (sampled keyframes/transitions) |
| `maxCLLPolicy` | info | C.3 chosen MaxCLL policy |
| `encoderSettings` | info | G.9 effective accepted writer settings |
| `unavailableHardwarePath` | warning | a codec/format/device path was skipped as unavailable |

The `GradeTimeline.shots` ranges exclude dissolve intervals. Add `inputChromaSiting: ChromaSiting? = nil` to `ColorPipelineConfiguration`. A user LUT configuration is a `LUTAssetReference`, including its descriptor, hash, and resolvable table asset. All LUT paths resolve relative to the caller-supplied `lutAssetRoot: URL` on the pipeline actor's initializer (`init(lutAssetRoot: URL)`); URLs are not embedded in portable configuration. Reject absolute paths or `..` segments in references and verify hashes before use. `exportLUT` writes relative paths valid from the manifest directory. Shader and image caches are instance-owned, bounded, and outside serialized value types.

**Frame sources (test seam).** Render declares `package protocol VideoFrameSource: Sendable` with: `var declaredProfile: ColorSpaceProfile? { get }` (metadata-derived or synthetic; `nil` defers to C.5 detection), `var chromaSiting: ChromaSiting? { get }`, `func makeSequentialReader() async throws -> any VideoFrameReader` (a fresh reader yields every frame in PTS order from the first), `func frame(at pts: MediaTimestamp) async throws -> SourceFrame` (exact PTS match, else `.invalidConfiguration`), and `func contentSHA256() async throws -> String`. `package protocol VideoFrameReader: AnyObject` has `func next() async throws -> SourceFrame?`. `SourceFrame` is `package struct: @unchecked Sendable` with `pixelBuffer: CVPixelBuffer`, `pts: MediaTimestamp`, `duration: MediaTimestamp`. Implementations: `AVAssetFrameSource` (Render; wraps `AVAssetReader`; `contentSHA256` hashes the file bytes streamed in 1 MiB chunks) and `SyntheticFrameSource` (AutoColorTestSupport; `contentSHA256` hashes, per frame in order, `pts.value` as little-endian Int64, `pts.timescale` as little-endian Int32, then the RGBA Float16 pixels row-major without row padding, little-endian). `sourceSHA256` and `referenceSHA256` everywhere mean `contentSHA256()` of the respective source.

`AnalyzedScene` is an Analysis-owned `public struct: Sendable` describing the entire analyzed asset: `assetURL: URL?` (`nil` for synthetic sources), `sourceSHA256: String`, `shots: [ShotRange]`, `boundaries: [ShotBoundary]`, `recordStore: AnalysisRecordStore`, `proxyStore: ProxyStore`, `inputProfile: ColorSpaceProfile`. It is not Codable/Hashable. Solvers process shots in ascending media time, never treating a multi-shot asset as one shot.

`ProxyStore` is an actor owning disk files and live proxy memory; it exposes `load(_ reference: ProxyReference) async throws -> [Float16]`, `store(pixels: [Float16], timestamp: MediaTimestamp, shotID: Int) async throws -> ProxyReference`, and `close() async throws`. Arrays are interleaved RGBA row-major. `AnalysisRecordStore` is an Analysis actor with `statistics(shotID: Int, page: Int) async throws -> [KeyframeStatistics]`, `proxies(shotID: Int, page: Int) async throws -> [ProxyReference]`, and `close() async throws`. Pages contain up to 64 records, ordered by PTS; an out-of-range nonnegative page returns `[]`. Internal append methods serialize records in shot/time order to JSON Lines with an on-disk fixed-width offset index (little-endian UInt64 byte offsets). Retain at most two pages in memory, evict least-recently-used with lower page number breaking ties. Proxy payload spill is D.2's separate binary file. Statistics/sample records are disk-backed from the first append. Close is idempotent and deletes owned temp files; operations on closed stores throw `.invalidConfiguration`.

Shot/boundary arrays and the editable `GradeTimeline` are explicitly O(shot/keyframe count) compact metadata, accounted separately from bounded frame/proxy/statistics memory. V1 supports up to 100000 shots and 1000000 keyframes; reject larger projects with `.memoryBudgetExceeded`, never silently truncate. No claim of constant total RAM across unbounded shot count is made. The facade retains stores while solving; callers retaining analysis explicitly close both stores when finished, with deinit cleanup as a fallback. The renderer does not depend on these Analysis actors; it receives the frozen Core timeline and LUT assets.

**Advisor transport.** `ColorAdvisorProvider: Sendable` has `var capabilities: AdvisorCapabilities { get }` and `func advise(_ request: AdvisorRequest) async throws -> AdvisorResponse`. `AdvisorCapabilities` contains `supportsImages: Bool`; availability errors are ordinary throws. Request/response fields are exactly E.3, with `telemetry` a concrete `AdvisorTelemetry` containing the seven enumerated telemetry fields, `visionPriors: SceneSemanticPriors`, while `baselineGrade: GradeParameters` is a sibling request field, not nested telemetry; `contactSheetJPEG: String?` contains base64. `suggestedDeltas` is `AdvisorDeltas`, containing only the seven optional Float fields in E.3. `RESTColorAdvisor` posts that JSON schema directly to a caller-supplied HTTPS endpoint with caller-supplied headers; it is not an adapter to an unspecified vendor chat schema. No credentials enter serialization/logs. Cap responses at 64 KiB and rationale at 2048 Unicode scalars. Reject unknown response fields, non-finite values, and wrong versions. Critique uses the same schema with `requestKind: String` (`"initial"` or `"critique"`) and before/after imagery. Cancellation propagates; it is not treated as an unavailable advisor.

**Canonical JSON.** Use explicit coding keys; no synthesized associated-value enum representation. SIMD vectors encode as numeric arrays, matrices as nine row-major numbers, UUIDs as lowercase strings, optionals as `null`, integer-key maps as objects with decimal-string keys, and `UUID`-key maps (e.g. `residualLUTs`) as objects keyed by the lowercase UUID string. Never rely on Swift's default `Dictionary` encoding, which encodes non-`String`/`Int` keys as a flat key/value array. Always write all fields and sorted object keys, UTF-8, no insignificant whitespace, no NaN/Inf, and no escaped `/`. Normalize negative zero to zero.
- **Writer.** Implement `CanonicalJSONEncoder` in Core as a custom `Encoder` that builds a typed tree (`null`, `bool`, `int(Int64)`, `float(Float)`, `double(Double)`, `string`, `array`, `object`) and serializes it. Do not use `JSONEncoder` for canonical bytes; decoding may use `JSONDecoder` plus an unknown-key check.
- **Keys.** Sort object keys by their UTF-8 byte sequence (so `"10"` precedes `"2"`).
- **Strings.** Escape `"` as `\"`, `\` as `\\`, U+0008/0009/000A/000C/000D as `\b \t \n \f \r`, other code points below U+0020 as `\u00xx` with lowercase hex; write all other characters as raw UTF-8.
- **Numbers.** Integers are plain decimal. A `Float` or `Double` is formatted from Swift's own `description` of the value **in its declared type** (`Float.description` for `Float` fields, `Double.description` for `Double` fields; this is Swift's shortest round-trip algorithm, not Foundation), then normalized: `"-0.0"` → `"0"`; a trailing `".0"` with no exponent is removed (`"1.0"` → `"1"`); in an exponent, remove `+` and leading zeros (`"1e-05"` → `"1e-5"`, `"1e+16"` → `"1e16"`). Examples: `Float(0.1)` → `0.1`, `Float(1)` → `1`, `Double(1e-5)` → `1e-5`, `Float(0.33604327)` → `0.33604327`. A versioned top-level timeline/config/manifest object has `schemaVersion: 1`; reject unsupported versions including 0 and unknown fields. Collections with semantic ordering retain it. Validate sorted unique keyframe times within each shot, valid shot/LUT references, hash lengths, and complete nonoverlapping media coverage before rendering.

**Contract completion gate.** Apply the public-surface rules in H.5; a name in the module inventory alone does not declare a public API. Phase 1 must include compilable public declarations and checked-in canonical JSON for identity, a two-shot timeline, a baked dissolve, and a LUT manifest, with expected bytes. No unresolved field placeholders may remain in implementation documentation. Use the field lists above to generate those declarations; any type needed by a public signature must be declared before implementing its module. Internal helper names/layouts are free; observable defaults and behavior are not.

#### G.3 Timeline Evaluation and LUT Ownership

- Media time is relative to the video track's first PTS. Preserve its original PTS/duration mapping for export and audio synchronization. Track duration ends at final PTS plus final sample duration. Repeated/regressing video PTS are unsupported and rejected. Preserve sample durations and orientation metadata; analysis applies the orientation for Vision only, and rendering must not rotate pixels and also copy the same rotation.
- Shot ranges plus transition intervals cover `[0,duration)` exactly. Empty assets are errors. Each nonempty shot has at least one keyframe. Within a shot, hold the first grade before its keyframe and the last grade after its keyframe; interpolate linearly between adjacent keyframes in the units of A.4. Never use a keyframe from another shot as an interpolation endpoint. A hard-cut timestamp selects the incoming shot. At exactly duration return the last state; times outside `[0,duration]` throw.
- During a baked dissolve `[start,end)`, blend the outgoing shot's last parameters and incoming shot's first parameters at `u=(time-start)/(end-start)`. The mixed source frames are excluded from analysis. After applying the blended primaries, evaluate each shot's residual LUT on that same DI input, treating a missing LUT as identity, and blend those two DI outputs by `u`. Then apply the single ODT. The user look is applied before residual LUTs. `renderState` supplies the two LUT IDs and mix; `evaluate` is only a convenience for inspecting primaries and must not be used alone by renderers.
- Fit one residual LUT per shot from equal-weight aggregates of all its post-primary keyframe proxies, using the actual per-keyframe primaries. It is constant within that shot. `residualGradeFingerprints[shotID]` is the SHA-256 of the canonical JSON bytes of exactly this object: `{ "schemaVersion": 1, "sourceSHA256": String, "shotID": Int, "keyframes": [GradeKeyframe of that shot, time order], "inputProfile": ColorSpaceProfile, "inputNormalization": InputNormalization, "userLookLUT": LUTAssetReference|null, "referenceSHA256": String, "referenceInterpretation": ReferenceInterpretation, "synthesis": { "lutSize": Int, "seed": "5a17c0107e570001", "samples": 4096, "iterations": 20, "projections": 64, "stepSize": 0.25, "rbfSigma": 0.04, "smoothingLambda": 0.15, "smoothingPasses": 3 } }` (the whole user LUT descriptor and asset hash are included; per-keyframe intensity is already inside the keyframes). Persist the inputs needed to rebuild this object using H.2. Any mismatch is stale. The reference URL in v1 must identify a single-shot video; use its midpoint proxy; reject multi-shot references instead of silently choosing one.
- Flash frames retain the interpolated surrounding-shot grade. If an asset has no eligible non-event frame, use identity and emit `noUsableAnalysisFrames`.
- `exportLUT(at:nil)` succeeds only if every primary parameter and residual LUT identity are constant throughout the asset; otherwise require a timestamp. A selected baked-transition snapshot can bake its parameter/LUT mixture. A changing timeline cannot be represented by one cube without selecting a time.

#### G.4 Buffered Event Detection and Sampling

The D.1 histogram distance is a detection heuristic, not a guarantee for arbitrary edits. Histograms cannot distinguish all spatial rearrangements or a bright insert from a flash. Document these limitations. Conformance guarantees apply to the exact F.2/G.10 fixtures.

1. Build each 64×36 feature by area-averaging linear DWG over the source rectangle, then DI-encoding each RGB channel and clamping only the detector copy to `[0,1]`. Histogram bin is `min(31,floor(v*32))`; normalize each channel by 2304. `μ` is the mean of DI-encoded linear luminance, not weighted DI RGB.
2. Before each new candidate, compute `T_cut` from up to 15 committed non-event distances, population standard deviation; with fewer than 4 distances use `T_cut=0.45`. Freeze this threshold while an event candidate is unresolved. Do not add pending/event distances to the background window.
3. Keep feature records for at most 64 pending frames; image samples are not retained for this lookahead. Priority outside a confirmed dissolve is flash, hard cut, dissolve, ramp. A confirmed dissolve uses step 4’s continuation rule before testing for a new cut. A `d>=T_cut` starts a cut candidate and waits for at most three following frames. If brightness rose by at least 0.20 DI and a return-distance match occurs, mark `[candidate,return)` flash and suppress both flash edges. Otherwise commit a hard cut at the candidate PTS, including at end-of-stream. Process buffered following records again against the new shot, without duplicating events.
4. A sequence of `0.08<=d<T_cut` starts a dissolve candidate at the preceding frame. Freeze `T_cut` for this run. Confirm the candidate as soon as it has six consecutive qualifying distances and end-to-start histogram distance is at least `0.40`. Before confirmation, a distance outside `[0.08,T_cut)` ends the candidate: commit its pending records as ordinary frames, then process the terminating distance afresh under step 3. After confirmation, continue the dissolve while `0.08<=d<1.25`, even when `d>=T_cut`; these continuation frames do not start cut/flash candidates or update the background window. On the first distance outside `[0.08,1.25)`, finalize the transition with end equal to the last accepted frame PTS, then process the terminating distance afresh (it can start a hard cut). At 60 accepted distances, finalize a confirmed run; an unconfirmed run becomes ordinary frames. Start any next candidate on the next distance. At EOF finalize a confirmed run, otherwise commit ordinary records. The transition starts at the frame preceding its first qualifying distance. This hysteresis deliberately tolerates accelerating histogram changes late in a dissolve; a genuine cut with distance below `1.25` inside a confirmed run can be absorbed, a documented limitation rather than a general cut-recall guarantee.
5. After events are committed, detect exposure ramps only in ordinary shot frames. Compare `μ` with the last selected ramp keyframe (initially shot start); after at least 15 decoded frames, a difference of at least 0.06 DI (D.1) inserts a ramp keyframe and resets that anchor. No ramp keyframe lies within a flash/transition. No brightness derivative alone overrides a hard cut.
6. Finalize sample timestamps from detected ranges, then re-decode selected frames for richer analysis; do not need all frames in memory. Remove `min(2, floor(shotFrameCount/4))` frames at each shot edge; flash frames are also ineligible. Let `t0` be the PTS of the first eligible frame and `tEnd` the PTS plus duration of the last eligible frame. For `k = 0, 1, ...` while `t0 + 2k < tEnd`, interval `k` is `[t0+2k, min(t0+2k+2, tEnd))` and its midpoint is the center of that (possibly shorter, final) interval. From the eligible frames whose PTS lies in the interval, take the one whose PTS is nearest the midpoint, ties earlier; skip intervals with no eligible frame. If this yields `n > 8` ordinary samples, retain indices `floor(i*(n-1)/7)` for `i=0...7`. Any shot with an eligible frame therefore has at least one ordinary sample. Add ramp samples (which are not capped), sort and deduplicate. Flash exclusion precedes this selection; if no ordinary frame exists, use the no-usable-frame identity policy.

#### G.5 Statistics, Confidence, and Objective Measurements

**Scalar definitions.** For any linear DWG pixel, `Y_DI=encodeDI(dot(DWG_Y,rgb))`. All source/grading DI means, medians, and percentiles use this scalar. Scene Oklab uses A.5. Display Oklab uses output-linear RGB converted to XYZ and divided by the output reference white before conversion; do not apply Oklab to encoded RGB. `chromaVariance = mean((a-mean(a))^2+(b-mean(b))^2)` over eligible midtone pixels. Empty eligible sets disable WB/skin terms, set their confidence to zero, and retain identity values; black frames must not divide by zero.

**Proxy order statistics.** For the `N` proxy pixels of a keyframe (`N = 36864`), sort `Y_DI` ascending (ties irrelevant) and define `p_q = sorted[ceil(q*N) - 1]` for `q > 0` and `p_0 = sorted[0]`. `p50` is this order statistic; it is not the two-middle-value average. These values feed all strategy decisions (E.1).

**Histogram quantiles.** DI channel/luminance histograms have 256 equal-width bins on `[-0.25,1.25]`; values outside accumulate in endpoint bins, with exact min/max retained separately. Quantile is the center of the first bin whose cumulative count reaches `ceil(q*N)`; `q=0/1` uses exact min/max. Log-headroom uses `log2(max(Y,2^-16))` and 256 bins on `[-16,16]`, with the same quantile rule. Record overflow counts; optimization uses proxies/RGB samples, not the assumption that overflow equals clipping. The noise histogram in D.3 uses midpoint quantiles, edge-clamped Laplacian/Sobel stencils, and standard unnormalized Sobel kernels divided by 8; threshold the gradient magnitude. Empty noise bands have sigma zero and count zero, disable positive shadow lift, and emit `missingNoiseEvidence`.

**Weighted RGB samples.** Partition every full-resolution keyframe into a fixed 64×64 grid using integer boundaries `floor(i*dimension/64)`. Omit empty cells. In each cell select the center pixel (floor of the midpoint), and the pixel with largest `max(abs(R),abs(G),abs(B))`, ties smallest row-major index. Each gets half the cell area divided by total image area; merge duplicates by adding weights. These at-most-8192 samples preserve RGB relationships and include cell extrema. Their clipping estimate is approximate and explicitly labeled; do not export it as HDR metadata or claim it proves a per-pixel guarantee.

**Clipping.** Instrument the common renderer immediately before irreversible output channel clipping (after shoulder and negative-gamut compression for filmic mode; before transfer-function clipping for bypass). Count a pixel if any channel is below `-1e-6` or above `R_max+1e-6`. Also count transfer/quantization-domain clipping if bypass encoding imposes a tighter limit. Let `clipFrac_src` be this same measurement with identity primaries and no residual/user look; ODT and input interpretation remain identical. `clipFrac_graded` includes every enabled look. Count exact full-resolution pixels for final validation, weighted RGB samples for optimization. A source working-space value above output peak is not counted merely for exceeding that scene-relative value.

**Noise.** Use the term `gain_shadow_DI`, not linear gain. During optimization, at each shadow RGB sample, perturb each component in DI by `±epsilon` with `epsilon=1e-4`, decode to linear, and run the full candidate pipeline. Measure the central-difference gradient of output DI luminance (display-linear output normalized by reference white, converted back to DWG before DI). Predicted gain is the weighted RMS gradient norm divided by the identity-pipeline RMS gradient norm, denominator floor `1e-6`; this assumes uncorrelated equal-variance DI channel noise and is only a proxy. Final validation measures D.3 Laplacian MAD before/after rendering on full-resolution keyframes, using the source's fixed shadow/flat-region masks for both, and divides output sigma by `max(sourceSigma,0.002)`. If no valid shadow pixels exist, disable this term and positive shadow correction. Include LUT derivatives in the estimate and actual LUT output in validation.

**Skin.** For each accepted mask pixel, `hueErr` is signed shortest angular distance outside `[28°,62°]` (zero inside), in degrees; `chromaErr` is signed distance outside `[0.03,0.16]` (zero inside). Average their squared normalized errors over pixels before applying confidence. Multiply skin weight by `(1-coloredLightIntent)*illuminantEvidenceConfidence`; unknown/colored-light scenes are not pushed onto a universal hue. Zero chroma has zero hue loss. `faceContour` is closed by joining its endpoints; do not invent forehead landmarks. Rasterize at pixel centers with even-odd polygon filling and erode by a disk radius `ceil(0.04*faceWidth)` at Vision-sample resolution before area-averaging the mask to proxy size; threshold at 0.5.

**Evidence.** Intent probability and correction evidence are different fields. Missing analysis data starts with evidence confidence zero. A successful ordinary keyframe analysis supplies conservative statistical evidence as follows (pixel counts are on the keyframe proxy): `coverage=eligibleMidtonePixels/pixelCount`; `spread=smoothstep(0.08,0.25,p90_DI-p10_DI)`; `validity=clamp(eligibleMidtonePixels/256,0,1)`; `exposureEvidenceConfidence=0.5*validity*spread`; `illuminantEvidenceConfidence=0.5*validity*smoothstep(0.1,0.5,coverage)`. These are bounded heuristic evidence, not proof of intent; an unknown label does not raise them. Vision labels only increase the three intent probabilities in D.4. Apply caller `priorOverrides` after statistics/Vision (replace all five fields for the specified shot), then blend a valid advisor's five fields by advisor confidence. Evidence confidences of 1 require explicit caller/advisor evidence, never a missing-value default. If analysis is empty/invalid, retain zero confidence and identity tonal/WB controls. No face detection is required for ordinary conservative correction. WB's cast/variance score E.1 is multiplied by illuminant evidence.

Advisor responses contain `exposureEvidenceConfidence: Float`, `illuminantEvidenceConfidence: Float`, and `highKeyIntent: Float`, all in `[0,1]`, in addition to E.3's fields. Apply priors **before** computing the final analytical baseline, then apply suggested deltas only to the refinement start, leaving that baseline anchor fixed. An initial advisory request may carry the preliminary offline baseline. Critique reuses the frozen priors/anchor and applies only bounded deltas before rerunning refinement, smoothing, residual synthesis, and validation.

**Intent validation.** Compare graded and identity renderings under the same output transform: convert output-linear RGB back to DWG relative to reference white and compute mean DI luminance and display Oklab mean `(a,b)` over the source-defined eligible midtone mask. Chroma offset change is Euclidean distance between those two mean `(a,b)` vectors, not change in chroma magnitude alone. Empty midtone masks use all pixels. This operational definition replaces any unspecified dominant-illuminant segmentation. Select the luminance tier using `c_exp` and the chroma tier using `c_wb` independently. Reference matching never bypasses these limits; callers wanting a stronger transformation must supply explicit evidence, not disable validation.

#### G.6 Baseline, Refinement, and Related-Shot Solving

**Baseline without a reference.** Start with identity and apply steps in this order:

1. Resolve priors, tier (3→2→1→0), `c_exp`, and `c_wb`. If fewer than 16 eligible WB pixels or `c_wb=0`, use zero temperature/tint. Otherwise minimize E.1 WB error with five Gauss–Newton iterations starting at `(0,0)`, central-difference Jacobian at `h=1e-4`, normal equations regularized by `1e-6*I`, no line search, clamping each update to A.4 bounds. Scale the final temperature/tint by `0.75*c_wb`, then apply E.1's tighter caps. If a solve is singular/non-finite, use zero WB and diagnose.
2. `target =` the tier target. `rawEV=log2(max(decodeDI(target),1e-6)/max(decodeDI(p50_DI),1e-6))`. Clamp to `[-1.5,maxExpBoost]`, multiply by `c_exp`; multiply positive results by `noiseGate` and negative results by `(1 - highKeyIntent)` (intentional high-key scenes are not darkened toward the tier target). If no valid shadow-noise evidence exists, positive EV is zero. Apply WB/exposure and measure proxy median again. `shadows=clamp((target-currentMedian)/0.12,0,maxShadows)*c_exp*noiseGate`; set to zero when shadow noise evidence is missing. Highlights remain zero. This is a deterministic initial heuristic, not exact target recovery.
3. Compute the E.1 contrast proposal from source percentiles, then `contrast=1+c_exp*(proposal-1)`. All other controls stay identity. Neutral or low-confidence scenes are not automatically contrasted merely because a distribution is narrow.
4. Evaluate these baseline constraints on the weighted RGB samples and proxy (deliberately stricter than Step-7 so an accepted baseline has margin at final validation): `clipFrac_graded <= clipFrac_src + 0.002`; predicted `gain_shadow_DI <= noiseGainCap` (no `1.15` factor); and the E.2 intent-preservation limits. If any is violated, try interpolation from identity to the proposed parameters at strengths `1/2,1/4,...,1/256`, in that order, and accept the first passing candidate. If none passes, use identity. Full-resolution validation still follows later.

**Reference primary fitting.** Use 512 proxy pixels selected by evenly spaced flattened indices `floor((i+0.5)*pixelCount/512)`, in keyframe/time order with equal keyframe weighting; repeat indices if necessary. E.1 covariance is population covariance. For symmetric eigendecomposition use cyclic Jacobi pivots `(0,1),(0,2),(1,2)`, 32 sweeps, skip entries smaller than `1e-12`, clamp eigenvalues to at least `1e-8`, sort ascending with original-index ties. Use the standard symmetric Jacobi rotation `tau=(aqq-app)/(2*apq)`, `t=signNonzero(tau)/(abs(tau)+sqrt(1+tau*tau))`, `c=1/sqrt(1+t*t)`, `s=t*c` (`signNonzero(0)=1`). Fit exposure/contrast/temperature/tint/saturation using the probe algorithm below, order as listed, steps `[0.25,0.08,0.10,0.08,0.10]`, exactly 20 sweeps with early stopping disabled and objective `MSE/0.05²`, shrinking all steps after any sweep with no accepted improvement. Start from the conservative baseline and use its confidence-scaled trust bounds. Non-finite results retain the baseline. Keep reference fitting diagnostics separate from automatic-balance loss.

**Coordinate descent.** All evaluations use the common primary/LUT/ODT code. Define `candidate.loss=+infinity` for any non-finite evaluation. Evaluate the starting point once and count it against the budget. The default ten-coordinate solve has three mandatory full sweeps (60 probes plus the initial evaluation); reject budgets below `1+6*activeCoordinateCount` (61 normally, 67 with look intensity). At each coordinate, form minus/plus candidates from the same current vector, clamp both to the intersection of global and baseline-centered trust bounds, evaluate minus then plus, and count both even if clamping duplicates a candidate. A probe is improving only if its loss is lower than the current loss by more than `1e-4`. If both probes improve, accept the lower-loss probe, choosing minus on an exact tie; if one improves, accept it; if neither improves, retain the current vector. Save the best accepted candidate. After a full sweep with improvement `<=1e-4`, halve all steps. After three full sweeps, stop on such a nonimproving sweep or when all step scales are below 0.05; otherwise continue full coordinate pairs while budget permits. Never perform half a pair. Budget, accepted losses, and count are recorded.

Temporal loss uses the already finalized preceding keyframe in the same shot, time delta in seconds, zero for the first keyframe. Process keyframes chronologically; no optimization across shots. `target_DI` is the baseline's tier target; use proxy median, not mean. The E.2 order-stability test runs this same algorithm in reversed coordinate order without changing the temporal order. If the gate fails, report a specification/solver failure; do not autonomously remove a parameter and create a different API.

**Related-shot matching.** Groups must be disjoint lists of valid shot IDs with at least two members; reject duplicates/overlap. Before residual fitting, compute each shot's equal-keyframe mean DI luminance and display Oklab `(a,b)` from the current grade. Component-wise group medians are frozen targets (even counts average the two middle values). Run one additional coordinate-descent solve per keyframe with budget `61` (the same stopping rules apply, so it may stop earlier) and exposure/temperature/tint active, steps `[0.25,0.10,0.08]`, same original baseline trust bounds, minimizing `((meanDI-targetDI)/0.25)^2 + ((a-targetA)^2+(b-targetB)^2)/0.04^2 + L_baseline + 3*L_clip + 2.5*L_noise`. Other controls are fixed. Then reproject/smooth and validate. Group matching cannot expand trust regions or override intent constraints.

#### G.7 Transport, Lattice Fitting, and LUT Evaluation

**PRNG and sampling.** SplitMix64 uses wrapping UInt64 arithmetic: add `0x9E3779B97F4A7C15`; xor-shift 30 and multiply `0xBF58476D1CE4E5B9`; xor-shift 27 and multiply `0x94D049BB133111EB`; return xor-shift 31. Uniform double is `(Double(next >> 12)+0.5)/2^52` (open interval, including after Double rounding). Box–Muller consumes two uniforms and returns cosine then sine outputs; generate three normals from two pairs, discard the fourth, normalize to a direction. Use one stream per shot reset to E.4's fixed seed (no UUID/hash-derived seeding). Aggregate source proxies with equal keyframe weight by selecting 4096 evenly spaced flattened proxy indices as in G.6; reference uses the midpoint proxy with 4096 samples. This fixes unequal-image-size correspondence. Lattice fitting and tests use the same sample count.

**Sliced transport.** Preserve initial source Oklab samples `x0`; initialize moved samples `x=x0`. For each of 20 iterations, for each of 64 generated directions in order: project current `x` and fixed reference `y`, stable-sort each projection by value then original sample index, pair equal ranks, and update all source samples simultaneously by `x_i += 0.25*(projection_y_at_rank - dot(x_i,d))*d`. Next projection sees the updated samples. Displacements are `x-x0`. There is no random reshuffling, nearest-neighbor alternative, or in-place rank-dependent update.

**Lattice.** Domain is DI `[0,1]^3`. For each interior lattice point, convert to Oklab `z`. Set displacement to `sum_i(w_i*(x_i-x0_i))/sum_i(w_i)`, `w_i=exp(-||z-x0_i||²/(2*0.04²))`. If total weight `<1e-12`, use zero displacement. Every boundary node has zero displacement. Apply three Jacobi smoothing passes to displacement vectors: interior `new=(1-0.15)*old+0.15*mean(six neighbors)`; boundaries remain zero. Convert displaced Oklab back to DI and clamp only LUT table outputs to `[0,1]`, recording the fraction of clamped nodes. This operation does not prove monotonicity or output gamut safety; final pixel validation is mandatory. If more than 1% of nodes require clamping, discard the residual LUT and diagnose `residualDomainFailure`.

Residual descriptors use `.postPrimaryLook`, `.none` shaper, intensity 1, DWG/DI input/output. Finite inputs outside the residual domain bypass the residual with a bounded diagnostic counter; this requires `LUTOutOfDomainBehavior.preserveInput` for same-input/output-profile residuals only. User LUTs still choose `.reject` or `.clampWithDiagnostic`; never globally clamp the working image. `.davinciIntermediate` shapers are not supported in v1: expose only `.none` until an exact composition/domain contract exists. Since boundary nodes are identity, the residual's outside-domain identity extension is continuous at the boundary.

**Tetrahedral interpolation.** Normalize domain to lattice coordinates and choose base index `min(floor(coord),size-2)`, so domain-max has fraction 1. Sort fractional components descending with ties R before G before B, yielding axes `(a,b,c)` and fractions `f_a>=f_b>=f_c`. Fetch corners `v0=base`, `v1=base+e_a`, `v2=base+e_a+e_b`, `v3=base+(1,1,1)`; return `(1-f_a)*v0+(f_a-f_b)*v1+(f_b-f_c)*v2+f_c*v3`. Here `v` denotes the fetched RGB value. Parsing requires exactly `size³` triples, one size directive, at most one of each domain/title directive, directives before table data, and no unknown tokens. Ignore blank lines and trailing `#` comments outside quoted titles. Writer uses R-fastest order, nine significant decimal digits per Float, LF endings, and domain directives always present. `.cube` byte checks compare canonical writes; parsing accepts arbitrary ASCII whitespace.

#### G.8 Validation, Fallback, and Cancellation

- After smoothing/group matching and LUT synthesis, re-decode every keyframe at full resolution. Evaluate exact clipping, noise, and intent metrics and neighboring exposure slope `abs(E_next-E_prev)/(t_next-t_prev)`; repeated keyframe times were already rejected. Validate baked-transition endpoints and midpoint as additional rendered samples; mixed frames are validation-only and never used to fit a grade. These samples do not establish a guarantee for every unsampled frame; diagnostics must state coverage.
- For each failing keyframe in chronological order, remove the whole shot residual LUT (including its transition references), then test its smoothed baseline with no residual. If that fails, test identity with no residual. User LUTs stay caller-controlled; if a user LUT makes identity fail, return `.validationFailed` identifying the look rather than silently removing it.
- Revalidate all keyframes in every affected shot and adjacent transition samples. If neighbor exposure-slope failures persist after local fallback, replace that entire shot with identity primaries, remove its residual, and validate once more. This finite sequence avoids cycling between neighboring fixes. If still failing, return `.validationFailed` with the failing metrics; never label unchecked identity safe. No LUT refit occurs during automatic fallback.
- User edits require explicit revalidation. Export validates the timeline, LUT fingerprints, and source hash before writing using H.2’s persisted provenance; it always re-decodes validation samples and does not trust serialized claims of successful validation. It runs the same keyframe/transition measurements and thresholds and freezes the result. Export and playback preparation are validation-only: they throw on failure and never invoke analysis-time fallback to change caller grades. No automatic grade changes occur after measurement/encoding begins.
- Cancellation is checked between decode/render/solve units and network waits. Cancel reader/writer and stop new submissions, await submitted GPU work, release owned resources exactly once, delete incomplete export files and temporary analysis files owned by this operation. Do not delete caller assets or shared LUT roots. Test cancellation at each ownership handoff.

#### G.9 Video Export and Verification Boundaries

- Container is `.mov` for all v1 codecs. Require exactly one video track; reject unsupported composition/edit-list behavior instead of silently flattening a different timeline. Preserve VFR sample timestamps, durations, clean aperture, pixel aspect ratio, and preferred transform when compatible with the output dimensions; no resizing/cropping controls in v1.
- Verified encoder inputs: BGRA for 8-bit SDR HEVC; x420 for Main10 SDR/HDR; 64RGBAHalf for ProRes only when runtime writer acceptance and decoded-output tests establish support. A codec/format combination is unsupported until its fixture gate passes; capability enumeration alone is insufficient. HEVC8Bit rejects HDR. ProRes4444 means the codec choice, not an alpha-processing promise: v1 video is opaque and alpha must be 1.
- HEVC production defaults: average bitrate `ceil(width*height*nominalFPS*0.25)` for 8-bit and `*0.40` for Main10, keyframe interval duration 2 seconds, frame reordering enabled. Nominal FPS is `track.nominalFrameRate` when it is finite and positive, otherwise `30`; it is read before the writer starts and no decode pre-pass is made for it. These are quality defaults, not guarantees of a PSNR threshold. ProRes uses the named profile's native rate control. Record effective accepted settings.
- Color/pixel transport conformance is tested **before lossy encoding** with exact expected code values and reconstructed sample positions. Test same-format YCbCr surfaces separately from RGB→4:2:0→RGB: chroma subsampling cannot preserve arbitrary RGB edges within two code values. Encoded quality tests use smooth band-limited fixtures, fixed bitrate settings, and decoded Y/C plane PSNR. Codec-dependent limits do not replace independent color-vector tests.
- Encoders/OS releases need not emit identical bytes. Record codec implementation and platform. A nonavailable codec path is recorded as unavailable; at least one SDR and one HDR streaming path on the host must still satisfy Phase 1 before later phases proceed.

#### G.10 Reproducible Fixtures and Required Regression Tests

F.2 labels refer to the concrete generators below. They are generated in CPU Double and stored as Float linear-DWG frame values before any explicit encoding step. They enter the pipeline only through `SyntheticFrameSource` (G.2) as `kCVPixelFormatType_64RGBAHalf` frames with profile DWG + `.linear` (the HDR fixture uses Rec.2020 + `.pq` full-range code values in the same format), constant 24 fps timestamps (`value = frameIndex`, `timescale = 24`), and no lossy encoding. Only G.9 encoded-quality tests write or read compressed video. Pixel origin is top-left; normalized centers are `u=(x+0.5)/width`, `v=(y+0.5)/height`. Default configuration is constrained-tier, Vision/advisor disabled, no user LUT, SDR 100/100 filmic unless overridden. Ordinary correction fixtures (F.2 1, 2, 5, 6, 7) supply both evidence confidences `1` and all intent priors `0`; intentional-light fixtures (F.2 3) supply intent `0.85` and evidence confidence `0.1` for both; the HDR fixture (F.2 4) supplies zeros. Synthetic evidence is injected through `priorOverrides`, never inferred by an OS classifier. Reset the PRNG for each separate fixture variant. All stochastic fixtures use the F.2 seed and G.7 PRNG/normal draw order, row-major R,G,B then frame order.

1. **Chart:** A defined synthetic chart. Top 144 rows contain a 6×4 grid: pixel `(x,y)` with `y < 144` has `column = floor(x*6/320)` and `row = floor(y/36)`; patch index `j=row*6+column`, neutral levels `[0.02,0.04,0.08,0.18,0.36,0.72]` by column, multiplied by row RGB factors `[(1,1,1),(1.15,0.9,0.9),(0.9,1.15,0.9),(0.9,0.9,1.15)]`. Bottom 36 rows are neutral `0.01+0.79*u`. Frames repeat. Variants (each from the unscaled chart unless stated):
   - `-2.0 EV`: multiply linear RGB by `2^-2`.
   - `+1.5 EV`: multiply linear RGB by `2^1.5`. Working-space values above 1 are legal input; output clipping of the corrupted source is part of `clipFrac_src`.
   - WB: scale the chart by `0.5` (so the tier exposure lift cannot clip), then multiply by the inverse of the G.1 WB matrix for `temperature = +1.0` (10000 K), tint `0`. This white has an Oklab cast magnitude of about `0.056`, so `conf_wb` is near its maximum.
   All variants render with `.bypass` SDR Rec.709 power-2.4 output. **Normalized neutral chroma metric:** over the pixels of chart row 0 and the bottom ramp, compute scene Oklab (A.5) of the graded working linear DWG before output rendering, and average `sqrt(a²+b²) / max(L, 1e-6)`. The F.2 targets are gates to prove, not permission to tune the fixture after observing output.
2. **Noise:** Base each pixel at neutral `decodeDI(0.14)`. Add independent Gaussian noise of sigma 0.025 **in each DI channel**, then decode signed DI. Ground-truth masks cover the entire image except its one-pixel edge. Do not clip negative channels. Evaluate noise gain using fixed source masks. This fixture measures a declared DI noise model, not a physical sensor simulation.
3. **Intent:** Night is neutral DI 0.08 plus a horizontal DI ramp of amplitude 0.01. Colored-light fixtures are Oklab `(L=0.45, a=0.14*cos(h), b=0.14*sin(h))`, with `h=270°` for blue and `330°` for magenta, converted to DWG; use separate clips. Both intent priors are 0.85 and both evidence confidences 0.1. Evaluate G.5 source-relative limits.
4. **HDR:** Neutral Rec.2020 display-linear 100 nits everywhere except rectangle `x=144..<176,y=81..<99`, which is 950 nits. Encode PQ and declare input/output reference white 203, peak 1000. The rectangle exceeds 0.1% of pixels, so `p99.9` measures it. Evidence confidences are zero (preserve known-authored HDR), and Vision is disabled. Test identity/ODT specular preservation separately from correction recovery.
5. **Events:** Base DI RGB levels are A `(0.12,0.18,0.24)`, B `(0.32,0.38,0.44)`, C `(0.52,0.58,0.64)`, D `(0.20,0.24,0.28)`, E `(0.65,0.60,0.55)` for the five hard-cut ranges `[0,40),[40,100),[100,165),[165,210),[210,240)`. Add `0.12*u` to all DI channels, avoiding identical single-bin images. Frames 70–71 are neutral DI 0.95. Frames 120–135 dissolve linearly in **linear DWG** from C plus the `0.12*u` DI ramp to `(0.70,0.44,0.30)` plus that same ramp in DI with mix `mix = (frame-119)/16` (spatial `u` remains the normalized pixel center) (frame 119 is pure C, frame 135 is pure destination); retain that destination through frame 164. Frames 170–205 multiply D's linear RGB by `2^((frame-170)/35)` and hold the final ramp value through 209. With the D.1 threshold of 0.06, the ramp keyframe is expected at frame 201 (the F.2 gate allows `[190,209]`). Check the event detector against these exact frames. With Float16 source quantization and the exact 5×5 detector box filter, adjacent histogram distances at frames 133, 134, 135 are respectively `0.453125`, `0.578125`, `1.0`; G.4’s confirmed-dissolve continuation must accept them. The transition is `[PTS(119),PTS(135))`, with no cut at 133–135. These values are literal regression anchors, not values to regenerate from the implementation under test. Add a separate 48-frame non-bright insert: A everywhere except frames 20–21 use D (including the same spatial ramp); require exactly two hard cuts at 20 and 22 and no flash. Use D, not B: A→B is at the 0.20 brightness threshold and is not reliably non-bright after Float16 quantization. A second 48-frame ambiguity fixture replaces frames 20–21 with neutral DI 0.95 and must classify them as flash, documenting that a bright insert is indistinguishable from a flash by this detector.
6. **Reference:** Source is the uncorrupted chart. Target applies A.4 controls `exposure=0.15`, `temperature=0.15`, `tint=0.03`, `saturation=1.05`, `contrast=1.05`, all others identity, then DI residual `v += 0.01*(1-smoothstep(0.1,0.5,Y_DI))*(-1,0.5,0.5) + 0.01*smoothstep(0.5,0.9,Y_DI)*(1,0.25,-0.5)`. This replaces the unspecified “warm teal-orange” target. Wasserstein metric uses 64 directions generated from the fixed OT seed, sorted equal-count projections, and mean absolute paired projection difference averaged over directions. Require F.2 improvement and final validation; report primary and residual improvements separately.
7. **Memory:** Thirty 2-second shots at 1920×1080, 24 fps, cycling the event fixture's base levels A, B, C, D, E in that order (each with the `0.12*u` DI ramp), with hard cuts only: no flash, dissolve, or exposure ramp. Generate frames on demand from one cached template per base level into a pixel-buffer pool; do not pre-render the stream. Disable Vision. Override `maxProxyCountInRAM=4` so spill is mandatory on every hardware tier. Require at least 20 persisted proxies, correct reload bytes, constant-size live image queues, explicit close cleanup and deinit cleanup, and the F.2 footprint plateau. Separately run a generated metadata-only 100000-shot case to exercise paged indices without retaining all timelines/proxies in RAM.

**Independent golden vectors.** Round trips and CPU/GPU agreement cannot certify the same formula copied twice. Golden vectors come from an implementation that is not this library:
- **Generator.** `Tools/golden/generate_golden.py`, run with Python 3.11+ in a virtual environment pinned by `Tools/golden/requirements.txt` to `colour-science==0.4.6` and `numpy==1.26.4`. It writes `Tests/AutoColorCoreTests/Golden/<name>.json`, each `{ "source": "<colour function name and version>", "units": "<input → output units>", "cases": [ { "input": [...], "expected": [...] } ] }`, with values printed via Python `repr` of float64. Use these reference functions: `colour.models.log_encoding_DaVinciIntermediate`/`log_decoding_...`, `log_encoding_AppleLogProfile`, `log_encoding_SLog3` (defaults), `log_encoding_ARRILogC3` (`firmware="SUP 3.x"`, `method="Linear Scene Exposure Factor"`, `EI=800`), `log_encoding_CanonLog3` (defaults), `colour.models.eotf_inverse_ST2084`/`eotf_ST2084`, `oetf_BT2100_HLG`/`oetf_inverse_BT2100_HLG`/`ootf_BT2100_HLG` (with `L_W` set per case), `colour.RGB_COLOURSPACES[...]` matrices, and `colour.adaptation.matrix_chromatic_adaptation_VonKries(..., transform="Bradford")`. If a listed function or argument does not exist in the pinned version, stop and record it; do not substitute a hand-written formula.
- **Embedded anchors (checked independently of the generator, tolerance `1e-5` unless stated):** DI(0.18) = `0.336043`; DI(1.0) = `0.513837`; S-Log3(0.18) = `420/1023 = 0.410557`; LogC3 EI800(0.18) = `0.391007`; Apple Log(0.18) = `0.488272`; Canon Log 3(0.18) = `0.356607` code value (`0.343389` IRE); PQ encode of 100/203/1000/10000 nits = `0.508078`/`0.580689`/`0.751827`/`1.000000`; HLG signal 0.5/0.75/1.0 at 1000 nits peak (neutral, γ 1.2) = `50.697`/`203.152`/`1000.000` nits (tolerance `1e-3` nits); HLG at 4000 nits peak (γ `1.452906`) = `108.182`/`580.798`/`4000.000` nits.
- **Coverage.** Vectors cover each advertised transfer/profile, the WB zero/endpoints, legal-range endpoints, chroma impulses at each supported siting, PQ 0/100/203/1000/10000 nits, HLG signal 0/0.5/0.75/1 at 1000 and 4000 nits, DI breakpoints/0.18/1, and negative/out-of-gamut cases. Quantization and chroma-siting vectors, which colour-science does not provide, are derived by hand in the test source from C.2's integer formulas with each expected integer written literally next to its derivation.
- Any profile whose normalization/range convention disagrees with the generator or anchors stays `.unsupportedProfile`; passing a self-round-trip does not enable it. The generator output is committed; tests do not run Python.

**Additional blocking regressions:** dependency-graph compilation; zero-WB identity; exact once permit ownership; missing-all-evidence identity; overlapping-tier precedence; clipping distributions with identical p99.9 but different clipped fractions; RGB samples with equal channel maxima but different color transforms; no estimated HDR metadata; stale residual rejection/removal; hard-cut endpoint evaluation; baked-transition LUT mixing; trust-region reprojection after smoothing; empty/black/no-face frames; unknown serialization fields/version; and cancellation/file cleanup. Keep these tests focused on behavior and failure boundaries, not copies of implementation equations.

**Shared scalar edge rules.** `smoothstep(a,b,x)` uses `t=clamp((x-a)/(b-a),0,1)` and returns `t*t*(3-2*t)`; require `a<b`. Median of an even-length unweighted array averages its two middle values. Empty means/quantiles never produce NaN: disable the associated loss/evidence and emit `emptyStatistic`. The midtone mask uses source `Y_DI in [0.15,0.85]` and identity-output non-clipped pixels and stays fixed during candidate evaluation. Strategy `.analytical` runs baseline, reference fitting when a reference is supplied, E.5 within-shot smoothing, residual synthesis per `enableResidualLUT`, and final validation; `.refined` additionally runs Strategy 2; `.hybrid` additionally enables configured Vision/advisor/group work. All modes use the same timeline evaluation and validation. Reject an advisor argument for non-hybrid modes rather than silently calling it.


### Appendix H — Closed Handoff, Provenance, and Execution Contracts

This appendix resolves the reviewed handoff gaps and governs the specific subjects it addresses. H.1–H.6 are normative. Implementation may choose internal helper names and file subdivisions; it may not choose public signatures, numerical backends, defaults, algorithms, serialized fields, or acceptance thresholds. “Repeatable implementation” means the same externally visible contracts and numerical results within F.1 on fixed inputs and a fixed environment, not identical source code, compressed video bytes, wall-clock timings, or results from different OS classifiers/advisors.

#### H.1 Detector Regression and Transition Ownership

G.4 is the complete event state machine; D.1 describes its features. The confirmed-dissolve continuation threshold is `1.25` and is independent of the frozen initiation threshold. Add literal feature-stream tests as well as image-fixture tests:

- Fifteen zero background distances followed by the G.10 dissolve features must confirm after six qualifying distances, continue through distances `0.453125`, `0.578125`, `1.0`, and end on the following zero distance. The transition covers `[119/24,135/24)` and creates no hard cut at 133, 134, or 135.
- In a confirmed dissolve, a distance exactly `1.25` terminates the run and is reprocessed as a cut candidate. A distance exactly `0.08` continues it. A distance below `0.08` terminates it. Do not discard the terminating record.
- An unconfirmed five-distance run followed by a cut must not become a dissolve. Reprocessed records are committed once, and do not add duplicate ramp keyframes or histogram-window entries.
- Retain the entire F.2 event gate, including four hard cuts, flash exclusion, and the ramp. The new continuation rule is not permission to relax these gates or alter fixture pixels.

At a transition start the preceding ordinary shot ends; at its end the incoming ordinary shot starts. These are half-open intervals per G.3. The end frame is fully incoming and eligible for ordinary sampling after edge trimming. The histogram initiation/continuation heuristic makes no claim to distinguish every cut embedded in a dissolve. A plan-level Python arithmetic check of the full 240-frame fixture (including Float16 quantization) produced cuts `[40,100,165,210]`, flash `[70,72)`, dissolve `[119,135)`, and ramp keyframe `201`. This checks the revised equations; it does not replace the future Swift/Metal fixture gates.

#### H.2 Persisted Provenance and Fresh-Process Validation

Add the following Core public value models, following G.2's conformances, public memberwise initializers, and canonical encoding rules. All fields are required unless a default is explicitly given:

| Type | Fields |
|---|---|
| `ReferenceInterpretation` | `inputProfile: ColorSpaceProfile? = nil`, `inputNormalization: InputNormalization = InputNormalization()`, `inputChromaSiting: ChromaSiting? = nil`, `allowSDRFallback: Bool = false` |
| `ValidationEvidence` | `shotID: Int`, `timeSeconds: Double`, `sourcePTS: MediaTimestamp`, `priors: SceneSemanticPriors`, `exposureConfidence: Double`, `whiteBalanceConfidence: Double` |
| `TimelineProvenance` | `schemaVersion: Int = 1`, `sourceSHA256: String`, `firstPTS: MediaTimestamp`, `durationSeconds: Double`, `inputProfile: ColorSpaceProfile`, `inputNormalization: InputNormalization`, `inputChromaSiting: ChromaSiting?`, `referenceSHA256: String?`, `referenceInterpretation: ReferenceInterpretation?`, `evidence: [ValidationEvidence]` |
| `ResidualProvenance` | `schemaVersion: Int = 1`, `referenceSHA256: String`, `lutSize: Int`, `synthesisVersion: Int = 1` |

`GradeTimeline.provenance` is required even for identity timelines; arbitrary unaffiliated/manual timelines are not a v1 facade input. Callers create editable timelines through `analyze`, then edit parameters. Each keyframe has exactly one evidence record matching `(shotID,timeSeconds)`; preserve evidence when editing its parameters. Inserting/deleting/moving keyframes requires re-analysis in v1. Evidence stores final resolved priors and E.2's `c_exp`/`c_wb`, computed before smoothing/fallback; both confidences must be finite in `[0,1]`. No credentials, network endpoints, temporary paths, or cached validation-success flags are stored. `referenceInterpretation` contains the resolved reference profile/siting when a reference exists; both reference fields are null otherwise. Repeated serialization does not re-run Vision or an advisor.

For a reference URL, use `referenceInterpretation ?? ReferenceInterpretation()` independently of the source interpretation. Never reuse the source profile override for the reference. Reject a non-null reference interpretation when `referenceURL` is nil. Analyze reference boundaries using `.accurate`, reject multi-shot references, and use the proxy nearest the temporal midpoint of the reference's eligible range (ties earlier). Reference statistics do not receive source shot prior overrides, grading, Vision, or advisor calls. `AnalyzedScene` additionally stores `inputNormalization: InputNormalization`, `inputChromaSiting: ChromaSiting?`, `firstPTS: MediaTimestamp`, `durationSeconds: Double` so the solver can build provenance without retaining AVFoundation objects.

Each residual-bearing shot has exactly one `ResidualProvenance` entry, map entry, and fingerprint; remove all three together when removing that shot's residual. Only `synthesisVersion == 1` is supported; it denotes the literal G.7 constants. Reconstruct the G.3 fingerprint from the source content hash, current keyframes, current user-look reference including descriptor, frozen source interpretation, resolved reference interpretation, and persisted reference hash/lattice size. Including both content and interpretation prevents different source images or reference normalizations from receiving the same generated residual ID. The reference hash must equal timeline provenance. Compare against the stored fingerprint before loading a residual. The reference media is not needed to verify a saved residual; refitting requires a new `analyze` call with the reference. A different reference requires re-analysis.

The URL facade accepts local regular file assets only. `makeVideoComposition` requires a file-backed `AVURLAsset`; other AVAsset implementations throw `.unsupportedComposition`. Package frame-source overloads use their declared `contentSHA256()` instead. Before export or playback preparation, hash the current source and verify provenance, media coverage, evidence/keyframe correspondence, LUT assets and fingerprints. A source hash mismatch, changed input normalization/profile/siting, missing evidence, or unsupported provenance version throws `.invalidConfiguration`; a residual fingerprint mismatch throws `.staleResidualLUT`. With auto-detected input configuration, resolve against the source and require equality to provenance. Output changes and primary edits require fresh validation; never rerun an advisor to recover old evidence. Re-decode the exact evidence PTS and transition endpoint/midpoint samples (nearest actual PTS, ties earlier), recompute fixed source masks/noise and clipping statistics, and apply the stored confidences to the E.2 intent tiers. At transition samples use linear interpolation of endpoint confidences; recompute source masks/noise on that sample. Output validation remains G.5/G.8. Failure throws `.validationFailed`; export/preparation do not alter grades or remove looks. Hash the source again after validation and reject any differing digest before writing; caller mutation while processing is unsupported (hashes do not constitute an atomic filesystem snapshot); two-pass export additionally applies C.3's between-pass check.

Required regression: analyze → canonical encode → destroy pipeline and close stores → decode in a fresh pipeline using only source, LUT root, timeline, and config → export. Compare pre-encode pixels to the original pipeline. Then separately mutate the source, primary grade, user-LUT descriptor intensity, LUT bytes, reference hash, and input normalization; assert the specified invalidation/error, with no network or reference-file access. An edited primary with a residual must throw `.staleResidualLUT`; a changed source/reference hash or input interpretation throws `.invalidConfiguration`; changed user-LUT descriptor intensity with a residual throws `.staleResidualLUT`; changed LUT bytes throw `.invalidConfiguration` on SHA-256 verification. Editing primaries on a residual-free timeline must reach fresh validation, not fail merely because parameters changed.

#### H.3 Advisor Images and Complete-Output LUT Boundaries

**Advisor image rendering is an internal image operation, not an additional delivery profile.** Render source RGB with the requested primary grade into linear Rec.709 using the A.6 SDR `100/100` filmic tone/gamut mapping, then apply A.2 sRGB encoding to those linear channels. Clamp to `[0,1]`, convert to opaque 8-bit RGB using C.2 rounding, and attach the standard sRGB image color space to ImageIO. Do not construct or validate a `ColorSpaceProfile(.rec709,.sRGB)` or pass it through the encoded-video delivery API. This same function generates initial and critique tiles. A.3's exhaustive profile table is unchanged. Tests compare its pre-JPEG pixels against the CPU reference; JPEG bytes are not a reproducibility gate.

**Complete-output user LUT support matrix:**

| Operation | Behavior |
|---|---|
| `analyze`, any strategy, with `.completeOutputTransform` user LUT | Throw `.invalidConfiguration` before decoding, advising, or solving |
| Rendering/exporting an already analyzed, subsequently edited timeline | Supported only with descriptor and per-keyframe intensities exactly 1 and no residual entries, per C.1 |
| `exportLUT`, look-only request with an existing complete-output user LUT | Throw `.duplicateOutputTransform` |
| `exportLUT`, complete-output request with an existing complete-output user LUT | Apply the existing LUT once; do not apply A.6 again |

For complete-output rendering validation, inspect encoded LUT output before clamping for clipping. Decode the clamped output using the configured output transfer (including HLG OOTF), express it in nits, and use it for G.5 display-luminance/chroma/noise measurements. The comparison source is identity primaries with no user/residual look under the configured A.6 output transform, as G.5 requires. There are no pre-output scene-space optimization losses in this mode because solving is prohibited. Remove residual maps, shot residual provenance and fingerprints explicitly before attaching such a LUT; never remove them silently.

B.4 complete-transform exports may accept display-referred input profiles to produce artifacts for external applications. Such an artifact cannot be attached at A.4's post-primary insertion point unless its input is a scene-referred Look-LUT profile. Document that limitation in the manifest's existing descriptor/pipeline configuration; do not reinterpret an external complete-input LUT as a working-space look.

#### H.4 Numerical Backend and Deterministic Assets

**Decision backend.** All baseline, fitting, coordinate-descent, smoothing, transport, and analysis-time fallback decisions in v1 use CPU Double arithmetic and G.5's row-major reduction order. Start from the same decoded Float16 proxies/Float RGB samples for every attempt. Public grade fields are Float: after constructing every candidate, round each changed coordinate to Float once, then promote it to Double for CPU evaluation; accept/store exactly that evaluated Float vector. Round fitted LUT nodes to Float once before canonical `.cube` writing. GPU loss evaluation is a diagnostic comparison only and never selects parameters, events, fallback, or convergence. Generate canonical detector features and proxy/statistics values using the D.2/G.4 CPU Double box filter and row-major reductions, then round proxies to Float16. GPU downsampling remains available for rendering/verification but does not replace canonical analysis values. Analysis-time final validation renders and measures the CPU reference; export/playback also check their GPU results against that reference on the validation samples under F.1, failing validation rather than selecting a different grade on GPU disagreement. Full-resolution GPU render validation retains F.1 tolerances; record the device/OS. Numerical optimization speed targets are measured, not a license to substitute an unspecified solver backend.

**GPU reduction layout.** Flatten pixels in row-major order into contiguous groups of 256. Thread `i` reads element `tileStart+i`, or the operation's neutral value for padding. Sum/min/max use a shared-memory binary tree with strides `128,64,32,16,8,4,2,1`, barriers between stages; no floating-point atomic sums. Histogram accumulation uses integer counters. Write one result per tile in tile-index order and combine tile results on CPU in Double in ascending index order. For source evidence used by the solver, compute canonical CPU measurements; GPU reductions are acceleration/verification data only until a future specification explicitly changes that contract. Disable fast math in CPU-oracle builds and Metal as B.1 requires.

**Generated residual identifiers.** Compute the G.3 fingerprint first (it contains no generated LUT ID). SHA-256 the UTF-8 bytes of `AutoColorKit/residual/v1/` followed by its 64-character lowercase fingerprint. Take the first 16 digest bytes in order, set byte 6 to `(byte6 & 0x0f) | 0x80` and byte 8 to `(byte8 & 0x3f) | 0x80`, and format as a lowercase UUID. Use it for descriptor ID, asset-reference ID, and `luts/<id>.cube`. Identical input fingerprints therefore yield identical IDs and TITLE lines. Caller-supplied LUT IDs remain caller-controlled. Temporary-directory UUIDs are random and never enter portable manifests/fingerprints or canonical-comparison fixtures. An existing generated asset with different bytes under the same ID is an error, never silently overwritten.

**Conformance artifacts.** Commit `Tests/AutoColorCoreTests/Golden/identity.json`, `two-shot.json`, `dissolve.json`, and `manifest.json` using fixed caller IDs and H.2 provenance. Numeric solver goldens belong in `Tests/AutoColorStrategiesTests/Golden/` and include expected Float grade vectors, per-probe accepted/rejected decisions, evaluation counts, residual node values, and a SHA-256 identifying the oracle artifact. Generate expected solver results with a separate CPU Double oracle at `Tools/conformance/generate_solver_goldens.py` using only Python standard-library code plus the pinned numpy from G.10; it must not import, invoke, or copy generated results from the Swift implementation. It follows the equations and Float-rounding rule above. Store the generator revision and input/config hashes beside each output. Tests never regenerate expected outputs. Compare grade coordinates to the oracle with absolute tolerance `1e-6`, residual nodes with F.1 tetrahedral tolerance `5e-4`, and probe decisions/evaluation counts exactly. Repeated Swift runs on the recorded environment must produce identical canonical timeline/cube bytes and SHA-256; cross-language oracle-vs-Swift cube byte equality is not required. Disagreements are investigated against the equations; do not bless actual outputs as new expectations.

Include literal identity expectations: when all evidence confidences are zero, no reference/look is present, and source data are finite, every primary equals `GradeParameters.identity`, no residual exists, and repeated runs serialize identically. Add solver-unit goldens for a one-coordinate quadratic objective with start `0`, step `0.25`, bounds `[-1,1]`, target `0.5`: after the first sweep accept `+0.25`, after the second accept `+0.5`, after the third retain `+0.5` and shrink the step, using seven evaluations including the initial point. These isolate probe order/budget behavior from image math. Compare complete image fixtures to F.1/F.2 and the independent oracle; exact cross-platform `libm` bit equality is not promised.

#### H.5 Closed Public Surface and Client Compilation

The B.2 module inventories assign ownership; they do not automatically make each helper public. V1 exposes only:

- Core value models/enums and `AutoColorError` declared by B.2/G.2/H.2; public memberwise initializers in listed field order with only listed defaults. `GradeParameters.identity` supplies A.4 defaults. `clamped() -> GradeParameters` and `interpolated(to other: GradeParameters, t: Float) -> GradeParameters` are public instance methods; both convenience methods precondition that all supplied values are finite, and interpolation additionally preconditions finite `t`, clamps it to `[0,1]`, applies componentwise linear interpolation including the matrix, and never validates a timeline.
- `AutoColorPipeline` with the exact B.2 facade signatures (including H.2's reference interpretation argument); its `exportLUT` remains actor-isolated, so external callers use `try await` despite no internal asynchronous work.
- `AnalyzedScene` with its declared read-only `public let` properties and no public initializer; `ProxyStore` and `AnalysisRecordStore` with only the G.2 public read/close methods. `ProxyStore.store` and all store initializers/appends are `package`. Callers receive stores from analysis.
- `ColorAdvisorProvider`, `AdvisorCapabilities`, `AdvisorRequest`, `AdvisorTelemetry`, `AdvisorResponse`, `AdvisorDeltas`, and `RESTColorAdvisor`. The adapter is a `public struct: ColorAdvisorProvider` with `public init(endpoint: URL, headers: [String: String] = [:], supportsImages: Bool = true) throws`, immutable `public let capabilities: AdvisorCapabilities`, and `public func advise(_ request: AdvisorRequest) async throws -> AdvisorResponse`; initialization rejects non-HTTPS URLs. Transport uses URLSession and the E.3 timeout/cancellation contract.

All other named processors, analyzers, concrete strategies, the solver protocol, compositor/instruction classes, math functions, cache owners, codecs, and fixture seams are `package` or private implementation helpers; enum/value types such as `ExportCodec` remain public where used in facade signatures. The compositor conforms to the required framework protocols but adds no custom public API. No unspecified lower-level API is exported. SwiftPM publishes one library product named `AutoColorKit` containing the `AutoColorKit` target; callers import `AutoColorCore`, `AutoColorAnalysis`, and `AutoColorStrategies` when naming their public types. There are no underscore-prefixed re-export attributes.

Create declarations first, then `Tests/AutoColorKitTests/PublicClientCompilationTests.swift` using ordinary imports (no `@testable`) to compile the following complete paths: source analysis/export; independently overridden reference analysis; an image-capable mock advisor; timeline canonical save/reload followed by export; explicit residual removal before a complete-output look; cancellation and closing both analysis stores. Compile every declared initializer and enum case at least once. Implement the Core public `CanonicalJSONEncoder` entry point as `public init()` and `public func encode<T: Encodable>(_ value: T) throws -> Data`; protocol plumbing stays internal. Decode through `JSONDecoder` with each value type enforcing unknown-key/version validation. No API placeholder or ellipsis may remain in the checked-in Swift declarations.

#### H.6 Normative Execution, Phase Gates, and Reports

**Execution.** Once implementation is requested, complete all five phases without routine permission questions. Do not ask the user to choose algorithms, thresholds, field names, error policies, or supported profiles already fixed here. Implement prerequisites before dependents even when a narrative phase inventory lists them later: shared coordinate-descent probe machinery and E.5 smoothing are required in Phase 2 for reference fitting/validation; the full E.2 image objective remains Phase 3. This appendix does not authorize implementation merely because the plan is being edited.

**Environment.** Before Phase 1 record `sw_vers`, `xcodebuild -version`, `swift --version`, available SDKs, GPU, and encoder availability in `Docs/environment.md`. Subsequent attempts intended for numerical comparison use this same recorded environment and committed fixtures. Missing Apple tools/GPU block their required checks; record them and continue independent CPU/API work. Never label an unavailable required check passed. iPhone/EDR/manual checks remain deferrable. A host SDR/HDR streaming path is required; synthetic CPU tests do not substitute for it.

**Commands and expected results.** Use `swift build` and `swift test --enable-code-coverage` on the host, requiring exit status 0. Each phase adds the corresponding suites below and reruns all previously completed suites once. Add `Tools/check_coverage.py` to read the host SwiftPM coverage export and enforce at least 80% line coverage separately for each library module; exclude Metal sources and individually listed unavailable-hardware files/regions, never whole modules. Save the uncovered-line report and exclusions with the phase report. Before Phase 4 completes run `xcodebuild -scheme AutoColorKit -destination 'generic/platform=iOS' -derivedDataPath .build/ios CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET=17.0 build` and the host build with macOS deployment target 14.0; require successful compilation with availability guards. These are minimum-deployment builds, not claims of runtime testing on the minimum OS.

| Phase | Required artifacts and blocking checks |
|---|---|
| 1 — contracts/render/streaming | B/G/H public declarations and ordinary-import client compilation; canonical JSON fixtures; G.10 independent math vectors; F.1 Core/Metal/LUT/code-value tolerances; metadata/profile interpretation needed by streaming; a decoded SDR and HDR streaming fixture with correct timing/tags; measured 4K host budgets and permit-lifetime tests. H.2 schemas and fingerprint logic are required now, while full fresh-process analysis/export tests wait for Phase 2. |
| 2 — analysis/baseline/reference | D.1–D.3 and G.4–G.8 excluding skin/advisor; H.1 feature/image event regressions; F.2 fixtures 5–7; reference fitting, within-shot smoothing, bounded stores; H.2 fresh-process export/invalidation tests; H.4 independent baseline/reference goldens and repeat-run asset-ID checks. |
| 3 — refinement/Vision | D.4/E.2/E.5, full G.5 objective and related-shot solving; F.2 fixtures 1–4 and reference fixture 6 rerun; F.1 evaluation-order stability; H.4 refined solver goldens; H.3 rejection of complete-output solving before side effects. |
| 4 — advisor/playback | E.3/B.5; mocked request/timeout/range/cancellation cases; H.3 contact-sheet color vectors and complete-output rendering validation; playback/export F.1 comparison including scrubbing; fresh-pipeline playback provenance checks; minimum-deployment compilation. |
| 5 — hardening | All prior suites; 1-, 10-, 30-minute synthetic SDR/HLG/PQ workflows at 480p, 1080p and 4K on available host paths; F.2 memory plateau tests; cancellation cleanup, timeline/LUT round trips; final supported codec/profile matrix and documented measured limits. Real-footage aesthetic review, iPhone runtime/performance, other unavailable hardware, and EDR visual checks are explicitly deferrable. |

Each `Docs/phase-N-report.md` lists every required check with command/fixture, measured result, threshold, status (`passed`, `failed`, `unavailable`, or `deferred`), environment, and retained evidence path. A phase completes only when its blocking checks pass; later independent work may proceed but may not conceal an incomplete earlier gate. Phase 5 concludes with `Docs/verification-status.md` listing every remaining deferrable check and every advertised supported combination; unavailable codec combinations stay unsupported. Performance targets are reported separately from correctness gates.

**Failure handling.** Fix implementation defects autonomously and rerun only affected checks plus required phase suites. Never weaken fixtures or silently change normative equations to get green tests. For a contradiction not resolved by explicit precedence, write both clauses and a minimal reproduction to `Docs/spec-defects.md`, mark the affected gate failed, and continue unaffected work. Report the precise unresolved defect rather than asking a broad design question or claiming completion. Unknown future contradictions cannot be guaranteed away by prose; the independent oracle, literal vectors, compile contracts, and phase checks are the safeguards against divergent implementations.
