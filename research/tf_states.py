#!/usr/bin/env python3
"""Resample bars to a higher timeframe and test displacement x entropy states there.

The spread does not grow with the timeframe, so the cost/ATR ratio falls fast as
we go up. This script measures whether the conditional forward drift survives
that rescaling, out of sample (train 2022-2023, test 2024-2026).

Usage: tf_states.py <csv> <point> <agg> <k> <h>
  agg = number of base bars per aggregate bar (4 = H1->H4, 16 = H1->D1, 24 = M15->H6)
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
from forward_info import load, patterns, rolling_atr, renyi_entropy  # noqa: E402


def resample(c, h, l, spread, agg):
    n = len(c) // agg * agg
    cb = c[:n].reshape(-1, agg)[:, -1]
    hb = h[:n].reshape(-1, agg).max(axis=1)
    lb = l[:n].reshape(-1, agg).min(axis=1)
    sb = spread[:n].reshape(-1, agg).mean(axis=1)
    return cb, hb, lb, sb


def main():
    path = Path(sys.argv[1])
    point = float(sys.argv[2])
    agg = int(sys.argv[3])
    k = int(sys.argv[4])
    hz = int(sys.argv[5])
    t, o, h, l, c, spread = load(path, point)
    c, h, l, spread = resample(c, h, l, spread, agg)
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    pat = np.full(n, -1, dtype=np.int8)
    pat[2:] = patterns(c)
    hs = renyi_entropy(pat, 25, 0.5)
    disp = np.full(n, np.nan)
    disp[k:] = (c[k:] - c[:-k]) / np.maximum(atr_[k:], 1e-12)
    fwd = np.full(n, np.nan)
    fwd[:-hz] = c[hz:] - c[:-hz]
    year = np.array([int(s[:4]) for s in t[::agg][:n]])

    ok = np.isfinite(fwd) & np.isfinite(hs) & np.isfinite(disp) & (atr_ > 0)
    tr = ok & np.isin(year, [2022, 2023])
    te = ok & np.isin(year, [2024, 2025, 2026])
    r = fwd / atr_
    cost = spread / atr_
    hq = np.quantile(hs[tr], [1 / 3, 2 / 3])
    hb = np.digitize(hs, hq)
    dq = np.array([-2.0, -1.0, 1.0, 2.0])
    db = np.digitize(disp, dq)

    print(f"\n=== {path.name} agg={agg} k={k} h={hz}  bars={n}  "
          f"cost/ATR={np.nanmean(cost[te]):.4f}")
    print(f"{'disp':>5} {'Hb':>3} {'n_tr':>6} {'n_te':>6} {'mu_tr':>8} {'t_tr':>6} "
          f"{'mu_te':>8} {'t_te':>6} {'hit%':>6} {'net_te':>8}")
    rows = []
    for d in sorted(set(db[tr])):
        for hh in range(3):
            s = (db == d) & (hb == hh)
            a, b = r[tr & s], r[te & s]
            if len(a) < 200 or len(b) < 100:
                continue
            ma = a.mean(); sa = a.std(ddof=1) / np.sqrt(len(a))
            mb = b.mean(); sb = b.std(ddof=1) / np.sqrt(len(b))
            net = np.sign(ma) * mb - cost[te & s].mean()
            hit = (np.sign(ma) * b > 0).mean() * 100
            rows.append((d, hh, ma, ma / sa, mb, mb / sb, hit, net, len(b)))
    for d, hh, ma, ta, mb, tb, hit, net, nte in rows:
        print(f"{d:>5} {hh:>3} {'':>6} {nte:>6d} {ma:>+8.4f} {ta:>+6.1f} "
              f"{mb:>+8.4f} {tb:>+6.1f} {hit:>6.1f} {net:>+8.4f}")
    if rows:
        rows.sort(key=lambda x: -x[7])
        d, hh, ma, ta, mb, tb, hit, net, nte = rows[0]
        print(f"best net out-of-sample: disp={d} H={hh} net={net:+.4f}ATR "
              f"n={nte} hit={hit:.1f}% train_t={ta:+.1f} test_t={tb:+.1f}")


if __name__ == "__main__":
    main()
