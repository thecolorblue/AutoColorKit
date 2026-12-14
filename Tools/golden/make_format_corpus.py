#!/usr/bin/env python3
"""Generates the interchange-format golden corpus under Tests/AutoColorCoreTests/Golden/formats.

Stdlib only. Every file encodes the same reference transform so tests can check values:
  f(r, g, b) = (0.9 r + 0.05, g, b^2)    (3D formats; 1D formats use the per-channel part)
"""
import json, os, struct, sys, zlib

OUT = os.path.join(os.path.dirname(__file__), "..", "..", "Tests", "AutoColorCoreTests", "Golden", "formats")


def f(r, g, b):
    return (0.9 * r + 0.05, g, b * b)


def fmt(x):
    s = repr(float(x))
    return s[:-2] if s.endswith(".0") else s


def write(name, text, mode="w"):
    with open(os.path.join(OUT, name), mode) as fh:
        fh.write(text)


def cube3d(n):
    lines = []
    for b in range(n):
        for g in range(n):
            for r in range(n):
                lines.append(" ".join(fmt(v) for v in f(r / (n - 1), g / (n - 1), b / (n - 1))))
    return lines


def main():
    os.makedirs(OUT, exist_ok=True)
    n = 5
    write("reference.cube", "# reference transform\r\nTITLE \"reference\"\r\nLUT_3D_SIZE 5\r\n\r\n" + "\r\n".join(cube3d(n)) + "\r\n")
    ramp = [i / 15 for i in range(16)]
    write("ramp1d.cube", "LUT_1D_SIZE 16\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n" +
          "\n".join(" ".join(fmt(v) for v in (0.9 * x + 0.05, x, x * x)) for x in ramp) + "\n")
    # Combined Resolve cube: a linear 1D shaper over [0,2] (x -> x/2), then a 3D LUT computing f(2u).
    lines = ["TITLE \"combined\"", "LUT_1D_SIZE 2", "LUT_1D_INPUT_RANGE 0 2", "LUT_3D_SIZE 5", "LUT_3D_INPUT_RANGE 0 1",
             "0 0 0", "1 1 1"]
    for b in range(n):
        for g in range(n):
            for r in range(n):
                u = [r / (n - 1), g / (n - 1), b / (n - 1)]
                lines.append(" ".join(fmt(v) for v in f(*(2 * x for x in u))))
    write("combined.cube", "\n".join(lines) + "\n")

    cc = """<?xml version="1.0" encoding="UTF-8"?>
<ColorCorrection id="shot_010">
  <Description>golden</Description>
  <SOPNode><Slope>1.1 1.0 0.9</Slope><Offset>0.01 0 -0.01</Offset><Power>1 1.2 0.8</Power></SOPNode>
  <SatNode><Saturation>0.85</Saturation></SatNode>
</ColorCorrection>
"""
    write("sample.cc", cc)
    body = cc.split("\n", 1)[1]
    write("sample.ccc", '<?xml version="1.0"?>\n<ColorCorrectionCollection xmlns="urn:ASC:CDL:v1.01">\n' + body +
          body.replace("shot_010", "shot_020").replace("0.85", "1.2") + "</ColorCorrectionCollection>\n")
    write("sample.cdl", '<?xml version="1.0"?>\n<ColorDecisionList xmlns="urn:ASC:CDL:v1.01">\n<ColorDecision>\n' + body +
          "</ColorDecision>\n</ColorDecisionList>\n")

    lut3 = []
    for r in range(2):
        for g in range(2):
            for b in range(2):
                lut3.append(" ".join(fmt(v) for v in f(r, g, b)))
    write("sample.clf", f"""<?xml version="1.0" encoding="UTF-8"?>
<ProcessList compCLFversion="3" id="golden-clf" name="golden">
  <Description>every supported node</Description>
  <Matrix inBitDepth="32f" outBitDepth="32f"><Array dim="3 3">0.5 0 0 0 0.5 0 0 0 0.5</Array></Matrix>
  <Range inBitDepth="32f" outBitDepth="32f"><minInValue>0</minInValue><maxInValue>0.5</maxInValue><minOutValue>0</minOutValue><maxOutValue>1</maxOutValue></Range>
  <Exponent inBitDepth="32f" outBitDepth="32f" style="basicMirrorFwd"><ExponentParams exponent="2"/></Exponent>
  <Exponent inBitDepth="32f" outBitDepth="32f" style="basicMirrorRev"><ExponentParams exponent="2"/></Exponent>
  <Log inBitDepth="32f" outBitDepth="32f" style="log2"/>
  <Log inBitDepth="32f" outBitDepth="32f" style="antiLog2"/>
  <ASC_CDL inBitDepth="32f" outBitDepth="32f" style="FwdNoClamp"><SOPNode><Slope>1 1 1</Slope><Offset>0 0 0</Offset><Power>1 1 1</Power></SOPNode><SatNode><Saturation>1</Saturation></SatNode></ASC_CDL>
  <LUT1D inBitDepth="32f" outBitDepth="32f"><Array dim="2 1">0 1</Array></LUT1D>
  <LUT3D inBitDepth="32f" outBitDepth="32f" interpolation="trilinear"><Array dim="2 2 2 3">
{chr(10).join(lut3)}
  </Array></LUT3D>
</ProcessList>
""")
    write("sample.ctf", open(os.path.join(OUT, "sample.clf")).read().replace('compCLFversion="3"', 'version="1.3"'))

    write("sample.spi1d", "Version 1\nFrom 0.0 1.0\nLength 16\nComponents 3\n{\n" +
          "\n".join("    " + " ".join(fmt(v) for v in (0.9 * x + 0.05, x, x * x)) for x in ramp) + "\n}\n")
    spi3 = ["SPILUT 1.0", "3 3", "5 5 5"]
    for r in range(n):
        for g in range(n):
            for b in range(n):
                spi3.append(f"{r} {g} {b} " + " ".join(fmt(v) for v in f(r / 4, g / 4, b / 4)))
    write("sample.spi3d", "\n".join(spi3) + "\n")

    tdl = [" ".join(str(round(i * 1023 / 4)) for i in range(n))]
    for r in range(n):
        for g in range(n):
            for b in range(n):
                tdl.append(" ".join(str(round(min(max(v, 0), 1) * 4095)) for v in f(r / 4, g / 4, b / 4)))
    write("sample.3dl", "\n".join(tdl) + "\n")

    csp = ["CSPLUTV100", "3D", "", "BEGIN METADATA", "golden csp", "END METADATA", ""]
    for _ in range(3):
        csp += ["3", "0 0.5 1", "0 0.5 1"]
    csp += ["", "5 5 5"] + cube3d(n)
    write("sample.csp", "\n".join(csp) + "\n")

    acv = struct.pack(">HH", 4, 4)
    curves = [[(0, 0), (64, 96), (255, 255)], [(0, 10), (255, 245)], [(0, 0), (255, 255)], [(0, 0), (128, 100), (255, 255)]]
    for c in curves:
        acv += struct.pack(">H", len(c))
        for x, y in c:
            acv += struct.pack(">HH", y, x)
    write("sample.acv", acv, "wb")

    # Level-2 HaldCLUT (4³ cube in an 8×8 image), 16-bit RGB PNG, applying f.
    level, side = 2, 8
    size = level * level
    raw = b""
    for y in range(side):
        raw += b"\x00"
        for x in range(side):
            i = y * side + x
            r, g, b = i % size, (i // size) % size, i // (size * size)
            vals = f(r / (size - 1), g / (size - 1), b / (size - 1))
            raw += b"".join(struct.pack(">H", round(min(max(v, 0), 1) * 65535)) for v in vals)

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 16, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
    write("sample_hald.png", png, "wb")

    hdr = {"JSONInfo": {"HDR10plusProfile": "B", "Version": "1.0"},
           "SceneInfo": [
               {"SceneId": 0, "SceneFrameIndex": 0, "SequenceFrameIndex": 0, "NumberOfWindows": 1,
                "TargetedSystemDisplayMaximumLuminance": 400,
                "LuminanceParameters": {"MaxScl": [10000, 9000, 8000]},
                "BezierCurveData": {"Anchors": [102, 205, 307, 410, 512, 614, 717, 819, 922], "KneePointX": 0, "KneePointY": 0}},
               {"SceneId": 0, "SceneFrameIndex": 1, "SequenceFrameIndex": 1, "NumberOfWindows": 1,
                "TargetedSystemDisplayMaximumLuminance": 400,
                "LuminanceParameters": {"MaxScl": [10000, 9000, 8000]},
                "BezierCurveData": {"Anchors": [102, 205, 307, 410, 512, 614, 717, 819, 922], "KneePointX": 0, "KneePointY": 0}},
               {"SceneId": 1, "SceneFrameIndex": 0, "SequenceFrameIndex": 2, "NumberOfWindows": 1,
                "TargetedSystemDisplayMaximumLuminance": 600,
                "LuminanceParameters": {"MaxScl": [40000, 40000, 40000]},
                "BezierCurveData": {"Anchors": [300, 500, 650, 760, 850, 920, 970], "KneePointX": 400, "KneePointY": 600}}],
           "SceneInfoSummary": {"SceneFirstFrameIndex": [0, 2], "SceneFrameNumbers": [2, 5]}}
    write("sample_hdr10plus.json", json.dumps(hdr, indent=1, sort_keys=True) + "\n")
    print("wrote corpus to", os.path.normpath(OUT))


if __name__ == "__main__":
    sys.exit(main())
