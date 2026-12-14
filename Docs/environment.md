# Environment (H.6)

```
ProductName:		macOS
ProductVersion:		26.6.2
BuildVersion:		25G83
Xcode 26.4.1
Build version 17E202
swift-driver version: 1.148.6 Apple Swift version 6.3.1 (swiftlang-6.3.1.1.2 clang-2100.0.123.102)
GPU: Apple M1 Max
RAM: 64 GB (DeviceBudget tier: high)
```

Encoders verified on host by tests/exports: HEVC Main10 (x420), HEVC 8-bit (BGRA), ProRes 422 (64RGBAHalf).

## v1.5 additions (2026-12-11)

- Golden generator: Python 3.12.16 venv with `colour-science==0.4.6`, `numpy==1.26.4` (`Tools/golden/requirements.txt`).
- Solver oracle: NumPy (`Tools/conformance/requirements.txt`).
- Vision: `VNClassifyImageRequest` revision 2 (1303 identifiers), `VNDetectFaceLandmarksRequestRevision3`.
- Library targets build with `-O` in debug configuration (Package.swift `libraryFlags`) so the canonical CPU Double solver
  (36,864 pixels per evaluation) runs at practical speed under `swift test`.
- Encoders verified additionally: ProRes 4444 path compiled; HLG HEVC Main10 export in `StreamingPSNRTests`.
