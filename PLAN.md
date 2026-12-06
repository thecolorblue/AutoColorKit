# AutoColorKit — Automatic Video Color Correction Swift Library Plan

## Goal Description

Design and build a cutting-edge, native **Swift 6** automatic video color correction library (**`AutoColorKit`**) for **macOS (14+)** and **iOS (17+)** applications competing with DaVinci Resolve and other professional NLEs.

Taking inspiration from:
- **DaVinci Resolve**: Color-managed **DaVinci Wide Gamut (DWG) / DaVinci Intermediate (DI)** working space (IDT $\rightarrow$ Working Space $\rightarrow$ Non-Destructive Grade $\rightarrow$ ODT), professional primary controls (Exposure, Contrast, Pivot, Lift/Gamma/Gain, Temp/Tint, Saturation/Vibrance, Shadows/Midtones/Highlights), 3D `.cube` LUTs, shot-to-shot matching, HDR tone/gamut mapping, and skin-tone preservation on the vectorscope I-line.
- **TechFlipsi/FlipsiColor**: Automatic scene-cut detection for per-scene grading, automatic low-light detection and recovery (multi-tier darkness handling), `.cube` LUT support, and modular, toggleable processing stages with deterministic classical fallbacks.

### Confirmed Decisions
- **Working Color Space**: **DaVinci Wide Gamut (DWG) + DaVinci Intermediate (DI)** (with ACEScg also supported as an optional working/interchange space).
- **Minimum OS Targets**: **iOS 17.0+ / macOS 14.0+** (Swift 6, Metal 3, modern Vision APIs).
- **Package Name**: **`AutoColorKit`** (SwiftPM package).
- **Execution Mode**: Once this plan is approved, all 5 phases will be implemented end-to-end autonomously with full automated verification.

---

## DaVinci Wide Gamut (DWG) & HDR Architecture

### 1. Scope Impact of Including DWG / DaVinci Intermediate
Adding **DaVinci Wide Gamut (DWG)** and **DaVinci Intermediate (DI)** as the primary internal working color space adds **~10–15% incremental effort in Phase 1** (roughly +250–350 lines of Swift/Metal + dedicated color-science unit tests), while **simplifying** HDR and Log support across Phases 2–5:

| Component | Incremental Scope Added | Why It Pays Off |
| :--- | :--- | :--- |
| **`ColorMath.swift` & `ColorPipeline.metal`** | Exact Blackmagic v1.1 `DWG <-> CIE XYZ` 3×3 matrices and `DaVinci Intermediate` OETF / Inverse OETF (`DI_A = 0.0075`, `DI_B = 7.0`, `DI_C = 0.07329248`, `DI_M = 10.44426855`, `DI_LIN_CUT = 0.00262409`, `DI_LOG_CUT = 0.02740668`, 18% grey = `0.336043`). | Encompasses Rec.709, Display P3, Rec.2020, Apple Log, S-Log3, and ACES AP1 without negative/clipped intermediate values. |
| **Gamut Compression (ODT)** | Smooth chromatic gamut compression when mapping wide DWG colors down into Rec.709 or Display P3. | Prevents harsh clipping or hue shifts on neon signs, stage lights, and saturated LEDs. |
| **Luminance / Tone Mapping (ODT)** | Parameterized DaVinci-style shoulder roll-off curve for mapping high-dynamic-range scene-linear light to SDR (100 nits) or HDR (1000 / 4000 nits). | Enables seamless cross-delivery (e.g., Apple Log / HDR source $\rightarrow$ Rec.709 SDR or Rec.2020 HDR output) with identical grading feel. |
| **Color Science Verification** | Round-trip matrix/OETF accuracy tests and out-of-gamut preservation tests. | Guarantees DaVinci Resolve-compatible math and `.cube` LUT interoperability. |

### 2. End-to-End HDR Handling
`AutoColorKit` treats HDR as a first-class pipeline citizen rather than an afterthought:

