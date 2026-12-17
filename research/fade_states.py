#!/usr/bin/env python3
"""Does entropy decide the SIGN of the bet: follow or fade the stretch?

Trend-agnostic scalping needs a rule that works both ways. The candidate is
    z_t = (close_t - EMA_n) / ATR_t                    stretch
    H_t = Renyi permutation entropy (window w, alpha)   order of microstructure
and the claim under test is that low entropy means ordered flow (the stretch
continues) while high entropy means noise (the stretch reverts).

For each (sign z, |z| bucket, H tercile) cell this prints the conditional mean
of the forward return, trained on 2022-2023 and scored on 2024-2026, plus the
spread cost. A cell is usable only if the sign agrees in both windows and the
magnitude clears the cost.

Usage: fade_states.py <csv> <point> <agg> <h> [ema]
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
from forward_info import load, patterns, rolling_atr, renyi_entropy  # noqa: E402


def resample(c, h, l, spread, agg):
    n = len(c) // agg * agg
    return (c[:n].reshape(-1, agg)[:, -1], h[:n].reshape(-1, agg).max(axis=1),
            l[:n].reshape(-1, agg).min(axis=1), spread[:n].reshape(-1, agg).mean(axis=1))


def ema(x, n):
    a = 2.0 / (n + 1.0)
    out = np.empty(len(x))
    out[0] = x[0]
    for i in range(1, len(x)):
        out[i] = a * x[i] + (1 - a) * out[i - 1]
    return out


def main():
    path = Path(sys.argv[1])
    point = float(sys.argv[2])
    agg = int(sys.argv[3])
    hz = int(sys.argv[4])
    ema_n = int(sys.argv[5]) if len(sys.argv) > 5 else 50
    t, o, h, l, c, spread = load(path, point)
    c, h, l, spread = resample(c, h, l, spread, agg)
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    pat = np.full(n, -1, dtype=np.int8)
    pat[2:] = patterns(c)
    hs = renyi_entropy(pat, 25, 0.5)
    z = (c - ema(c, ema_n)) / np.maximum(atr_, 1e-12)
    fwd = np.full(n, np.nan)
    fwd[:-hz] = c[hz:] - c[:-hz]
    year = np.array([int(s[:4]) for s in t[::agg][:n]])

    ok = np.isfinite(fwd) & np.isfinite(hs) & np.isfinite(z) & (atr_ > 0)
    tr = ok & np.isin(year, [2022, 2023])
    te = ok & np.isin(year, [2024, 2025, 2026])
    r = fwd / atr_
    cost = spread / atr_
    hq = np.quantile(hs[tr], [1 / 3, 2 / 3])
    hb = np.digitize(hs, hq)
    zb = np.digitize(np.abs(z), [1.0, 2.0, 3.0])
    sgn = np.sign(z)

    print(f"\n=== {path.name} agg={agg} h={hz} ema={ema_n} bars={n} "
          f"cost/ATR(test)={np.nanmean(cost[te]):.3f}  Hterciles={np.round(hq,3)}")
    print(f"{'side':>5} {'|z|':>4} {'H':>2} {'n_tr':>7} {'n_te':>6} {'mu_tr':>8} {'t_tr':>6} "
          f"{'mu_te':>8} {'t_te':>6} {'hit%':>6} {'agree':>6}")
    rows = []
    for s in (-1, 1):
        for zb_ in range(4):
            for hh in range(3):
                m = (sgn == s) & (zb == zb_) & (hb == hh)
                a, b = r[tr & m], r[te & m]
                if len(a) < 300 or len(b) < 200:
                    continue
                ma = a.mean(); sa = a.std(ddof=1) / np.sqrt(len(a))
                mb = b.mean(); sb = b.std(ddof=1) / np.sqrt(len(b))
                hit = (np.sign(ma) * b > 0).mean() * 100
                agree = np.sign(ma) == np.sign(mb)
                rows.append((s, zb_, hh, len(a), len(b), ma, ma / sa, mb, mb / sb, hit, agree))
    for x in rows:
        print(f"{'long' if x[0] > 0 else 'short':>5} {x[1]:>4} {x[2]:>2} {x[3]:>7d} {x[4]:>6d} "
              f"{x[5]:>+8.4f} {x[6]:>+6.1f} {x[7]:>+8.4f} {x[8]:>+6.1f} {x[9]:>6.1f} "
              f"{'yes' if x[10] else 'NO':>6}")
    good = [x for x in rows if x[10] and abs(x[8]) > 2.0 and abs(x[7]) > np.nanmean(cost[te]) * 1.5]
    print(f"usable cells (sign agrees, |t_te|>2, |mu_te|>1.5x cost): {len(good)} of {len(rows)}")
    for x in good:
        print(f"   side={x[0]:+d} |z|bucket={x[1]} H={x[2]} mu_te={x[7]:+.4f} t={x[8]:+.1f} n={x[4]}")


if __name__ == "__main__":
    main()
