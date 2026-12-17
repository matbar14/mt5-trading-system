#!/usr/bin/env python3
"""Entropy of tick volume: the second information channel.

On FX and CFD there is no traded volume, only tick count, so the only volume
process available is the tick series. This script asks three questions about it,
always out of sample (train 2022-2023, test 2024-2026):

  1. does the Renyi permutation entropy of tick volume H_v separate the forward
     move size, i.e. is it a tradability filter?
  2. does it separate the forward direction, alone or together with price
     entropy H_p?
  3. does it improve the barrier race of the range-breakout entries?

Usage: vol_entropy.py <csv> <point> <agg> <h> [tp] [sl] [maxbars]
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
from forward_info import rolling_atr, renyi_entropy  # noqa: E402


def load_all(path, point):
    raw = path.read_text().splitlines()
    rows = [x.split(";") for x in raw[1:] if x.count(";") >= 6]
    a = np.array([[float(v) for v in r[1:7]] for r in rows])
    times = [r[0] for r in rows]
    return (a[:, 0], a[:, 1], a[:, 2], a[:, 3], a[:, 4] * point, a[:, 3 + 1], times)


def agg(x, n, how="last"):
    m = len(x) // n * n
    x = x[:m].reshape(-1, n)
    return {"last": x[:, -1], "max": x.max(axis=1), "min": x.min(axis=1),
            "sum": x.sum(axis=1)}[how]


def vol_patterns(v):
    """Ordinal pattern of three consecutive tick-volume values."""
    a, b, d = v[:-2], v[1:-1], v[2:]
    p = np.zeros(len(v) - 2, dtype=np.int8)
    up_ab, up_bd, up_ad = a <= b, b <= d, a <= d
    p[up_ab & up_bd] = 0
    p[up_ab & ~up_bd & up_ad] = 1
    p[up_ab & ~up_bd & ~up_ad] = 4
    p[~up_ab & up_ad] = 2
    p[~up_ab & ~up_ad & up_bd] = 3
    p[~up_ab & ~up_ad & ~up_bd] = 5
    return p


def main():
    path = Path(sys.argv[1])
    point = float(sys.argv[2])
    agg_n = int(sys.argv[3])
    hz = int(sys.argv[4])
    tp = float(sys.argv[5]) if len(sys.argv) > 5 else 1.5
    sl = float(sys.argv[6]) if len(sys.argv) > 6 else 0.8
    mb = int(sys.argv[7]) if len(sys.argv) > 7 else 24
    cost_override = float(sys.argv[8]) if len(sys.argv) > 8 else None

    o, h, l, c, spread, vol, times = load_all(path, point)
    o = agg(o, agg_n); h = agg(h, agg_n, "max"); l = agg(l, agg_n, "min")
    c = agg(c, agg_n); vol = agg(vol, agg_n, "sum")
    spread = agg(spread, agg_n, "last")
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    hv_raw = renyi_entropy(vol_patterns(vol), 25, 0.5)   # length n-2, aligned to bar i+2
    hp_raw = renyi_entropy(vol_patterns(c), 25, 0.5)
    hv = np.full(n, np.nan)
    hp = np.full(n, np.nan)
    hv[2:] = hv_raw
    hp[2:] = hp_raw
    year = np.array([int(t[:4]) for t in times[::agg_n][:n]])

    fwd = np.full(n, np.nan)
    fwd[:-hz] = c[hz:] - c[:-hz]
    ok = np.isfinite(hv) & np.isfinite(hp) & np.isfinite(fwd) & (atr_ > 0)
    tr = ok & np.isin(year, [2022, 2023])
    te = ok & np.isin(year, [2024, 2025, 2026])
    cost = cost_override if cost_override is not None else np.nanmean(spread[te] / atr_[te])
    print(f"\n=== {path.name} agg={agg_n} h={hz}  bars={n}  cost/ATR={cost:.3f}")

    vq = np.quantile(hv[tr], [1 / 3, 2 / 3])
    pq = np.quantile(hp[tr], [1 / 3, 2 / 3])
    vb = np.digitize(hv, vq)
    pb = np.digitize(hp, pq)
    amp = np.abs(fwd) / atr_

    print(f"Hv terciles={np.round(vq, 3)}  Hp terciles={np.round(pq, 3)}")

    print("\n-- forward |move| and direction by volume-entropy tercile")
    print(f"{'cell':>10} {'n_tr':>7} {'n_te':>7} {'|r|_tr':>7} {'|r|_te':>7} {'mu_tr':>8} {'mu_te':>8} {'hit%':>6}")
    for v in range(3):
        a = tr & (vb == v)
        b = te & (vb == v)
        if a.sum() < 300:
            continue
        mu_tr = (fwd[a] / atr_[a]).mean()
        mu_te = (fwd[b] / atr_[b]).mean()
        hit = (np.sign(mu_tr) * (fwd[b] / atr_[b]) > 0).mean() * 100
        print(f"{'Hv=' + str(v):>10} {a.sum():>7d} {b.sum():>7d} {amp[a].mean():>7.3f} "
              f"{amp[b].mean():>7.3f} {mu_tr:>+8.4f} {mu_te:>+8.4f} {hit:>6.1f}")

    print("\n-- joint cells (price entropy x volume entropy): |move| and mean")
    print(f"{'cell':>12} {'n_te':>7} {'|r|_te':>7} {'mu_tr':>8} {'mu_te':>8} {'t_te':>6} {'hit%':>6}")
    for v in range(3):
        for p in range(3):
            a = tr & (vb == v) & (pb == p)
            b = te & (vb == v) & (pb == p)
            if a.sum() < 300 or b.sum() < 200:
                continue
            xa = fwd[a] / atr_[a]
            xb = fwd[b] / atr_[b]
            mu_tr, mu_te = xa.mean(), xb.mean()
            se = xb.std(ddof=1) / np.sqrt(len(xb))
            print(f"{'v%d/p%d' % (v, p):>12} {b.sum():>7d} {amp[b].mean():>7.3f} {mu_tr:>+8.4f} "
                  f"{mu_te:>+8.4f} {mu_te / se:>+6.1f} {(np.sign(mu_tr) * xb > 0).mean() * 100:>6.1f}")

    # ---- barrier race of the breakout rule, filtered by volume entropy ----
    m = 24
    hi_n = np.full(n, np.nan)
    lo_n = np.full(n, np.nan)
    for i in range(m, n):
        hi_n[i] = h[i - m:i].max()
        lo_n[i] = l[i - m:i].min()
    res = {}
    for i in range(m + 1, n - mb - 1):
        if not ok[i] or not np.isfinite(hi_n[i]) or not np.isfinite(vb[i]):
            continue
        side = 1 if c[i] > hi_n[i] else (-1 if c[i] < lo_n[i] else 0)
        if side == 0:
            continue
        a = atr_[i]
        up = c[i] + side * tp * a
        dn = c[i] - side * sl * a
        out = 0.0
        for j in range(i + 1, min(i + mb + 1, n)):
            if side > 0:
                if h[j] >= up: out = tp; break
                if l[j] <= dn: out = -sl; break
            else:
                if l[j] <= up: out = tp; break
                if h[j] >= dn: out = -sl; break
        key = (vb[i], pb[i], int(year[i]))
        res.setdefault(key, []).append(out)

    print("\n-- breakout barrier race by (volume entropy, price entropy), net of cost, per year")
    print(f"{'cell':>10} {'2024':>18} {'2025':>18} {'2026':>18}")
    for v in range(3):
        for p in range(3):
            cells = []
            for y in (2024, 2025, 2026):
                arr = np.array(res.get((v, p, y), []))
                if len(arr) < 40:
                    cells.append(f"{'—':>18}")
                    continue
                e = arr.mean()
                se = arr.std(ddof=1) / np.sqrt(len(arr))
                cells.append(f"n={len(arr):<4d} {e - cost:+.3f} t{e / se:+5.1f}")
            print(f"{'v%d/p%d' % (v, p):>10} " + " ".join(cells))


if __name__ == "__main__":
    main()
