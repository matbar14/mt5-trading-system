#!/usr/bin/env python3
"""Transfer entropy from tick volume to the next price move.

TE(V -> R) = sum p(y, z) * log( p(z | y, x) / p(z | y) )

    x = volume-change state at bar t
    y = return state at bar t
    z = return state at bar t+1

It answers exactly one question: how many bits does the volume process add about
the next move beyond what the previous move already tells. Estimated on a
causal rolling window, it becomes a filter: trade only where the flow carries
information.

Usage: transfer_entropy.py <csv> <point> <agg> [window]
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
from forward_info import rolling_atr  # noqa: E402


def load_all(path, point):
    raw = path.read_text().splitlines()
    rows = [x.split(";") for x in raw[1:] if x.count(";") >= 6]
    a = np.array([[float(v) for v in r[1:7]] for r in rows])
    times = [r[0] for r in rows]
    return a[:, 1], a[:, 2], a[:, 3], a[:, 4], a[:, 5], point, times


def agg(x, n, how="last"):
    m = len(x) // n * n
    x = x[:m].reshape(-1, n)
    return {"last": x[:, -1], "max": x.max(axis=1), "min": x.min(axis=1),
            "sum": x.sum(axis=1)}[how]


def bucket3(v):
    """Three-state bucket by the sign and the median absolute size."""
    med = np.nanmedian(np.abs(v[np.isfinite(v)]))
    b = np.where(v > med, 2, np.where(v < -med, 0, 1)).astype(np.int8)
    return b


def rolling_counts(idx, ncell, win, n):
    """Window counts for every cell index (n x ncell cumulative differences)."""
    out = np.zeros((ncell, n), dtype=np.float64)
    for cell in range(ncell):
        hits = (idx == cell).astype(np.float64)
        cs = np.concatenate([[0.0], np.cumsum(hits)])
        out[cell, 1:] = cs[1:] - cs[:-1]
    return out


def cumulative(idx, ncell):
    """c[k, i] = number of occurrences of cell k in bars [0, i)."""
    c = np.zeros((ncell, len(idx) + 1), dtype=np.float64)
    for cell in range(ncell):
        c[cell, 1:] = np.cumsum((idx == cell).astype(np.float64))
    return c


def window(c, win, n):
    return c[:, win:] - c[:, :-win] if c.shape[1] > win else None


def main():
    path = Path(sys.argv[1])
    point = float(sys.argv[2])
    agg_n = int(sys.argv[3])
    win = int(sys.argv[4]) if len(sys.argv) > 4 else 300

    h, l, c, vol, spread, point, times = load_all(path, point)
    h = agg(h, agg_n, "max"); l = agg(l, agg_n, "min")
    c = agg(c, agg_n); vol = agg(vol, agg_n, "sum"); spread = agg(spread, agg_n, "last")
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    year = np.array([int(t[:4]) for t in times[::agg_n][:n]])

    r = np.zeros(n); r[1:] = np.diff(c) / np.maximum(atr_[1:], 1e-12)
    dv = np.zeros(n); dv[1:] = np.diff(vol) / np.maximum(vol[:-1], 1.0)
    r1 = np.zeros(n); r1[:-1] = r[1:]                       # next move
    ix = bucket3(dv); iy = bucket3(r); iz = bucket3(r1)
    valid = np.isfinite(r) & np.isfinite(dv) & (atr_ > 0)

    # joint and marginal cell indices
    xyz = ((ix.astype(int) * 3 + iy) * 3 + iz)
    yz = iy.astype(int) * 3 + iz
    xy = ix.astype(int) * 3 + iy
    yy = iy.astype(int)
    zz = iz.astype(int)
    Cxyz, Cyz, Cxy, Cy, Cz = (cumulative(a, k) for a, k in
                              ((xyz, 27), (yz, 9), (xy, 9), (yy, 3), (zz, 3)))

    def diff(C, k):
        return C[:, win:] - C[:, :-win]

    Pxyz, Pyz, Pxy, Py, Pz = (diff(Cxyz, 27), diff(Cyz, 9), diff(Cxy, 9),
                              diff(Cy, 3), diff(Cz, 3))
    tot = Py.sum(axis=0)
    tew = np.zeros_like(tot)
    with np.errstate(divide="ignore", invalid="ignore"):
        for a in range(27):
            x, y, z = a // 9, (a // 3) % 3, a % 3
            pxyz = Pxyz[a] / tot
            pyz = Pyz[y * 3 + z] / tot
            pxy = Pxy[x * 3 + y] / tot
            py = Py[y] / tot
            # TE = sum p(x,y,z) log( p(z|y,x) p(y) / (p(z|y) p(x,y)) )
            term = pxyz * (np.log(np.maximum(pxyz, 1e-12)) + np.log(np.maximum(py, 1e-12))
                           - np.log(np.maximum(pyz, 1e-12)) - np.log(np.maximum(pxy, 1e-12)))
            tew += np.nan_to_num(term)
    te = np.full(n, np.nan)
    te[win - 1:] = np.where(tot > 0, tew, np.nan)

    tr = valid & np.isin(year, [2022, 2023]) & np.isfinite(te)
    te_q = np.nanquantile(te[tr], [1 / 3, 2 / 3]) if np.isfinite(te[valid]).any() else [0, 0]
    tb = np.digitize(te, te_q)
    print(f"\n=== {path.name} agg={agg_n} win={win}  TE terciles={np.round(te_q, 4)} "
          f"median={np.nanmedian(te[valid]):.4f}")

    fwd = np.full(n, np.nan)
    fwd[:-6] = c[6:] - c[:-6]
    print(f"{'TE tercile':>11} {'n_te':>7} {'|r|_te':>7} {'mu_te':>8} {'t_te':>6} {'hit%':>6}")
    for b in range(3):
        m = valid & np.isfinite(fwd) & np.isin(year, [2024, 2025, 2026]) & (tb == b)
        if m.sum() < 200:
            continue
        x = fwd[m] / atr_[m]
        se = x.std(ddof=1) / np.sqrt(len(x))
        print(f"{b:>11} {m.sum():>7d} {np.abs(x).mean():>7.3f} {x.mean():>+8.4f} "
              f"{x.mean() / se:>+6.1f} {(x > 0).mean() * 100:>6.1f}")

    # ---- breakout barrier race filtered by TE tercile ----
    m20 = 24
    tp, sl, mb, cost = 2.5, 0.8, 72, 0.10
    hi_n = np.full(n, np.nan); lo_n = np.full(n, np.nan)
    for i in range(m20, n):
        hi_n[i] = h[i - m20:i].max(); lo_n[i] = l[i - m20:i].min()
    res = {}
    for i in range(m20 + 1, n - mb - 1):
        if not valid[i] or not np.isfinite(hi_n[i]) or not np.isfinite(te[i]):
            continue
        side = 1 if c[i] > hi_n[i] else (-1 if c[i] < lo_n[i] else 0)
        if side == 0:
            continue
        a = atr_[i]
        up = c[i] + side * tp * a; dn = c[i] - side * sl * a
        out = 0.0
        for j in range(i + 1, min(i + mb + 1, n)):
            if side > 0:
                if h[j] >= up: out = tp; break
                if l[j] <= dn: out = -sl; break
            else:
                if l[j] <= up: out = tp; break
                if h[j] >= dn: out = -sl; break
        res.setdefault((tb[i], int(year[i])), []).append(out)

    print("\n-- breakout race by TE tercile, net of cost 0.10 ATR")
    print(f"{'TE':>4} {'2024':>20} {'2025':>20} {'2026':>20}")
    for b in range(3):
        cells = []
        for y in (2024, 2025, 2026):
            arr = np.array(res.get((b, y), []))
            if len(arr) < 40:
                cells.append(f"{'—':>20}")
                continue
            e = arr.mean(); se = arr.std(ddof=1) / np.sqrt(len(arr))
            cells.append(f"n={len(arr):<4d} {e - cost:+.3f} t{e / se:+5.1f}")
        print(f"{b:>4} " + " ".join(cells))


if __name__ == "__main__":
    main()
