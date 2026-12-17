#!/usr/bin/env python3
"""Volume states that do not rely on entropy: absorption and exhaustion.

On a tick-volume feed the tradable volume ideas are about effort versus result:

    absorption  - high volume, no price progress over k bars
                  (someone is filling against the flow) -> fade the last move
    exhaustion  - volume spike at a k-bar extreme with the bar closing back
                  inside -> fade the extreme
    vacuum      - volume collapses while price drifts -> continuation

Each is scored as a barrier race, both directions, with the spread subtracted,
per year, so a state that only works in one regime is visible immediately.

Usage: volume_states.py <csv> <point> <agg> <cost_atr>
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


def race(h, l, i, side, entry, tp, sl, mb, n):
    up = entry + side * tp
    dn = entry - side * sl
    for j in range(i + 1, min(i + mb + 1, n)):
        if side > 0:
            if h[j] >= up: return tp
            if l[j] <= dn: return -sl
        else:
            if l[j] <= up: return tp
            if h[j] >= dn: return -sl
    return 0.0


def report(name, res, cost):
    print(f"\n--- {name}")
    print(f"{'state':>16} {'year':>5} {'n':>6} {'TP%':>6} {'exp':>7} {'net':>7} {'t':>6}")
    order = sorted({k[0] for k in res})
    for st in order:
        for y in (2024, 2025, 2026):
            arr = np.array(res.get((st, y), []))
            if len(arr) < 60:
                continue
            e = arr.mean(); se = arr.std(ddof=1) / np.sqrt(len(arr))
            print(f"{st:>16} {y:>5} {len(arr):>6d} {(arr > 0).mean() * 100:>6.1f} "
                  f"{e:>+7.3f} {e - cost:>+7.3f} {e / se:>+6.1f}")
        pooled = [np.array(v) for k, v in res.items() if k[0] == st and len(v) >= 60]
        if pooled:
            v = np.concatenate(pooled)
            se = v.std(ddof=1) / np.sqrt(len(v))
            print(f"{st:>16} {'ALL':>5} {len(v):>6d} {(v > 0).mean() * 100:>6.1f} "
                  f"{v.mean():>+7.3f} {v.mean() - cost:>+7.3f} {v.mean() / se:>+6.1f}")


def main():
    path = Path(sys.argv[1]); point = float(sys.argv[2])
    agg_n = int(sys.argv[3]); cost = float(sys.argv[4])
    h, l, c, vol, spread, point, times = load_all(path, point)
    h = agg(h, agg_n, "max"); l = agg(l, agg_n, "min")
    c = agg(c, agg_n); vol = agg(vol, agg_n, "sum")
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    year = np.array([int(t[:4]) for t in times[::agg_n][:n]])

    K = 12
    vsum = np.full(n, np.nan); psum = np.full(n, np.nan)
    for i in range(K, n):
        vsum[i] = vol[i - K + 1:i + 1].sum()
        psum[i] = abs(c[i] - c[i - K + 1])
    ok = np.isfinite(vsum) & np.isfinite(psum) & (atr_ > 0)
    vhi = ok & (vsum >= np.nanquantile(vsum[ok], 0.80))
    vlo = ok & (vsum <= np.nanquantile(vsum[ok], 0.20))
    p_lo = psum <= np.nanquantile(psum[ok], 0.30)
    p_hi = psum >= np.nanquantile(psum[ok], 0.70)

    for tp, sl, mb in ((1.0, 0.8, 24), (2.5, 0.8, 72)):
        res = {}
        for i in range(K + 26, n - mb - 1):
            if not ok[i]:
                continue
            a = atr_[i]
            dr = np.sign(c[i] - c[i - K + 1]) or 1
            # absorption: heavy flow, no progress -> fade the drift direction
            if vhi[i] and p_lo[i]:
                res.setdefault(("absorption", int(year[i])), []).append(
                    race(h, l, i, -dr, c[i], tp * a, sl * a, mb, n))
            # vacuum: quiet flow, price still moving -> continuation
            if vlo[i] and p_hi[i]:
                res.setdefault(("vacuum", int(year[i])), []).append(
                    race(h, l, i, dr, c[i], tp * a, sl * a, mb, n))
            # exhaustion: bar volume spike at the extreme of the window
            vspike = vol[i] >= np.nanquantile(vol[ok], 0.95)
            rng = max(h[i] - l[i], 1e-12)
            if vspike and (c[i] - l[i]) / rng < 0.35:
                res.setdefault(("exhaust_high", int(year[i])), []).append(
                    race(h, l, i, -1, c[i], tp * a, sl * a, mb, n))
            if vspike and (h[i] - c[i]) / rng < 0.35:
                res.setdefault(("exhaust_low", int(year[i])), []).append(
                    race(h, l, i, 1, c[i], tp * a, sl * a, mb, n))
        report(f"{path.name} TP{tp}/SL{sl}/{mb}bars  cost={cost}", res, cost)


if __name__ == "__main__":
    main()
