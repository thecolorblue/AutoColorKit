# Specification defects (PLAN H.6)

Contradictions found while implementing PLAN.md. Each entry lists the conflicting clauses, a minimal
reproduction, and how the affected gate is reported. Numerical defaults were not changed to make tests pass.

## SD-1 — HLG 4000-nit system gamma anchor disagrees with the G.1 formula

- **G.1:** `resolvedHLGGamma = clamp(1.2 + 0.42*log10(peakNits/1000), 1, 1.5)`.
- **G.10 anchors:** "HLG at 4000 nits peak (γ `1.452906`) = `108.182`/`580.798`/`4000.000` nits".
- **Reproduction:** `1.2 + 0.42*log10(4) = 1.4528652` (also the BT.2100 value), differing from `1.452906` by `4.1e-5`,
  far above the `1e-6` anchor tolerance.
- **Decision:** the G.1 formula is implemented (it is the normative algorithm and matches BT.2100). The γ anchor is
  kept as a `withKnownIssue` assertion in `TransferFunctionTests.hlg4000`; the nits anchors are checked to 0.1% relative.
- **Gate status:** failed for the literal γ anchor; nits within 0.1%.

## SD-2 — F.1 evaluation-order stability exceeds 5% on the −2 EV chart

- **F.1:** Strategy-2 forward vs. reversed coordinate order: `|L1−L2|/max(L1,1e-4) <= 0.05`.
- **G.6:** "If the gate fails, report a specification/solver failure; do not autonomously remove a parameter."
- **Reproduction:** `RefinementTests.orderStability` (G.10 chart × 2⁻², both evidence confidences 1, SDR bypass output,
  budget 80): forward loss `0.019106`, reversed `0.020937` → 9.6% relative difference. The absolute difference
  (`0.0018`) is small, and both solutions pass the F.2 exposure gate. The residual coupling is between
  exposure/contrast/shadows and lift/gamma, which the plan anticipated.
- **Decision:** reported, not fixed. The test asserts the absolute loss difference stays below `0.01` and records
  the F.1 limit as a known issue.
- **Gate status:** failed (Phase 3 "Solutions are stable to evaluation order").

## SD-3 — E.1 WB fit vs. mean-normalized illuminant

- **E.1:** normalize `e /= mean(e)` and then fit `M_wb(temp,tint)*e ≈ (1,1,1)`.
- A Bradford CAT does not rescale luminance by `1/mean(e)`, so for a non-neutral `e` the exact source white is not a zero
  of the residual. The fit stays directionally correct but is biased (see `BaselineTests.whiteBalance`).
- **Decision:** implemented as written. Not a gate failure: the F.2 WB fixture still passes (≤ 0.5× neutral chroma).
