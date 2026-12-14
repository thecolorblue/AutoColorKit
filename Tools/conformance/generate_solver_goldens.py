#!/usr/bin/env python3
"""Independent NumPy (float64) oracle for the AutoColorKit reference-matching solvers.

Writes Tests/AutoColorStrategiesTests/Golden/solver_goldens.json covering:
  * G.6 cyclic Jacobi eigendecomposition of symmetric 3x3 matrices (cross-checked against numpy.linalg.eigh),
  * E.1.3 Oklab Monge-Kantorovich transfer A (+ translation) between two sample sets,
  * G.7 SplitMix64 stream, Box-Muller directions, stratified sample indices,
  * G.7 sliced transport (first direction step, first iteration, full 20 x 64 run),
  * G.7 lattice fitting: Gaussian RBF displacement, 3 Jacobi Laplacian passes, DI table + clamp fraction (size 17).

The implementation follows PLAN.md text, not the Swift source. Inputs are generated here and stored in the JSON,
so Swift tests never need to reproduce Python-side generation. Usage:
    python3 -m venv .venv && .venv/bin/pip install -r Tools/conformance/requirements.txt
    .venv/bin/python Tools/conformance/generate_solver_goldens.py
"""
import json
import math
import os

import numpy as np

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..",
                   "Tests", "AutoColorStrategiesTests", "Golden", "solver_goldens.json")
MASK = (1 << 64) - 1

# ---------------------------------------------------------------- SplitMix64 (G.7)


class SplitMix64:
    def __init__(self, seed):
        self.state = seed & MASK

    def next(self):
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK
        z = self.state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK
        return z ^ (z >> 31)

    def uniform(self):
        return (float(self.next() >> 12) + 0.5) / float(1 << 52)

    def normal_pair(self):
        u1, u2 = self.uniform(), self.uniform()
        r = math.sqrt(-2.0 * math.log(u1))
        return r * math.cos(2.0 * math.pi * u2), r * math.sin(2.0 * math.pi * u2)

    def direction(self):
        a, b = self.normal_pair()
        c, _ = self.normal_pair()
        v = np.array([a, b, c])
        n = math.sqrt(float(np.dot(v, v)))
        return v / n if n > 0 else np.array([1.0, 0.0, 0.0])


# ---------------------------------------------------------------- color math (A.2 DI, A.5 Oklab, DWG)

DI_A, DI_B, DI_C, DI_M = 0.0075, 7.0, 0.07329248, 10.44426855
DI_LIN_CUT, DI_LOG_CUT = 0.00262409, 0.02740668


def encode_di(lin):
    lin = np.asarray(lin, dtype=np.float64)
    safe = np.maximum(lin + DI_A, 1e-300)
    return np.where(lin <= DI_LIN_CUT, lin * DI_M, (np.log2(safe) + DI_B) * DI_C)


def decode_di(v):
    v = np.asarray(v, dtype=np.float64)
    return np.where(v <= DI_LOG_CUT, v / DI_M, np.power(2.0, v / DI_C - DI_B) - DI_A)


M1 = np.array([[0.8189330101, 0.3618667424, -0.1288597137],
               [0.0329845436, 0.9293118715, 0.0361456387],
               [0.0482003018, 0.2643662691, 0.6338517070]])
M2 = np.array([[0.2104542553, 0.7936177850, -0.0040720468],
               [1.9779984951, -2.4285922050, 0.4505937099],
               [0.0259040371, 0.7827717662, -0.8086757660]])
DWG_TO_XYZ = np.array([[0.70062239, 0.14877482, 0.10105872],
                       [0.27411851, 0.87363190, -0.14775041],
                       [-0.09896291, -0.13789533, 1.32591599]])
XYZ_TO_DWG = np.array([[1.51667204, -0.28147805, -0.14696363],
                       [-0.46491710, 1.25142378, 0.17488461],
                       [0.06484905, 0.10913934, 0.76141462]])
DWG_TO_LMS = M1 @ DWG_TO_XYZ
LMS_TO_DWG = XYZ_TO_DWG @ np.linalg.inv(M1)
M2_INV = np.linalg.inv(M2)


def oklab_from_dwg(rgb):
    lms = np.asarray(rgb) @ DWG_TO_LMS.T
    return np.cbrt(lms) @ M2.T


def oklab_to_dwg(lab):
    c = np.asarray(lab) @ M2_INV.T
    return (c * c * c) @ LMS_TO_DWG.T


