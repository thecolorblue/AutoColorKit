#!/usr/bin/env python3
"""Cross-tool check: apply AutoColorKit-exported .cube / .clf / .cc with OpenColorIO and compare with AutoColorKit.

    .venv-golden/bin/pip install opencolorio
    .venv-golden/bin/python Tools/crosscheck/ocio_crosscheck.py

Reads Tests/AutoColorCoreTests/Golden/crosscheck/{look.cube,look.clf,look.cc,expected.json}. Exit 1 on any mismatch
above the per-file tolerance (tetrahedral LUT interpolation and float32 processing).
"""
import json
import os
import sys

import PyOpenColorIO as ocio

FOLDER = os.path.join(os.path.dirname(__file__), "..", "..", "Tests", "AutoColorCoreTests", "Golden", "crosscheck")
TOL = {"look.cube": 2e-5, "look.clf": 2e-4, "look.cc": 2e-5}


def processor(path):
    cfg = ocio.Config.CreateRaw()
    t = ocio.FileTransform(src=os.path.abspath(path), interpolation=ocio.INTERP_TETRAHEDRAL, direction=ocio.TRANSFORM_DIR_FORWARD)
    if path.endswith(".cc"):
        # AutoColorKit reads/writes ASC CDL with ASC v1.2 clamping; OpenColorIO 2 defaults file CDLs to no-clamp.
        t.setCCCId("shot_010")
        t.setCDLStyle(ocio.CDL_ASC)
    return cfg.getProcessor(t).getDefaultCPUProcessor()


def main():
    expected = json.load(open(os.path.join(FOLDER, "expected.json")))
    probes = expected["probes"]
    ok = True
    for name, tol in TOL.items():
        proc = processor(os.path.join(FOLDER, name))
        worst = 0.0
        for p, e in zip(probes, expected[name]):
            got = proc.applyRGB([float(v) for v in p])
            worst = max(worst, max(abs(g - x) for g, x in zip(got, e)))
        status = "ok" if worst <= tol else "MISMATCH"
        ok &= worst <= tol
        print(f"{name:10s} OpenColorIO {ocio.__version__}: max |Δ| = {worst:.3e} (tolerance {tol:g}) {status}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
