# Phase 3 report — Vision priors, exact refinement, related shots, full-resolution validation

| Gate | Result | Evidence |
|---|---|---|
| `VisionSemanticAnalyzer`: orientation-rotated exact box-filtered sample, D.4 5-step skin mask, label mapping, `visionRevision` | **pass** (SD-4) | `VisionTests` (13 tests); wired into `VideoAnalyzer` / `Statistics` |
| Evaluation over all 36,864 proxy pixels and all shadow weighted samples (weighted RMS gradient), through `CPURenderPipeline` incl. user/residual LUTs | **pass** | `KeyframeEvaluator.swift` (deterministic chunk-parallel reductions) |
| `L_skin` (w 1.2, gated) and `L_ref` (w 2.0; `L_exposure`/`L_neutral` zero with a reference) | **pass** | `IterativeRefinement.swift`; `SolverIntegrationTests.skinError/referenceMatching` |
| Optional 11th coordinate `userLUTIntensity` in refinement and smoothing | **pass** | `OptimizationCoordinate.active` |
| G.6 related-shot matching (group-median targets, budget 61, exposure/temp/tint) | **pass** | `SolverIntegrationTests.relatedShots` |
| `FullResValidator` (exact clipping, Laplacian MAD ratio, intent with frozen evidence, exposure slope, transition endpoints/midpoints); export/playback validation-only | **pass** | `FullResValidator.swift`; `ValidationTests.fullResolution` |
| G.8 fallback: remove residual → smoothed baseline → identity; identity failing with a user LUT → `.validationFailed` | **pass** | `HybridColorStrategy.validate/requireIdentity` |
| F.2 fixtures 1 (−2 EV / +1.5 EV, 10000 K), 2 (low-light noise ≤ 2×), 3 (night/colored light low limits), 4 (HDR specular [800,1000] nits) | **pass** | `StrategyTests`, `FixtureSuiteTests.lowLightNoisy/hdrSpecular` |
| Fixture 6 rerun with skin enabled | **pass** | skin term active whenever `skinMaskConfidence > 0`; fixture 6 passes |
| H.3 rejection before side effects | **pass** | complete-output LUT solving rejected before analysis work |
| SD-2 / F.1 order stability | **pass** (2026-12-12) | was 9.58% with plain G.6; with restarts and a 200 budget both orders reach loss 0.0172930 (README decision 25) |
