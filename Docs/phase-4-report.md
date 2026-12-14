# Phase 4 report — semantic advisor, NLE playback compositor, minimum-OS builds

| Gate | Result | Evidence |
|---|---|---|
| H.3 advisor renderer: Rec.709 linear, A.6 100/100, sRGB, C.2 8-bit, JPEG q 0.80 no metadata; 4×2 contact sheets, 2×1 critique sheets | **pass** | `AdvisorImageRendererTests` |
| `RESTColorAdvisor`: HTTPS only, 10 s total timeout, 0 retries, 64 KiB cap, cancellation propagation, strict response validation, no credential logging | **pass** | `RESTColorAdvisorTests` (URLProtocol mock) |
| Advisor wired into `HybridColorStrategy`: sequential per-shot guidance, prior blending, clamped deltas on the refinement start, 1-pass critique when mean L > 0.5; failures fall back offline with diagnostics | **pass** | `SolverIntegrationTests.advisor` |
| `MetalVideoCompositor` + `GradeCompositionInstruction` (private serial queue, HDR/wide-color sources, x420/BGRA/RGBAh, `finishCancelledRequest`) | **pass** | `CompositionTests` |
| `makeVideoComposition(asset:timeline:config:)` with the same validation as export; non-file assets rejected | **pass** | `CompositionTests.playbackMatchesExportPath` |
| Playback vs export F.1 parity ≤ 1e-4 | **pass** | same test (max diff ≤ 1e-4) |
| `autocolor` explicit imports | **pass** | `Sources/autocolor/main.swift` |
| iOS 17.0 / macOS 14.0 `xcodebuild` | **pass** | `BUILD SUCCEEDED` for `generic/platform=iOS` (IPHONEOS_DEPLOYMENT_TARGET=17.0) and `platform=macOS` (MACOSX_DEPLOYMENT_TARGET=14.0) |
