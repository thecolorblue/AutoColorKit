# Phase 5 report — hardening, performance benchmarks, final verification

Date: 2026-12-11 · Host: `Docs/environment.md` (M1 Max, 64 GB)

## Gates

| Gate | Result | Evidence |
|---|---|---|
| Full suite | **pass** | 209 tests in 50 suites, no known issues (SD-1 and SD-2 resolved) |
| ≥ 80% line coverage per library module | **pass** | Core 90.6%, Analysis 95.8%, Strategies 95.5%, Render 83.4%, Kit 92.5% |
| F.2 fixture 7 — 1080p 60 s plateau ≤ 25 MB, spill cleanup | **pass** | export footprint growth after warm-up **5.9 MB**, peak 265 MB; spill directory removed (`AUTOCOLOR_LONG_TESTS=1`) |
| Real-footage memory (IMG_0909.MOV, 1080p HLG, 602 frames) | **pass** | peak footprint **185 MB** (was 20.6 GB before per-frame autorelease pools were added to decode/render/analysis loops) |
| Cancellation / temp-file cleanup | **pass** | proxy/record stores delete owned files on close/deinit (tests); exporter removes partial output on error/cancel |
| Timeline / LUT round trips | **pass** | canonical fixtures, `PipelineTests`, `ValidationTests` |
| iOS 17 / macOS 14 builds | **pass** | `xcodebuild` BUILD SUCCEEDED |

## Benchmarks (reported separately from correctness gates; host numbers)

| Benchmark | Measured | Target |
|---|---|---|
| 65³ `.cube` parse | 40 ms | < 100 ms |
| `LookCompiler.compile` (analytic, CinematicLook + output transform, warm Metal cache) | 0.25 ms | < 50 ms |
| `CompiledLook.updating(look:)` | 0.012 ms | < 1 ms |
| 4K RGBA16F `LookRenderer.encode` (GPU time, 10 ops incl. Oklab creative ops) | 28.7 ms | — (≤ 33 ms asserted) |
| Streaming PSNR vs CPU reference (HEVC Main10, 320×180) | SDR 44.6 dB, HLG 45.8 dB | ≥ 40 dB asserted |
| IMG_0909.MOV analysis (Vision, exact 36,864-pixel solver) | 36.6 s | — |
| IMG_0909.MOV export incl. full-resolution validation | 34.1 s (602 frames) | — |

## Deferred

iPhone runtime numbers, Instruments zero-allocation trace, Metal System Trace, EDR visual review, Resolve/OCIO cross-tool
check, real-footage aesthetic review, and 10/30-minute / 4K long runs — see `Docs/verification-status.md`.
