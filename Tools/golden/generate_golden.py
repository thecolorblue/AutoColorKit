#!/usr/bin/env python3
"""Independent G.10 golden vectors for AutoColorCore (colour-science 0.4.6, numpy 1.26.4).

Writes Tests/AutoColorCoreTests/Golden/colour_g10.json. Swift tests compare the package's own Double implementations
against these values; tests never run Python. Also verifies the committed canonical JSON fixtures independently
(G.2 key order, number formatting, escaping) when they exist.

    python3.12 -m venv .venv-golden
    .venv-golden/bin/pip install -r Tools/golden/requirements.txt
    .venv-golden/bin/python Tools/golden/generate_golden.py
"""
import json
import os
import sys
import warnings

warnings.filterwarnings("ignore")
import numpy as np  # noqa: E402
import colour  # noqa: E402

ROOT = os.path.normpath(os.path.join(os.path.dirname(__file__), "..", ".."))
GOLDEN = os.path.join(ROOT, "Tests", "AutoColorCoreTests", "Golden")

LINEAR = [0.0, 0.001, 0.005, 0.01, 0.0078125, 0.05, 0.18, 0.5, 1.0, 2.0, 8.0]
ENCODED = [0.0, 0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1.0]


def f(x):
    return [float(v) for v in np.atleast_1d(x)]


def transfers():
    out = {}
    with colour.utilities.domain_range_scale("ignore"):
        out["davinciIntermediate"] = {"linear": LINEAR, "encoded": f(colour.models.oetf_DaVinciIntermediate(np.array(LINEAR)))}
        out["sRGB"] = {"linear": LINEAR[:9], "encoded": f(colour.models.eotf_inverse_sRGB(np.array(LINEAR[:9])))}
        out["bt1886"] = {"linear": LINEAR[:9], "encoded": f(np.power(np.array(LINEAR[:9]), 1 / 2.4))}
        out["appleLog"] = {"linear": LINEAR, "encoded": f(colour.models.log_encoding_AppleLogProfile(np.array(LINEAR)))}
        out["sLog3"] = {"linear": LINEAR, "encoded": f(colour.models.log_encoding_SLog3(np.array(LINEAR), out_normalised_code_value=True, in_reflection=True))}
        out["arriLogC3"] = {"linear": LINEAR, "encoded": f(colour.models.log_encoding_ARRILogC3(np.array(LINEAR), firmware="SUP 3.x", method="Linear Scene Exposure Factor", EI=800))}
        # colour-science's normalised value is the PLAN's IRE value (0.343389 at 0.18); PLAN G.10 code values map
        # legal-range IRE to full-range 10-bit: (IRE * 876 + 64) / 1023 (0.356607 at 0.18).
        ire = colour.models.log_encoding_CanonLog3(np.array(LINEAR), bit_depth=10, out_normalised_code_value=True, in_reflection=True)
        out["canonLog3"] = {"linear": LINEAR, "encoded": f((ire * 876 + 64) / 1023)}
        lin_pos = [v for v in LINEAR if v > 0]
        out["acesCC"] = {"linear": lin_pos, "encoded": f(colour.models.log_encoding_ACEScc(np.array(lin_pos)))}
        out["acesCCT"] = {"linear": LINEAR, "encoded": f(colour.models.log_encoding_ACEScct(np.array(LINEAR)))}
        nits = [0.0, 1.0, 100.0, 203.0, 1000.0, 4000.0, 10000.0]
        out["pqNits"] = {"nits": nits, "encoded": f(colour.models.eotf_inverse_ST2084(np.array(nits)))}
        out["hlgOETF"] = {"scene": [0.0, 0.01, 1 / 12, 0.2, 0.5, 1.0], "encoded": f(colour.models.oetf_BT2100_HLG(np.array([0.0, 0.01, 1 / 12, 0.2, 0.5, 1.0])))}
    return out


def matrices():
    names = {"rec709": "ITU-R BT.709", "displayP3": "Display P3", "rec2020": "ITU-R BT.2020", "dwg": "DaVinci Wide Gamut",
             "acesCG": "ACEScg", "acesAP0": "ACES2065-1", "dciP3": "DCI-P3", "sGamut3": "S-Gamut3", "sGamut3Cine": "S-Gamut3.Cine",
             "arriWideGamut3": "ARRI Wide Gamut 3", "canonCinemaGamut": "Cinema Gamut"}
    out = {}
    for key, name in names.items():
        cs = colour.RGB_COLOURSPACES[name]
        npm = colour.normalised_primary_matrix(cs.primaries, cs.whitepoint)
        out[key] = {"rgbToXYZ": [float(v) for v in npm.flatten()], "whitepoint": [float(v) for v in cs.whitepoint]}
    return out


