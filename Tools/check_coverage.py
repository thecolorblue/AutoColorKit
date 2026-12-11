#!/usr/bin/env python3
"""Enforce >= 80% line coverage per library module (PLAN H.6).

Usage:
    swift test --enable-code-coverage
    python3 Tools/check_coverage.py "$(swift test --show-codecov-path)"

Metal shader sources are not part of llvm-cov's Swift report and are excluded automatically.
The `autocolor` executable target is a CLI, not a library module, and is excluded.
"""
import collections
import json
import sys

THRESHOLD = 80.0
LIBRARIES = {"AutoColorCore", "AutoColorRender", "AutoColorAnalysis", "AutoColorStrategies", "AutoColorKit"}


def main(path: str) -> int:
    with open(path) as fh:
        data = json.load(fh)
    modules = collections.defaultdict(lambda: [0, 0])
    for f in data["data"][0]["files"]:
        name = f["filename"]
        if "/Sources/" not in name:
            continue
        module = name.split("/Sources/")[1].split("/")[0]
        if module not in LIBRARIES:
            continue
        lines = f["summary"]["lines"]
        modules[module][0] += lines["covered"]
        modules[module][1] += lines["count"]
    failed = False
    for module in sorted(LIBRARIES):
        covered, total = modules.get(module, [0, 0])
        pct = 100.0 * covered / total if total else 0.0
        status = "ok" if pct >= THRESHOLD else "FAIL"
        failed |= pct < THRESHOLD
        print(f"{module:22s} {pct:6.1f}%  ({covered}/{total})  {status}")
    return 1 if failed else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    sys.exit(main(sys.argv[1]))
