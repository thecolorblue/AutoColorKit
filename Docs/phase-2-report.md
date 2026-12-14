# Phase 2 report — analysis conformance, reference matching, Sliced-OT residual LUTs

| Gate | Result | Evidence |
|---|---|---|
| `EventDetector`, `FrameFeature`, `DetectedEvents`, `ShotLayout`, `KeyframeSelector` narrowed to `package` (H.5) | **pass** | `EventDetector.swift` |
| Bounded streaming detector (≤ 64 features buffered) equal to the offline state machine | **pass** | `StreamingDetectorTests.equivalence` |
| True `.fastStrided` (0.5 s samples + frame-by-frame bracket re-decode when d ≥ 0.35) | **implemented** | `VideoAnalyzer.pass1`; `fastStridedMode` diagnostic reports bracket count |
| CPU Double exact area-weighted box filter for canonical 256×144 proxies and 64×36 features | **pass** | `BoxFilter.swift`; `StreamingDetectorTests.boxFilter` |
| Full-res 4-channel `channelDI` and `headroomLog2` (`[-16,16]`, 256 bins), `emptyStatistic` | **pass** | `Statistics.swift` |
| `ProxyStore` persists `index.json`; disk-backed `AnalysisRecordStore` (JSONL + LE UInt64 index, ≤ 2 pages, LRU, idempotent close, deinit cleanup) | **pass** | `AnalysisTests.records` |
| `inputChromaSiting` / `firstPTS` in `AnalyzedScene` and provenance; 100k-shot / 1M-keyframe caps | **pass** | `Stores.swift`, `Timeline.swift` |
| Cyclic Jacobi, Oklab MK transfer, G.6 512-sample 20-sweep projection | **pass** | `ReferenceMatchingTests` vs NumPy oracle `Golden/solver_goldens.json` |
| G.7 Sliced-OT residual LUT (seed, 4096 samples, 20×64 directions, RBF σ 0.04, 3 Jacobi passes λ 0.15, 1% clamp rule, deterministic UUID) | **pass** | `ReferenceMatchingTests` (exact LUT match to oracle at 1e-6) |
| Independent Python Double conformance oracle | **pass** | `Tools/conformance/generate_solver_goldens.py` |
| F.2 fixture 5 (cuts/flash/dissolve) | **pass** | `FixtureSuiteTests.cutsFlashDissolveRamp`: cuts 40/100/165/210, 0 false cuts, dissolve 120–136, flash 70–71 |
| F.2 fixture 6 (reference ≥ 40% reduction) | **pass** | `SolverIntegrationTests.referenceMatching`; `ReferenceMatchingTests` sliced-Wasserstein |
| F.2 fixture 7 (1080p 60 s plateau ≤ 25 MB, spill cleanup) | **pass** (growth 5.9 MB, spill cleaned) | `FixtureSuiteTests.longAssetMemory` (opt-in `AUTOCOLOR_LONG_TESTS=1`) |
| H.2 fresh-process export / invalidation | **pass** | `PipelineTests.endToEnd`, `ValidationTests` (stale residual → `.staleResidualLUT`, missing evidence, tampered hash) |