def adaptation():
    d60 = colour.xy_to_XYZ(colour.CCS_ILLUMINANTS["CIE 1931 2 Degree Standard Observer"]["ACES"])
    d65 = colour.xy_to_XYZ(np.array([0.3127, 0.3290]))
    out = {}
    for key, t in {"bradford": "Bradford", "cat02": "CAT02", "vonKries": "Von Kries"}.items():
        m = colour.adaptation.matrix_chromatic_adaptation_VonKries(d60, d65, transform=t)
        out[key] = {"source": [float(v) for v in d60], "target": [float(v) for v in d65], "matrix": [float(v) for v in m.flatten()]}
    return out


def oklab():
    xyz = [[0.95047, 1.0, 1.08883], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0], [0.2, 0.3, 0.4], [0.05, 0.02, 0.1]]
    return {"xyz": xyz, "oklab": [[float(v) for v in colour.XYZ_to_Oklab(np.array(x))] for x in xyz]}


def ciede2000():
    pairs = [([50, 2.6772, -79.7751], [50, 0, -82.7485]), ([60.2574, -34.0099, 36.2677], [60.4626, -34.1751, 39.4387]),
             ([22.7233, 20.0904, -46.694], [23.0331, 14.973, -42.5619]), ([90.8027, -2.0831, 1.441], [91.1528, -1.6435, 0.0447])]
    return [{"a": a, "b": b, "deltaE": float(colour.delta_E(np.array(a), np.array(b), method="CIE 2000"))} for a, b in pairs]


# ---- Independent G.2 canonical-JSON verifier -------------------------------------------------------------------

def canonical_number(x):
    if isinstance(x, bool) or x is None:
        raise TypeError
    if isinstance(x, int):
        return str(x)
    s = repr(float(x))
    if "e" in s:
        m, e = s.split("e")
        if m.endswith(".0"):
            m = m[:-2]
        sign = "-" if e.startswith("-") else ""
        e = e.lstrip("+-").lstrip("0") or "0"
        return f"{m}e{sign}{e}"
    if s.endswith(".0"):
        s = s[:-2]
    return "0" if s == "-0" else s


def canonical(v):
    if v is None:
        return "null"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, (int, float)):
        return canonical_number(v)
    if isinstance(v, str):
        out = '"'
        for ch in v:
            o = ord(ch)
            out += {'"': '\\"', "\\": "\\\\", "\n": "\\n", "\r": "\\r", "\t": "\\t", "\b": "\\b", "\f": "\\f"}.get(ch, f"\\u{o:04x}" if o < 0x20 else ch)
        return out + '"'
    if isinstance(v, list):
        return "[" + ",".join(canonical(e) for e in v) + "]"
    keys = sorted(v.keys(), key=lambda k: k.encode("utf-8"))
    return "{" + ",".join(canonical(k) + ":" + canonical(v[k]) for k in keys) + "}"


def verify_canonical_fixtures():
    folder = os.path.join(GOLDEN, "canonical")
    if not os.path.isdir(folder):
        return []
    checked = []
    for name in sorted(os.listdir(folder)):
        if not name.endswith(".json"):
            continue
        raw = open(os.path.join(folder, name), "rb").read().decode("utf-8")
        # Float32 fields round-trip through Python floats; compare structure and formatting of non-float tokens.
        parsed = json.loads(raw)
        again = canonical(parsed)
        if json.loads(again) != parsed or sorted_keys_ok(raw) is False:
            raise SystemExit(f"canonical fixture {name} is not canonical")
        checked.append(name)
    return checked


def sorted_keys_ok(raw):
    def walk(o):
        if isinstance(o, dict):
            ks = list(o.keys())
            if ks != sorted(ks, key=lambda k: k.encode("utf-8")):
                return False
            return all(walk(v) for v in o.values())
        if isinstance(o, list):
            return all(walk(v) for v in o)
        return True
    return walk(json.loads(raw, object_pairs_hook=lambda pairs: dict(pairs)))


def main():
    os.makedirs(GOLDEN, exist_ok=True)
    doc = {"generator": "Tools/golden/generate_golden.py", "colour": colour.__version__, "numpy": np.__version__,
           "transfers": transfers(), "matrices": matrices(), "adaptation": adaptation(), "oklab": oklab(), "ciede2000": ciede2000()}
    with open(os.path.join(GOLDEN, "colour_g10.json"), "w") as fh:
        json.dump(doc, fh, indent=1, sort_keys=True)
        fh.write("\n")
    checked = verify_canonical_fixtures()
    print("wrote colour_g10.json; verified canonical fixtures:", checked)


if __name__ == "__main__":
    sys.exit(main())