```mermaid
flowchart LR
    IN["Input Video\n(8-bit Rec.709 / P3\n10-bit HLG / PQ / Apple Log)"]
    -->|"Zero-Copy CVMetalTextureCache\n(420YpCbCr10BiPlanar / 8BiPlanar)"| IDT["IDT -> Linear DWG\n(18% Grey = 0.18\nSpeculars > 1.0)"]
    IDT --> GRADE["Grade in Linear DWG + DI Log\n(Exposure, WB, Contrast @ 0.336,\nLift/Gamma/Gain, 3D LUT)"]
    GRADE --> TM["HDR/SDR Tone Mapping\n& Gamut Compression"]
    TM -->|"SDR Target"| SDR["Rec.709 / P3 (8/10-bit)\n100 nits"]
    TM -->|"HDR Target"| HDR["Rec.2020 HLG / PQ (10-bit HEVC / ProRes)\nBT.2408 Ref White = 203 nits\nPeak = 1000+ nits"]
```

- **Auto-Detection & 10-Bit Zero-Copy Decode**:
  - Reads `CMFormatDescription` color attachments (`ColorPrimaries`, `TransferFunction`, `YCbCrMatrix`, `MasteringDisplayColorVolume`, `ContentLightLevelInfo`) to auto-identify **Rec.2020 HLG** (including iPhone HDR / Dolby Vision Profile 8.4 base layer), **Rec.2020 PQ (ST 2084)**, **Display P3**, **Rec.709**, and **Apple Log**.
  - Requests `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange` (`x420`) from `AVAssetReader` for 10-bit/HDR assets so highlight detail is never quantized to 8-bit; binds Y (`r16Unorm`) and CbCr (`rg16Unorm`) zero-copy via `CVMetalTextureCache`.
- **Scene-Linear DWG + DI Grading Math**:
  - In **Linear DWG** (`float3` in Metal shader registers), diffuse 18% middle grey is `0.18`, diffuse reference white is `1.0`, and HDR specular highlights extend seamlessly above `1.0` (up to `10.0+` / 10,000 nits) with zero clipping.
  - Exposure and White Balance (Bradford adaptation) operate in **Linear DWG**; Contrast (pivoted at `0.336043`), Lift/Gamma/Gain, Shadows/Highlights, and 3D LUTs operate in **DaVinci Intermediate Log** (which encodes 9+ stops above middle grey cleanly inside `[0, 1]`).
- **HDR-Aware Proxy Analysis**:
  - Analysis proxies use `rgba16Float` (half-float, 256×144 × 8 bytes = **294 KB/frame**), keeping memory tiny while preserving specular values `> 1.0` so auto-exposure and highlight-protection loss terms see real HDR headroom.
  - When targeting **HDR output**, strategies anchor midtones/skin tones relative to **ITU-R BT.2408 reference diffuse white (203 nits)** while leaving specular highlights intact above diffuse white (never flattening HDR into SDR or blowing out the whole frame to 1000 nits).
- **Cross-Conversion (Tone Mapping & Gamut Mapping)**:
  - **HDR $\rightarrow$ HDR**: Preserves full dynamic range up to target peak nits (default 1000 nits), compresses out-of-Rec.2020 gamut smoothly, encodes to HLG or PQ (ST 2084).
  - **HDR $\rightarrow$ SDR**: Smooth luminance shoulder roll-off into 100 nits + chromatic gamut compression into Rec.709/P3 so bright highlights desaturate organically like film.
  - **SDR $\rightarrow$ HDR**: Places SDR diffuse white cleanly at BT.2408 203 nits with optional gentle specular expansion.
- **AVFoundation Export & Real-Time EDR Playback**:
  - `VideoGradeExporter` writes 10-bit HEVC (`kVTProfileLevel_HEVC_Main10_AutoLevel`) or ProRes 422 HQ/4444 with proper `AVVideoColorPropertiesKey` and `CVBufferSetAttachment` color tags (primaries, transfer function, YCbCr matrix).
  - `MetalVideoCompositor` enables `supportsHDRSourceFrames = true` and `supportsWideColorSourceFrames = true` for native macOS/iOS EDR/HDR scrubbing in `AVPlayer`.
  - *Note on Dolby Vision*: iPhone Dolby Vision (Profile 8.4) carries an HLG-compatible 10-bit base layer, which `AutoColorKit` decodes, grades, and exports cleanly as 10-bit Rec.2020 HLG or PQ HDR. Re-encoding proprietary Dolby Vision RPU dynamic metadata requires Dolby's licensed SDK and is intentionally out of scope.

