#!/usr/bin/env python3
"""Statelessness lint for the Look interchange layer (UPDATES.md §0.1, L4).

Scans Swift sources under the given directories (default: Sources/AutoColorCore/Look Sources/AutoColorRender/Look)
and fails on: `static var`, `nonisolated(unsafe)`, `shared` / `default` singleton accessors, stored actors or classes
used as caches, and `NSCache`. `static let` constants are allowed. Exit status 1 lists every violation with file:line.
"""
import os
import re
import sys

RULES = [
    (re.compile(r"\bstatic\s+var\b"), "static var (mutable global state)"),
    # Stored class vars only; computed overrides (`class var x: T { … }`) hold no state.
    (re.compile(r"\bclass\s+var\b(?![^=]*\{)"), "class var (mutable global state)"),
    (re.compile(r"nonisolated\s*\(\s*unsafe\s*\)"), "nonisolated(unsafe)"),
    (re.compile(r"\bstatic\s+(let|var)\s+(shared|default|instance|current)\b"), "singleton accessor"),
    (re.compile(r"\bNSCache\b"), "NSCache"),
    (re.compile(r"^\s*(public\s+|package\s+|private\s+|fileprivate\s+|internal\s+)?actor\s+\w+"), "actor (stateful owner) in the Look layer"),
    (re.compile(r"\b(var|let)\s+\w*[cC]ache\w*\s*[:=]\s*\[?"), "stored cache"),
]

ALLOW = re.compile(r"//\s*lint:allow")


def scan(path):
    out = []
    with open(path, encoding="utf-8") as fh:
        in_block = False
        for n, line in enumerate(fh, 1):
            stripped = line.strip()
            if in_block:
                if "*/" in stripped:
                    in_block = False
                continue
            if stripped.startswith("/*"):
                in_block = "*/" not in stripped
                continue
            code = line.split("//", 1)[0]
            if ALLOW.search(line):
                continue
            for rx, why in RULES:
                if rx.search(code):
                    out.append(f"{path}:{n}: {why}: {stripped}")
    return out


def main(argv):
    dirs = argv[1:] or ["Sources/AutoColorCore/Look", "Sources/AutoColorRender/Look"]
    violations, files = [], 0
    for d in dirs:
        for root, _, names in os.walk(d):
            for name in sorted(names):
                if name.endswith(".swift"):
                    files += 1
                    violations += scan(os.path.join(root, name))
    if violations:
        print("\n".join(violations))
        print(f"statelessness lint: {len(violations)} violation(s) in {files} file(s)")
        return 1
    print(f"statelessness lint: OK ({files} files)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
