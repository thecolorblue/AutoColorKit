# Look L4 report — extended tone mapping, P1–P3 formats, hybrid compilation, hardening

| Gate | Result | Evidence |
|---|---|---|
| New cases `.log`, `.bt2390EETF`, `.bt2446MethodA`, `.hdr10PlusBezier`, soft gamut compression: CPU evaluate, GPU slot, Codable tag, inversion rule, export rule | **pass** | `ToneMappingOperators.swift`; `LookGPUTests.analyticParity` (extended ops); `LookModelTests.codableRoundTrip`; CLF `Log` node export; other tone maps bake on export |
| `Look.outputTransform(…, options:)` accepts interchange-only operators and soft gamut mapping; `OutputConfiguration` unchanged | **pass** | `PipelineBridges.swift` |
| Hybrid compile strategy | **pass** | `LookGPUTests.strategies` |
| P1 formats: CLF / CTF (Matrix, LUT1D, LUT3D, Range, Log, Exponent, ASC_CDL; creative ops baked into an embedded LUT3D), `.spi1d`, `.spi3d` | **pass** | goldens `sample.clf/.ctf/.spi1d/.spi3d`; `LookFormatTests.clf`, `.roundTrip` |
| P2 formats: `.3dl` (bit-depth auto-detect), `.csp` (pre-LUT shaper), `.acv` (natural cubic spline), HaldCLUT PNG/TIFF (16-bit, quantization reported) | **pass** | goldens `sample.3dl/.csp/.acv/sample_hald.png`; `LookFormatTests` |
| P3: HDR10+ JSON → per-scene `LookSet` with frame ranges (import-only) | **pass** | `sample_hdr10plus.json`; `LookFormatTests.hdr10plus` |
| Golden corpus for every format, round trips, malformed-input fuzzing (typed errors, never crash) | **pass** | `Tests/AutoColorCoreTests/Golden/formats/`; `LookFormatTests.fuzz` |
| Randomized-order parallel statelessness tests | **pass** | `LookGPUTests.parallelStatelessness` |
| Statelessness lint scoped to `*/Look/**` | **pass** | `python3 Tools/lint_statelessness.py` → `OK (20 files)` |