---

## Automation Strategies: Deep Brainstorm & Tradeoff Analysis

`AutoColorKit` abstracts grading intelligence behind a pluggable `ColorCorrectionStrategy` protocol, letting a pro NLE offer instant auto-balance, deep whole-video optimization, reference matching, and AI-directed grading — or combine them.

```mermaid
flowchart LR
    V["Input Video (480p–4K, SDR/HDR/Log)"] --> P["Proxy Extractor (256x144 rgba16Float)"]
    P --> S["Scene Cut Detector"]
    S --> A["Frame & Vision Analyzer\n(Histograms, Oklab, Faces, Darkness)"]
    A --> ST{"ColorCorrectionStrategy"}
    ST --> L["1. Linear Analytical Fit"]
    ST --> I["2. Iterative GPU Optimizer"]
    ST --> M["3. Multimodal LLM Director"]
    ST --> O["4. Optimal Transport 3D LUT"]
    ST --> H["5. Scene-Aware Hybrid (Default)"]
    L & I & M & O & H --> T["Temporal Smoother\n(Per-Scene Keyframe Timeline)"]
    T --> R["Zero-Copy Metal Render\n(Live Playback or Streaming Export)"]
```

### Strategy 1: Linear / Analytical Single-Pass Solver ("Best Fit Within Parameters")
- **How it works**: Aggregates per-scene proxy statistics (DI-log & linear luminance percentiles $P_1, P_5, P_{25}, P_{50}, P_{75}, P_{95}, P_{99}$, Oklab moments, Shades-of-Gray illuminant estimate).
  - *Logical Defaults*: Closed-form mapping of dynamic range to target SDR/HDR diffuse bounds + Bradford chromatic adaptation into Temperature/Tint + midtone contrast/vibrance.
  - *Target Image*: **Monge-Kantorovich Linear (MKL)** color transfer in Oklab ($\mathbf{x}' = \mathbf{A}(\mathbf{x} - \boldsymbol{\mu}_s) + \boldsymbol{\mu}_t$), projected into editable primary sliders + optional 3×3 matrix.
- **Pros**: Ultra-fast (< 30 ms/scene), 100% deterministic, offline, fully editable sliders.
- **Cons**: Cannot juggle nonlinear constraints (e.g., skin-tone protection vs. reference palette) and gray-world assumptions can neutralize intentional color casts (sunsets, neon).

### Strategy 2: Iterative Optimization ("Find the Best Fit Over the Entire Video")
- **How it works**: Optimizes the 14-parameter `ColorGrade` vector $\theta$ directly across each scene's keyframes (or globally across the whole video) using a **Metal GPU loss kernel** on 256×144 `rgba16Float` proxies:
  $$\mathcal{L}(\theta) = w_{\text{exp}}\,\mathcal{L}_{\text{exposure}} + w_{\text{wb}}\,\mathcal{L}_{\text{neutral}} + w_{\text{skin}}\,\mathcal{L}_{\text{skin-line}} + w_{\text{clip}}\,\mathcal{L}_{\text{clipping}} + w_{\text{ref}}\,\mathcal{L}_{\text{target}} + w_{\text{temp}}\,\|\theta_s - \theta_{s-1}\|^2$$
  - Warm-started from Strategy 1, refined via Coordinate Descent / Nelder-Mead / SPSA (~40–80 GPU evaluations = ~80–150 ms/scene on iPhone).
  - Protects skin tones along the vectorscope I-line using Apple Vision face detections, minimizes Sliced Wasserstein Distance to target images, prevents shadow/highlight clipping, and enforces temporal continuity across shots.
- **Pros**: Globally optimal tradeoff across competing constraints; outputs clean, editable NLE slider values; works across entire multi-shot videos.
- **Cons**: ~3–5× slower than linear; still relies on mathematical priors unless paired with semantic scene classification.

### Strategy 3: Multimodal LLM / VLM-Guided Grading (No Custom Model Training)
- **How it works**: Pluggable `ColorAdvisorProvider` protocol (supports Gemini, Claude, OpenAI, or local Apple Foundation Models with zero mandatory SDK lock-in).
  - Sends a compact **2×2 / 3×3 JPEG contact sheet** (max 768px wide, tone-mapped for VLM viewing) + **structured telemetry JSON** (color space, HDR headroom, percentiles, darkness tier, face presence, baseline linear grade) + optional target reference / user prompt.
  - Receives structured JSON specifying semantic diagnosis (`sunset`, `nightInterior`, `underwater`, `preserveColorCast`) and bounded `ColorGrade` parameter deltas + human-readable rationale.
  - Supports an optional 1-pass "Render-and-Refine" critique loop and enforces strict deterministic clamping guardrails + offline fallback.
- **Pros**: Understands *semantic and artistic intent* (won't neutralize a sunset or turn a moody night scene into daylight); enables natural-language grading.
- **Cons**: Network latency/cost for cloud VLMs; non-deterministic.

### Strategy 4: Additional High-Leverage Pro Strategies
- **4A. Optimal Transport 3D LUT Synthesis + Primary Decomposition**:
  - Uses Sliced Optimal Transport (Iterative Distribution Transfer) in Oklab to generate a smooth, regularized 33³ (or 17³) `.cube` 3D LUT matching a target reference image.
  - Decomposes global tone/color into editable primary sliders first, storing only the residual chromatic look in the 3D LUT — giving users both instant Hollywood reference matching and live editable sliders.
- **4B. On-Device Apple Vision Semantic Priors (Zero Custom Models)**:
  - Uses built-in `VNClassifyImageRequest` + `VNDetectFaceRectanglesRequest` on keyframes to classify lighting scenes (`sunset`, `night`, `snow`, `underwater`, `stage`) and locate skin regions, dynamically modulating white-balance strength and low-light recovery tiers (inspired by FlipsiColor's 4 darkness levels).
- **4C. Scene-Aware Hybrid Strategy (Recommended Flagship Default)**:
  1. Auto-detect input color space & HDR/Log metadata $\rightarrow$ DWG/DI working space.
  2. Detect scene cuts on proxies (`SceneCutDetector`).
  3. Extract Vision semantic priors & skin masks per scene.
  4. Warm-start with Linear Fit $\rightarrow$ refine with GPU Iterative Optimizer (weighted by Vision priors) $\rightarrow$ optionally synthesize Optimal Transport residual 3D LUT for target images.
  5. Apply intra-scene temporal smoothing (Savitzky-Golay / EMA, hard-reset at scene cuts).
  6. Optionally layer LLM semantic direction if enabled.

| Strategy | Speed (1 min 4K clip) | Peak RAM | Offline? | Editable Sliders? | Reference Match | Semantic Awareness |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **1. Linear Analytical** | ~0.3s | < 25 MB | Yes | Yes (100%) | Good | Low |
| **2. Iterative GPU** | ~1.0–2.5s | < 40 MB | Yes | Yes (100%) | Very Good | Medium (Vision faces) |
| **3. LLM-Guided** | ~3–6s | < 30 MB | Optional | Yes (100%) | Excellent (mood) | **Highest** |
| **4A. Optimal Transport LUT** | ~0.8s | < 35 MB | Yes | Primaries + LUT | **Highest (palette)** | Low |
| **4C. Scene-Aware Hybrid** | ~1.5–3s | < 45 MB | Yes | **Yes (100% + LUT)** | **Highest** | **High (Vision)** |

---

## Memory-Efficient 480p–4K Pipeline Architecture

A single uncompressed 4K `rgba16Float` frame is `3840 × 2160 × 8 = 66.3 MB`. Buffering even a handful of 4K frames triggers Jetsam OOM kills on 3–4 GB iPhones. `AutoColorKit` maintains a **flat memory footprint (< 80–120 MB peak even on 4K 10-bit HDR)** regardless of clip length:

1. **Single-Pass Fused Metal Compute Kernel**: Reads Y & CbCr planes (8-bit or 10-bit) directly via `CVMetalTextureCache`, executes IDT $\rightarrow$ DWG/DI Grade $\rightarrow$ Tetrahedral 3D LUT $\rightarrow$ Tone/Gamut Map $\rightarrow$ ODT entirely in GPU registers, and writes directly to the output `CVPixelBufferPool` texture. **Zero intermediate 4K textures are ever allocated.**
2. **Tiny Half-Float Analysis Proxies**: Analysis downscales each sampled frame on GPU to `256×144 rgba16Float` (~294 KB) and immediately releases the 4K source buffer inside `autoreleasepool`.
3. **Bounded In-Flight Backpressure**: `DispatchSemaphore` caps in-flight GPU command buffers (1–2 on low-memory iOS, 3 on macOS) and respects `AVAssetWriterInput.isReadyForMoreMediaData`.
4. **Adaptive `DeviceCapabilityProfile`**: Queries `physicalMemory`, `MTLDevice.recommendedMaxWorkingSetSize`, and `thermalState` to select LUT resolution (`17³` vs `33³`), proxy size, and pool depth automatically.

---

## Proposed Swift Package Structure

```text
color-correction/
├── PLAN.md
├── Package.swift
├── Sources/
│   ├── AutoColorCore/          # Models, DWG/DI/HDR Color Math, .cube LUT I/O, Device Budget
│   ├── AutoColorAnalysis/      # Proxy Extractor, Scene Cut Detector, GPU/vImage Stats, Vision Priors
│   ├── AutoColorStrategies/    # Linear, Iterative GPU, Optimal Transport LUT, LLM, Hybrid
│   ├── AutoColorRender/        # Fused Metal Shaders, Zero-Copy Processor, Exporter, AVVideoCompositing
│   └── AutoColorKit/           # Public Ergonomic Facade API
└── Tests/
    ├── AutoColorCoreTests/
    ├── AutoColorAnalysisTests/
    ├── AutoColorStrategiesTests/
    └── AutoColorRenderTests/
```

### Module Breakdown

#### 1. `AutoColorCore`
- `Models/ColorGrade.swift`: Non-destructive DaVinci-inspired `Sendable, Codable` grade parameters (Exposure, Contrast, Pivot, Temp, Tint, Saturation, Vibrance, Shadows, Highlights, Lift/Gamma/Gain, 3×3 Matrix, optional `LUT3D` + intensity, tone-mapping knee).
- `Models/GradeTimeline.swift`: `SceneSegment`, `GradeKeyframe`, smooth intra-scene interpolation with hard cuts at scene boundaries, `Codable` NLE serialization.
- `Models/ColorSpaceProfile.swift`: `.rec709`, `.displayP3`, `.rec2020HLG`, `.rec2020PQ`, `.appleLog`, `.sonySLog3`, `.arriLogC3`, `.canonLog3`, `.davinciWideGamutIntermediate`, `.acesCG`, plus automatic `CMFormatDescription` detection and `AVVideoColorPropertiesKey` generation.
- `Models/CorrectionTarget.swift`: `.logicalDefaults(AutoPreset)`, `.referenceImage(CGImage)`, `.colorProfile(ColorSpaceProfile, lookLUT: LUT3D?)`, `.creativePrompt(String, referenceImage: CGImage?)`.
- `Math/ColorMath.swift`: Exact `simd_float3` conversions for DWG $\leftrightarrow$ XYZ $\leftrightarrow$ Rec.709/P3/Rec.2020/ACEScg, DaVinci Intermediate OETF/Inverse OETF, PQ (ST 2084), HLG, Apple Log, S-Log3, Oklab, Bradford chromatic adaptation, HDR/SDR tone & gamut mapping, and YCbCr I-line skin-tone distance.
- `LUT/LUT3D.swift`: `.cube` parser & writer (17³ / 33³), CPU tetrahedral interpolation, GPU 3D `MTLTexture` descriptor helper.
- `System/DeviceCapabilityProfile.swift`: Memory/GPU/thermal tiering (`lowMemoryMobile`, `standardMobile`, `desktopPro`).

#### 2. `AutoColorAnalysis`
- `ProxyFrameExtractor.swift`: Strided `AVAssetReader` + GPU Metal downscale to `256×144 rgba16Float` with `autoreleasepool` per frame.
- `SceneCutDetector.swift`: Normalized histogram chi-squared delta + adaptive thresholding + optional Vision feature-print verification.
- `FrameStatisticsAnalyzer.swift`: Luminance/RGB histograms, DI-log percentiles, Oklab moments, Shades-of-Gray illuminant, clipping metrics, 4-tier darkness classifier, HDR headroom metrics.
- `SemanticPriorAnalyzer.swift`: Apple Vision face/skin detection (`VNDetectFaceRectanglesRequest`) + scene lighting classification (`VNClassifyImageRequest`).

#### 3. `AutoColorStrategies`
- `ColorCorrectionStrategy.swift`: Async `Sendable` strategy protocol + `AnalyzedScene` / `StrategyConfiguration` types.
- `LinearFitStrategy.swift`: Analytical closed-form solver + Monge-Kantorovich Linear (MKL) Oklab reference transfer.
- `IterativeOptimizerStrategy.swift`: Linear warm-start + GPU-accelerated perceptual loss optimization (Nelder-Mead / Coordinate Descent / SPSA) with skin-tone, clipping, Sliced Wasserstein, and temporal continuity terms.
- `OptimalTransportLUTStrategy.swift`: Sliced Optimal Transport (Iterative Distribution Transfer) in Oklab $\rightarrow$ 33³/17³ 3D LUT + primary slider decomposition.
- `LLMGuidedStrategy.swift`: Provider-agnostic `ColorAdvisorProvider` protocol + contact-sheet JPEG builder + structured JSON schema parser + safety clamping guardrails + optional 1-pass critique loop + reference OpenAI/Gemini-compatible REST client.
- `HybridAutoStrategy.swift`: Flagship default combining Scene Detection, Vision Semantic Priors, Linear warm-start, GPU Iterative refinement, Optimal Transport residual LUT (when reference provided), and Savitzky-Golay / EMA temporal smoothing.

#### 4. `AutoColorRender`
- `Shaders/ColorPipeline.metal`:
  - `gradeVideoFrame` (fused single-pass 8-bit/10-bit YCbCr & BGRA kernel: IDT $\rightarrow$ Linear DWG / DI Grade $\rightarrow$ Tetrahedral 3D LUT $\rightarrow$ Tone/Gamut Map $\rightarrow$ ODT).
  - `downscaleToProxy` (4K YCbCr/BGRA $\rightarrow$ `256×144 rgba16Float`).
  - `evaluateGradeLoss` (parallel GPU perceptual loss for `IterativeOptimizerStrategy`).
- `MetalGradeProcessor.swift`: `MTLDevice`, pipeline caches, `CVMetalTextureCache`, LUT texture caching, zero-copy `CVPixelBuffer` processing.
- `VideoGradeExporter.swift`: Streaming `AVAssetReader` $\rightarrow$ `MetalGradeProcessor` $\rightarrow$ `AVAssetWriter` with audio passthrough, 10-bit HDR metadata preservation, bounded backpressure, and `AsyncStream<ExportProgress>`.
- `MetalVideoCompositor.swift`: `AVVideoCompositing` implementation with `supportsHDRSourceFrames = true` and `supportsWideColorSourceFrames = true` for real-time scrubbed 4K SDR/HDR playback in `AVPlayer`.

#### 5. `AutoColorKit`
- `AutoColorEngine.swift`: High-level ergonomic API (`analyze(...)`, `makeVideoComposition(...)`, `export(...)`, `exportLUT(...)`) plus full access to lower-level modules.

---

## Phased Implementation Roadmap

1. **Phase 1 — Foundation, DWG/HDR Math & Zero-Copy Metal Pipeline**: `Package.swift`, `AutoColorCore` (models, DWG/DI/HDR/Log color math, `.cube` LUTs, `DeviceCapabilityProfile`), `AutoColorRender` (`ColorPipeline.metal`, `MetalGradeProcessor`, `VideoGradeExporter`).
2. **Phase 2 — Streaming Analysis & Linear / Optimal Transport Strategies**: `AutoColorAnalysis` (`ProxyFrameExtractor`, `SceneCutDetector`, `FrameStatisticsAnalyzer`) + `LinearFitStrategy` + `OptimalTransportLUTStrategy`.
3. **Phase 3 — Iterative GPU Optimizer, Vision Priors & Hybrid Strategy**: `SemanticPriorAnalyzer`, GPU loss kernel, `IterativeOptimizerStrategy`, `HybridAutoStrategy`, temporal smoothing.
4. **Phase 4 — LLM Director & Real-Time NLE Compositor**: `LLMGuidedStrategy` + `ColorAdvisorProvider` + REST adapter + `MetalVideoCompositor` (`AVVideoCompositing`) + `AutoColorEngine` facade.
5. **Phase 5 — Hardening, 4K SDR/HDR Memory Profiling & Full Verification**: End-to-end 480p/1080p/4K SDR & 10-bit HDR tests, `phys_footprint` memory ceiling assertions, `.cube` round-trip validation, and walkthrough report.

---

## Verification Plan

### Automated Tests (`swift test`)
1. **`AutoColorCoreTests`**:
   - Round-trip accuracy for `DWG <-> XYZ <-> Rec.709 / Display P3 / Rec.2020 / ACEScg`, `DaVinci Intermediate`, `PQ (ST 2084)`, `HLG`, `Apple Log`, and `Oklab` ($\Delta E < 10^{-4}$).
   - HDR $\rightarrow$ SDR tone-mapping monotonicity (no inversions, smooth shoulder roll-off) and gamut compression bounds check.
   - `.cube` 3D LUT parsing, serialization, and tetrahedral interpolation accuracy.
   - `GradeTimeline` intra-scene interpolation vs. hard cut boundary behavior.
2. **`AutoColorAnalysisTests`**:
   - Synthetic multi-scene videos generated via `AVAssetWriter` $\rightarrow$ verify `SceneCutDetector` finds cuts within $\pm 1$ frame.
   - Synthetic shifted clips (underexposed, warm/cool cast, HDR speculars) $\rightarrow$ verify histogram percentiles, darkness tiers, and illuminant estimates.
3. **`AutoColorStrategiesTests`**:
   - **Color Recovery**: Apply known exposure + white-balance corruption to a synthetic Macbeth ColorChecker / SMPTE frame, run `LinearFitStrategy`, `IterativeOptimizerStrategy`, and `HybridAutoStrategy`, and verify Oklab $\Delta E$ drops substantially without clipping.
   - **Reference Match**: Match a cool clip to a warm target reference via `OptimalTransportLUTStrategy` and `HybridAutoStrategy`, verifying Wasserstein distance reduction.
   - **Mock LLM Strategy**: Verify contact-sheet generation, structured JSON parsing, safety clamping guardrails, and fallback behavior.
4. **`AutoColorRenderTests` & 4K Memory Ceiling Tests**:
   - Render synthetic **4K (3840×2160) 60-frame SDR & 10-bit HLG HDR** videos through `VideoGradeExporter` while sampling `task_vm_info.phys_footprint`; assert peak memory growth stays under budget (< 120 MB) and output resolution, duration, color attachments, and passthrough audio integrity match.
   - Verify neutral identity grade achieves PSNR > 45 dB.

### Manual Verification (Post-Build)
- Grade real-world 480p–4K SDR, Apple Log, and 10-bit iPhone HDR clips across strategies and inspect scopes/frames.
- Load exported `.cube` LUTs directly into DaVinci Resolve to confirm exact color match.
- Profile 4K export in Xcode Instruments (Allocations + Metal System Trace) on iPhone and Mac to confirm flat heap usage and zero intermediate 4K texture allocations.
