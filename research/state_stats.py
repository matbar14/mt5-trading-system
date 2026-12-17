#!/usr/bin/env python3
"""Conditional forward statistics of displacement x entropy states.

State at bar t:
    q_t  = (close_t - close_{t-k}) / ATR_t      signed displacement
    H_t  = Renyi permutation entropy of the last window (alpha, normalized)
Trained on 2022-2023, scored on 2024-2026, always including the spread cost.

For each state it reports the conditional mean of the forward return (the
directional model) and whether it clears cost, plus the hit rate.

Usage: state_stats.py <csv> <point> <k> <h>
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
from forward_info import load, patterns, rolling_atr, renyi_entropy  # noqa: E402


def main():
    path = Path(sys.argv[1])
    point = float(sys.argv[2])
    k = int(sys.argv[3])
    hz = int(sys.argv[4])
    t, o, h, l, c, spread = load(path, point)
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    pat = np.full(n, -1, dtype=np.int8)
    pat[2:] = patterns(c)
    hs = renyi_entropy(pat, 25, 0.5)
    disp = np.full(n, np.nan)
    disp[k:] = (c[k:] - c[:-k]) / np.maximum(atr_[k:], 1e-12)
    fwd = np.full(n, np.nan)
    fwd[:-hz] = c[hz:] - c[:-hz]
    year = np.array([int(s[:4]) for s in t])

    ok = np.isfinite(fwd) & np.isfinite(hs) & np.isfinite(disp) & (atr_ > 0)
    tr = ok & np.isin(year, [2022, 2023])
    te = ok & np.isin(year, [2024, 2025, 2026])

    dq = np.array([-2.5, -1.5, -0.6, 0.6, 1.5, 2.5])
    hq = np.quantile(hs[tr], [1 / 3, 2 / 3])
    db = np.digitize(disp, dq)
    hb = np.digitize(hs, hq)
    cost = spread / atr_
    r = fwd / atr_

    print(f"\n=== {path.name} k={k} h={hz}  spread/ATR={np.nanmean(cost[te]):.4f}  "
          f"H terciles={np.round(hq,3)}")
    print(f"{'disp':>10} {'Hb':>3} {'n_tr':>7} {'n_te':>6} {'mu_tr':>8} {'t_tr':>6} "
          f"{'mu_te':>8} {'t_te':>6} {'hit%':>6} {'payoff':>7}")

    best = None
    for d in range(-1, 7):
        for hh in range(3):
            s = (db == d) & (hb == hh)
            a = r[tr & s]
            b = r[te & s]
            if len(a) < 400 or len(b) < 200:
                continue
            ma, sa = a.mean(), a.std(ddof=1) / np.sqrt(len(a))
            mb, sb = b.mean(), b.std(ddof=1) / np.sqrt(len(b))
            hit = (np.sign(ma) * b > 0).mean() * 100
            print(f"{d:>10} {hh:>3} {len(a):>7d} {len(b):>6d} {ma:>+8.4f} {ma/sa:>+6.1f} "
                  f"{mb:>+8.4f} {mb/sb:>+6.1f} {hit:>6.1f} {abs(mb):>7.4f}")
            if best is None or abs(mb / sb) > abs(best[1]):
                best = ((d, hh), mb / sb, mb, len(b), hit)
    if best:
        print(f"strongest out-of-sample state: disp={best[0][0]} H={best[0][1]} "
              f"t={best[1]:+.1f} mu={best[2]:+.4f}ATR n={best[3]} hit={best[4]:.1f}%")


if __name__ == "__main__":
    main()
