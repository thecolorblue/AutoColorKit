# Look L1 report — ColorSpace, canonical Look, `.look.json`, pipeline bridges

Date: 2026-12-11 · Host: see `Docs/environment.md`

| Gate | Result | Evidence |
|---|---|---|
| Shared color science extended in pipeline files (AP0, DCI-P3, custom chromaticities, ACEScc/ACEScct, gamma, Bradford/CAT02/von Kries, range conversion) | **pass** | `ColorSpaces.swift`, `TransferFunctions.swift`; `ColorSpaceTests`, `GoldenTests` (colour-science 0.4.6, 1e-6) |
| `ColorSpace` presets + `ColorSpaceProfile` / `CGColorSpace` / `CVImageBuffer` bridges | **pass** | `ColorSpaceTests.bridges` |
| Dynamic-range conversions never implicit (`.toneMappingRequired`) | **pass** | `ColorSpaceTests.toneMappingRequired` |
| `Look` / `LookSet` / `ColorOperation` value types (`Sendable, Hashable, Codable`) | **pass** | `Look.swift`, `ColorOperation.swift` |
| `evaluate` dispatches every op to shared Core math (no duplicated A.x math under `Look/`) | **pass** | `LookEvaluation.swift` calls `PrimaryGrade`, `Transfer`, `ColorMatrices`, `LUT3D.sample`, `OutputTransform.toneMapDWG/desaturateNegative`, `Oklab` |
| `then` / `simplified` / `validate` / `baked` | **pass** | `LookModelTests` |
| `.look.json`: tagged ops, base64 LUT payloads, canonical bytes, strict decoding (unknown keys/ops, schemaVersion) | **pass** | `LookModelTests.codableRoundTrip/strictDecoding`; committed fixtures `Tests/AutoColorCoreTests/Golden/look/*.look.json` |
| Every case: CPU evaluate, Codable round trip, invertibility behavior, export fidelity rule | **pass** | `LookModelTests.everyOpFinite`, `LookManipulationTests.inversion`, `LookFormatTests.fidelityRules` |
| **Bridge parity (blocking)**: `timeline.look(at:).evaluate` vs `CPURenderPipeline` at keyframes, mid-dissolve and boundaries, with/without user LUT, SDR/HLG/PQ/bypass outputs | **pass (≤ 1e-6)** | `BridgeParityTests.parity` (identity, two-shot, dissolve fixtures) |
| `pipelineUserLUT` size 17/33, placement/H.3 rules, resampling error reported | **pass** | `BridgeParityTests.pipelineUserLUT` |
| Statelessness (manual review in L1) | **pass** | no `static var`, singletons or caches under `Look/` (now also enforced by `Tools/lint_statelessness.py`) |

Decisions: see README "v1.5 decisions" (transfer-curve representation, `.clamp`/`.gamutMap` additions, working-space
conventions, CinematicLook hue bands).
