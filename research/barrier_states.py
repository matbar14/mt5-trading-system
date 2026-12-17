#!/usr/bin/env python3
"""Scalper viability: does the state win the barrier race, both directions?

A scalper does not earn the conditional mean, it earns the outcome of an
asymmetric barrier race. For each state this measures

    P(take-profit touched before stop-loss), payoff in ATR, expectancy per trade

for the two competing rules
    FADE    step against the stretch  (trend-agnostic: both long and short)
    FOLLOW  step with the stretch

State cell = (|z| bucket, entropy tercile), z = (close-EMA)/ATR at entry.

Usage: barrier_states.py <csv> <point> <agg> <tp_atr> <sl_atr> <max_bars> [ema]
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
from forward_info import load, patterns, rolling_atr, renyi_entropy  # noqa: E402
from fade_states import ema, resample  # noqa: E402


def main():
    path = Path(sys.argv[1])
    point = float(sys.argv[2])
    agg = int(sys.argv[3])
    tp = float(sys.argv[4])
    sl = float(sys.argv[5])
    max_bars = int(sys.argv[6])
    ema_n = int(sys.argv[7]) if len(sys.argv) > 7 else 50

    t, o, h, l, c, spread = load(path, point)
    c, h, l, spread = resample(c, h, l, spread, agg)
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    pat = np.full(n, -1, dtype=np.int8)
    pat[2:] = patterns(c)
    hs = renyi_entropy(pat, 25, 0.5)
    z = (c - ema(c, ema_n)) / np.maximum(atr_, 1e-12)
    year = np.array([int(s[:4]) for s in t[::agg][:n]])
    hq = np.quantile(hs[np.isfinite(hs) & np.isin(year, [2022, 2023])], [1 / 3, 2 / 3])
    hb = np.digitize(hs, hq)
    zb = np.digitize(np.abs(z), [1.0, 2.0, 3.0])

    ok = np.isfinite(hs) & np.isfinite(z) & (atr_ > 0)
    idx = np.where(ok & (np.abs(z) >= 1.0))[0]
    idx = idx[idx < n - max_bars - 1]

    res = {}  # (rule, sign, zbucket, hbucket) -> list of payoffs in ATR
    for i in idx:
        a = atr_[i]
        if a <= 0:
            continue
        for rule in ("fade", "follow"):
            side = -np.sign(z[i]) if rule == "fade" else np.sign(z[i])
            entry = c[i]
            up = entry + side * tp * a
            dn = entry - side * sl * a
            outcome = 0.0
            for j in range(i + 1, min(i + max_bars + 1, n)):
                if side > 0:
                    if h[j] >= up: outcome = tp; break
                    if l[j] <= dn: outcome = -sl; break
                else:
                    if l[j] <= up: outcome = tp; break
                    if h[j] >= dn: outcome = -sl; break
            key = (rule, int(np.sign(z[i])), zb[i], hb[i])
            res.setdefault(key, []).append(outcome)

    cost = np.nanmean(spread[ok & np.isin(year, [2024, 2025, 2026])] /
                      atr_[ok & np.isin(year, [2024, 2025, 2026])])
    print(f"\n=== {path.name} agg={agg} TP={tp}ATR SL={sl}ATR maxbars={max_bars} ema={ema_n}")
    print(f"cost/ATR(history)={cost:.3f}  Hterciles={np.round(hq,3)}  signals={len(idx)}")
    print(f"{'rule':>7} {'side':>6} {'|z|':>4} {'H':>2} {'n':>7} {'TP%':>6} {'exp':>7} "
          f"{'exp-cost':>9} {'t':>6}")

    rows = []
    for key, vals in res.items():
        rule, side, zb_, hh = key
        v = np.array(vals)
        if len(v) < 300:
            continue
        exp = v.mean()
        tstat = exp / (v.std(ddof=1) / np.sqrt(len(v))) if v.std() > 0 else 0.0
        rows.append((rule, side, zb_, hh, len(v), (v > 0).mean() * 100, exp, exp - cost, tstat))
    rows.sort(key=lambda x: -x[6])
    for r in rows[:18]:
        print(f"{r[0]:>7} {'long' if r[1] > 0 else 'short':>6} {r[2]:>4} {r[3]:>2} {r[4]:>7d} "
              f"{r[5]:>6.1f} {r[6]:>+7.3f} {r[7]:>+9.3f} {r[8]:>+6.1f}")


if __name__ == "__main__":
    main()
