# Look L2 report — P0 importers/exporters, pure manipulation, CLI look input

| Gate | Result | Evidence |
|---|---|---|
| `LookImporter` (`importLook`, `importLookSet`, `importChain`, `detectFormat`, `Data` + `URL`), `ImportResult` with warnings | **pass** | `LookImporter.swift`; `LookFormatTests` |
| `.cube`: 1D, 3D, combined 1D+3D, `LUT_1D/3D_INPUT_RANGE`, `DOMAIN_MIN/MAX`, CRLF/comments, line-numbered errors | **pass** | goldens `reference.cube`, `ramp1d.cube`, `combined.cube`; `LookFormatTests.fuzz` (line 3 error) |
| 65³ `.cube` parse < 100 ms | **pass (40 ms)** | `LookFormatTests.largeCubePerformance` (optimized library build) |
| CDL `.cdl` / `.cc` / `.ccc` → `LookSet` | **pass** | goldens `sample.cc/.ccc/.cdl`; `LookFormatTests.cdl` |
| `LookExporter` + `fidelity(of:as:)`: `.look.json` exact, `.cube` exact for single LUT else baked (+ shaper warning), CDL exact or `fitCDL` | **pass** | `LookFormatTests.fidelityRules`, `.cdl`, `.roundTrip` |
| Manipulation: `intensity`, `Look.mix`, `inverted` (analytic + numerical, error reported), `retargeted`, `Look.difference` (ΔE ITP, ΔE 2000), `withCDL`, `adjusting(exposure:)`, `replacingOperation` | **pass** | `LookManipulationTests`; CIEDE2000 Sharma vectors + colour-science goldens |
| CLI `--look-file` (+ `--look-space`, `autocolor convert`) through `Look.pipelineUserLUT`, bake error printed | **pass** | `Sources/autocolor/main.swift`; manual run |
| Golden files, round trips, fuzz seeds for P0 formats | **pass** | `Tools/golden/make_format_corpus.py` → `Tests/AutoColorCoreTests/Golden/formats/`; fuzz: 60 deterministic mutations per golden (SplitMix64 `0xF022_0001`) |