# ---------------------------------------------------------------- G.6 Jacobi + E.1.3 Monge-Kantorovich

JACOBI_SWEEPS, JACOBI_SKIP, EIG_FLOOR = 32, 1e-12, 1e-8


def jacobi(m):
    a = 0.5 * (np.array(m, dtype=np.float64) + np.array(m, dtype=np.float64).T)
    v = np.eye(3)
    for _ in range(JACOBI_SWEEPS):
        for p, q in ((0, 1), (0, 2), (1, 2)):
            apq = a[p, q]
            if abs(apq) < JACOBI_SKIP:
                continue
            tau = (a[q, q] - a[p, p]) / (2.0 * apq)
            t = (1.0 if tau >= 0 else -1.0) / (abs(tau) + math.sqrt(1.0 + tau * tau))
            c = 1.0 / math.sqrt(1.0 + t * t)
            s = t * c
            j = np.eye(3)
            j[p, p] = c
            j[q, q] = c
            j[p, q] = s
            j[q, p] = -s
            a = j.T @ a @ j
            a[p, q] = a[q, p] = 0.0
            v = v @ j
    diag = np.diag(a).copy()
    order = sorted(range(3), key=lambda i: (diag[i], i))
    return diag[order], v[:, order]


def sym_fn(m, f):
    w, v = jacobi(m)
    w = np.maximum(w, EIG_FLOOR)
    return v @ np.diag([f(x) for x in w]) @ v.T


def moments(samples):
    x = np.asarray(samples)
    mu = x.mean(axis=0)
    d = x - mu
    return mu, d.T @ d / len(x)


def mk_transfer(src, ref):
    mu_s, cov_s = moments(src)
    mu_r, cov_r = moments(ref)
    reg = 1e-4 * np.eye(3)
    s_half = sym_fn(cov_s + reg, math.sqrt)
    s_inv_half = sym_fn(cov_s + reg, lambda x: 1.0 / math.sqrt(x))
    inner = sym_fn(s_half @ (cov_r + reg) @ s_half, math.sqrt)
    a = s_inv_half @ inner @ s_inv_half
    return a, mu_r - a @ mu_s, cov_s + reg, cov_r + reg


# ---------------------------------------------------------------- G.7 sliced OT + lattice

SEED = 0x5A17C0107E570001
N_SAMPLES, ITERS, DIRS, STEP, SIGMA, LAMBDA, PASSES = 4096, 20, 64, 0.25, 0.04, 0.15, 3


def stratified_indices(count, pixel_count):
    return [min(int(math.floor((i + 0.5) * pixel_count / count)), pixel_count - 1) for i in range(count)]


def directions(n):
    rng = SplitMix64(SEED)
    return np.array([rng.direction() for _ in range(n)])


def transport(x0, y, dirs):
    x = x0.copy()
    for d in dirs:
        px = x @ d
        py = np.sort(y @ d)
        order = np.argsort(px, kind="stable")  # ties by original index
        target = np.empty_like(px)
        target[order] = py
        x = x + STEP * (target - px)[:, None] * d[None, :]
    return x


def lattice(x0, moved, n):
    disp = moved - x0
    grid = np.arange(n) / (n - 1)
    b, g, r = np.meshgrid(grid, grid, grid, indexing="ij")  # R fastest when flattened in C order
    di = np.stack([r.ravel(), g.ravel(), b.ravel()], axis=1)
    idx = np.stack(np.meshgrid(np.arange(n), np.arange(n), np.arange(n), indexing="ij"), axis=-1).reshape(-1, 3)
    boundary = np.any((idx == 0) | (idx == n - 1), axis=1)
    z = oklab_from_dwg(decode_di(di))
    field = np.zeros_like(di)
    for k in np.nonzero(~boundary)[0]:
        w = np.exp(-np.sum((z[k] - x0) ** 2, axis=1) / (2 * SIGMA * SIGMA))
        tot = w.sum()
        field[k] = 0.0 if tot < 1e-12 else (w[:, None] * disp).sum(axis=0) / tot
    f = field.reshape(n, n, n, 3)  # [b, g, r]
    for _ in range(PASSES):
        nxt = f.copy()
        nb = (f[:-2, 1:-1, 1:-1] + f[2:, 1:-1, 1:-1] + f[1:-1, :-2, 1:-1] + f[1:-1, 2:, 1:-1]
              + f[1:-1, 1:-1, :-2] + f[1:-1, 1:-1, 2:])
        nxt[1:-1, 1:-1, 1:-1] = (1 - LAMBDA) * f[1:-1, 1:-1, 1:-1] + LAMBDA * nb / 6.0
        f = nxt
    out = encode_di(oklab_to_dwg(z + f.reshape(-1, 3)))
    clipped = np.clip(out, 0.0, 1.0)
    changed = np.any(clipped != out, axis=1) & ~boundary
    table = np.where(boundary[:, None], di, clipped)
    return table, float(changed.sum()) / len(table)


