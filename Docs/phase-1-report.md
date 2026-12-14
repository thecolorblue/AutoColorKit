# Phase 1 report — contracts, independent math verification, streaming prototype

Date: 2026-12-11 · Host: `Docs/environment.md` (M1 Max, 64 GB, tier *high*)

| Gate (PLAN H.6 / UPDATES P1) | Result | Evidence |
|---|---|---|
| Public B/G/H declarations compile from ordinary imports (no `@_exported`) | **pass** | `PublicClientCompilationTests` (Kit tests, plain imports) |
| Canonical JSON (G.2/H.5): typed tree, UTF-8 key order, `null` optionals, number normalization, NaN/Inf rejected; strict decoding | **pass** | `CanonicalJSON.swift`; fixtures `Golden/canonical/{identity,two-shot,dissolve,manifest}.json`, independently re-verified by `Tools/golden/generate_golden.py` |
| G.10 independent math vectors (colour-science 0.4.6 / numpy 1.26.4 pinned) | **pass** (SD-1, SD-6 documented) | `Golden/colour_g10.json`; `GoldenTests` (transfers, matrices, adaptation, Oklab, CIEDE2000) |
| H.2 schemas: `ValidationEvidence`, `ResidualProvenance`, full `TimelineProvenance`, G.3 fingerprint, H.4 deterministic UUID; coverage, caps, 1:1 residual maps | **pass** | `Provenance.swift`, `Timeline.swift`; `TimelineTests`, `ValidationTests` |
| F.1 Core / Metal / LUT / code-value tolerances | **pass** | `MetalParityTests` (≤ 2e-3), 10-bit code values within 1 |
| H.3/H.4 LUT rules: `.completeOutputTransform` CPU + GPU, `.reject` throws, OOD counters, `save` refuses differing bytes | **pass** | `RenderPipeline.swift`, `AutoColor.metal`, `LUTAssetStore.swift` |
| Shader refactor: shared per-op functions, one `.metal` file; C.2 chroma fix (nearest-fetch → dequantize → bilinear), ties-away rounding | **pass** | `AutoColor.metal` §1–2; code-value test |
| `CapacityController` (exactly-once permits, cancellable acquisition, pre/post-submit ownership, duplicate-callback defense) | **pass** | `InfrastructureTests` |
| `VideoFrameSource` / `AVAssetFrameSource` / `SyntheticFrameSource`; repeated/regressing PTS rejected | **pass** | `InfrastructureTests.frameSources` |
| `HDRStatistics` GPU reductions; `MaxCLLPolicy.twoPass` | **pass** | `LookGPUTests.hdrStatistics`; exporter two-pass path |
| C.3 exporter: `VTCopyVideoEncoderList`, multi-track audio + `passthroughOrAAC`, clean aperture / PAR propagation | **pass** | `VideoGradeExporter.swift` |
| Decoded SDR + HDR streaming fixture with correct timing/tags; PSNR vs CPU reference | **pass** | `StreamingPSNRTests`: SDR 44.6 dB, HLG 45.8 dB (HEVC Main10, 320×180) |
| Measured 4K host budget | **recorded** | 4K RGBA16F look apply 28.7 ms GPU (`LookBenchmarkTests`); 1080p export ≈ 19 fps incl. full-res validation (IMG_0909, see phase-5) |

Unavailable hardware paths: iPhone runtime (deferred, `Docs/verification-status.md`).
