# Look L3 report — stateless GPU application

| Gate | Result | Evidence |
|---|---|---|
| `look_apply` uber-kernel in the single `AutoColor.metal`, op types as `[[function_constant]]`s (≤ 16 slots), shared per-op functions with the pipeline kernels | **pass** | `AutoColor.metal` §3; pipeline kernels call the same `primary_grade_di`, `a6_tone_map`, `a6_desaturate_negative`, `tetra`, `read_ycbcr` |
| `LookCompiler.compile` analytic / `.bakedLUT` / `.hybrid` selection (>16 slots, >2 sampled, sampled blends → baked; HDR + LUTs → hybrid) | **pass** | `LookGPUTests.strategies` |
| `CompiledLook` immutable `Sendable` handle; `updating(look:)` reuses PSO + LUT buffers with a fresh uniform buffer; structure / payload changes → `nil` | **pass** | `LookGPUTests.updating` |
| GPU vs `Look.evaluate` parity for every L1/L2 (and L4) case, analytic and baked strategies | **pass (F.1 2e-3)** | `LookGPUTests.analyticParity` (45 cases), `.bakedParity` |
| Both B.1 library-loading paths | **pass** | source-compiled library in all tests; precompiled `default.metallib` from `xcodebuild` in `LookGPUTests.precompiledLibrary` |
| `LookRenderer.encode` for `MTLTexture` and `CVPixelBuffer` (BGRA8, RGBA16F, RGBA32F, 8/10-bit 4:2:0 & 4:2:2 video/full range, attachments, strict mode); caller-owned cache/command buffer, never commits | **pass** | `LookGPUTests.pixelBuffers` |
| `CIImage.applying(_:)` via `CIImageProcessorKernel` matches `MTLTexture` path | **pass (< 4e-3)** | `LookGPUTests.coreImageParity` |
| `HDRStatistics` measure → merge (`maxCLL`, `maxFALL`, histogram), H.4 256-thread reduction | **pass** | `LookGPUTests.hdrStatistics` |
| `AVVideoComposition.grading(asset:device:lookForTime:)` via `MetalVideoCompositor`, pass-through on `nil` | **pass** | `CompositionTests.grading` |
| Randomized-order parallel compile/render determinism | **pass** | `LookGPUTests.parallelStatelessness` |

Zero-allocation note: the `MTLTexture` path passes textures individually (no Swift heap allocation); the `CVPixelBuffer`
path must create CoreVideo texture wrappers and retains them with one small array until completion. An Instruments
allocation trace on device is listed as deferrable in `Docs/verification-status.md`.