# ---------------------------------------------------------------- fixtures


def rows(a):
    return [[float(v) for v in r] for r in np.asarray(a)]


def jacobi_cases():
    mats = [
        [[4.0, 1.0, 0.0], [1.0, 3.0, 0.0], [0.0, 0.0, 2.0]],
        [[2.0, -1.0, 0.5], [-1.0, 2.0, -1.0], [0.5, -1.0, 2.0]],
        [[1e-3, 2e-4, -1e-4], [2e-4, 5e-4, 3e-5], [-1e-4, 3e-5, 2e-4]],
        [[3.0, 0.0, 0.0], [0.0, 3.0, 0.0], [0.0, 0.0, 1.0]],
    ]
    out = []
    for m in mats:
        w, v = jacobi(m)
        ref = np.linalg.eigh(np.array(m))[0]
        assert np.allclose(w, ref, atol=1e-12), (w, ref)
        assert np.allclose(np.array(m) @ v, v * w, atol=1e-12)
        out.append({"matrix": m, "eigenvalues": [float(x) for x in w], "eigenvectorColumns": rows(v.T)})
    return out


def mk_case():
    rng = SplitMix64(0x0000_2026_AC01_0006)
    src = np.array([[0.3 + 0.4 * rng.uniform(), 0.1 * (rng.uniform() - 0.5), 0.08 * (rng.uniform() - 0.5)]
                    for _ in range(64)])
    ref = np.array([[0.45 + 0.3 * rng.uniform(), 0.02 + 0.12 * (rng.uniform() - 0.5), -0.03 + 0.05 * (rng.uniform() - 0.5)]
                    for _ in range(48)])
    a, t, cs, cr = mk_transfer(src, ref)
    assert np.allclose(a @ cs @ a.T, cr, atol=1e-12)
    return {"source": rows(src), "reference": rows(ref), "matrix": rows(a), "translation": [float(x) for x in t]}


def sliced_ot_case():
    rng = SplitMix64(0x0000_2026_AC01_0007)
    src = np.array([[0.02 + 0.6 * rng.uniform() for _ in range(3)] for _ in range(600)])
    ref = np.array([[(0.02 + 0.6 * rng.uniform()) * k for k in (1.25, 1.0, 0.8)] for _ in range(500)])
    si, ri = stratified_indices(N_SAMPLES, len(src)), stratified_indices(N_SAMPLES, len(ref))
    x0, y = oklab_from_dwg(src[si]), oklab_from_dwg(ref[ri])
    dirs = directions(ITERS * DIRS)
    step1 = transport(x0, y, dirs[:1])
    iter1 = transport(x0, y, dirs[:DIRS])
    moved = transport(x0, y, dirs)
    table, clamp = lattice(x0, moved, 17)
    stride = 7
    nodes = list(range(0, len(table), stride))
    rng_check = SplitMix64(SEED)
    return {
        "source": rows(src), "reference": rows(ref), "lutSize": 17,
        "splitmixFirstOutputs": [str(rng_check.next()) for _ in range(4)],
        "sourceIndices": si, "referenceIndices": ri,
        "directions": rows(dirs[:8]),
        "firstStepDisplacement": rows((step1 - x0)[:32]),
        "firstIterationDisplacement": rows((iter1 - x0)[:32]),
        "finalDisplacement": rows((moved - x0)[:32]),
        "finalDisplacementMean": [float(v) for v in (moved - x0).mean(axis=0)],
        "tableStride": stride, "tableNodes": rows(table[nodes]),
        "clampedFraction": clamp,
    }


def main():
    data = {
        "generator": "Tools/conformance/generate_solver_goldens.py",
        "numpy": np.__version__,
        "jacobi": jacobi_cases(),
        "mongeKantorovich": mk_case(),
        "slicedOT": sliced_ot_case(),
    }
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w") as fh:
        json.dump(data, fh, indent=1, sort_keys=True)
        fh.write("\n")
    print("wrote", os.path.normpath(OUT))


if __name__ == "__main__":
    main()
