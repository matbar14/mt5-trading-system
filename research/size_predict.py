#!/usr/bin/env python3
"""Is the forward MOVE SIZE predictable from the entropy state, out of sample?

Direction is nearly unpredictable at short horizons while the spread cost is a
fixed fraction of ATR, so the economically meaningful prediction is the
magnitude: E[|r_{t+h}|/ATR | state]. If states differ strongly in expected
magnitude, the state is a tradability filter that pays for the spread.

Usage: size_predict.py <csv> [point] [horizon]
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
from forward_info import load, patterns, rolling_atr, renyi_entropy  # noqa: E402


def norm_var(c, atr_, win=25):
    r = np.zeros(len(c))
    d = np.diff(c, prepend=c[0])
    inst = np.sign(d) * np.minimum(np.abs(d) / np.maximum(atr_, 1e-12), 3.0)
    n = len(c)
    out = np.full(n, np.nan)
    cs1 = np.cumsum(inst)
    cs2 = np.cumsum(inst ** 2)
    for end in range(win, n):
        s1 = cs1[end] - cs1[end - win]
        s2 = cs2[end] - cs2[end - win]
        m = s1 / win
        out[end] = max(0.0, s2 / win - m * m)
    return out


def main():
    path = Path(sys.argv[1])
    point = float(sys.argv[2]) if len(sys.argv) > 2 else 1e-5
    hz = int(sys.argv[3]) if len(sys.argv) > 3 else 6
    t, o, h, l, c, spread = load(path, point)
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    pat = np.full(n, -1, dtype=np.int8)
    pat[2:] = patterns(c)
    hs = renyi_entropy(pat, 25, 0.5)
    vs = norm_var(c, atr_, 25)
    fwd = np.full(n, np.nan)
    fwd[:-hz] = c[hz:] - c[:-hz]
    year = np.array([int(s[:4]) for s in t])

    ok = np.isfinite(fwd) & np.isfinite(hs) & np.isfinite(vs) & (atr_ > 0)
    tr = ok & np.isin(year, [2022, 2023])
    te = ok & np.isfinite(year) & np.isin(year, [2024, 2025, 2026])

    # terciles from the training window only
    hq = np.quantile(hs[tr], [1 / 3, 2 / 3])
    vq = np.quantile(vs[tr], [1 / 3, 2 / 3])
    hb = np.digitize(hs, hq)
    vb = np.digitize(vs, vq)
    amp = np.abs(fwd) / atr_
    cost = spread / atr_

    print(f"\n=== {path.name} h={hz}  train={tr.sum()} test={te.sum()}  "
          f"spread/ATR={np.nanmean(cost[te]):.4f}")
    print(f"train H terciles={np.round(hq,3)} var terciles={np.round(vq,3)}")
    print(f"{'state':>12} {'n_train':>8} {'n_test':>7} {'E|r|train':>10} {'E|r|test':>9} "
          f"{'cost':>6} {'ratio':>6} {'signed':>8}")

    rows = []
    for hi in range(3):
        for vi in range(3):
            s = (hb == hi) & (vb == vi)
            a = amp[tr & s]
            b = amp[te & s]
            if len(a) < 300 or len(b) < 300:
                continue
            cst = cost[te & s].mean()
            signed = (fwd[te & s] / atr_[te & s]).mean()
            rows.append((f"H{hi}V{vi}", len(a), len(b), a.mean(), b.mean(), cst, b.mean() / cst, signed))
    for r in sorted(rows, key=lambda x: -x[5]):
        print(f"{r[0]:>12} {r[1]:>8d} {r[2]:>7d} {r[3]:>10.3f} {r[4]:>9.3f} "
              f"{r[5]:>6.3f} {r[6]:>6.1f} {r[7]:>+8.4f}")

    lo = min(rows, key=lambda x: x[4])
    hi_ = max(rows, key=lambda x: x[4])
    print(f"magnitude spread: best {hi_[0]} {hi_[4]:.3f}ATR vs worst {lo[0]} {lo[4]:.3f}ATR "
          f"= x{hi_[4]/max(lo[4],1e-9):.2f}")
    # share of trades where expected move covers k spreads
    for k in (2, 3, 5):
        share = np.mean([r[4] / r[5] >= k for r in rows])
        print(f"share of states with E|r| >= {k}x cost: {share*100:.0f}%")


if __name__ == "__main__":
    main()
