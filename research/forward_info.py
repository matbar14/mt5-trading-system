#!/usr/bin/env python3
"""Out-of-sample test of forward information in ordinal/entropy states.

Usage: forward_info.py <csv> [point_size]

Trains conditional expectations of the forward return on 2022-2023 and scores
them on 2024-2026. For every hypothesis it prints the gross edge in ATR units,
the spread cost in ATR units, and the net t-statistic for the signal and for its
inversion, so the verdict is "edge above cost" or "no edge".
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

PAT_UP = np.array([True, True, False, False, False, True])
DIGITS_POINT = {  # rough point size by price magnitude
    "fx5": 1e-5,
}


def load(path: Path, point: float):
    raw = path.read_text().splitlines()
    rows = [line.split(";") for line in raw[1:] if line.count(";") >= 6]
    arr = np.array([[float(x) for x in r[1:7]] for r in rows])
    o, h, l, c = arr[:, 0], arr[:, 1], arr[:, 2], arr[:, 3]
    spread = arr[:, 5] * point
    t = [r[0] for r in rows]
    return t, o, h, l, c, spread


def patterns(c: np.ndarray) -> np.ndarray:
    a, b, d = c[:-2], c[1:-1], c[2:]
    p = np.zeros(len(c) - 2, dtype=np.int8)
    up_ab, up_bd, up_ad = a <= b, b <= d, a <= d
    p[up_ab & up_bd] = 0
    p[up_ab & ~up_bd & up_ad] = 1
    p[up_ab & ~up_bd & ~up_ad] = 4
    p[~up_ab & up_ad] = 2
    p[~up_ab & ~up_ad & up_bd] = 3
    p[~up_ab & ~up_ad & ~up_bd] = 5
    return p


def atr(h, l, c, n=14):
    pc = np.concatenate([[c[0]], c[:-1]])
    tr = np.maximum(h - l, np.maximum(np.abs(h - pc), np.abs(l - pc)))
    return np.convolve(tr, np.ones(n) / n, mode="full")[: len(c)]


def rolling_atr(h, l, c, n=14):
    pc = np.concatenate([[c[0]], c[:-1]])
    tr = np.maximum(h - l, np.maximum(np.abs(h - pc), np.abs(l - pc)))
    out = np.full(len(c), np.nan)
    csum = np.cumsum(np.concatenate([np.zeros(1), tr]))
    out[n - 1:] = (csum[n:] - csum[:-n]) / n
    return out


def renyi_entropy(pat_seq, win=25, alpha=0.5):
    """Renyi entropy of the pattern distribution in a rolling window."""
    n = len(pat_seq)
    h = np.full(n, np.nan)
    counts = np.zeros((n, 6))
    for p in range(6):
        counts[:, p] = np.cumsum((pat_seq == p).astype(float))
    for end in range(win, n):
        c = counts[end] - counts[end - win]
        tot = c.sum()
        if tot <= 0:
            continue
        prob = c[c > 0] / tot
        h[end] = np.log(np.sum(prob ** alpha)) / (1 - alpha) / np.log(6)
    return h


def score(mask_train, mask_test, state, fwd, atr_, spread, min_n=200, t_gate=2.0):
    pred = {}
    for s in np.unique(state[mask_train]):
        if s < 0:
            continue
        sel = mask_train & (state == s)
        x = fwd[sel] / atr_[sel]
        if len(x) < min_n:
            continue
        m = x.mean()
        se = x.std(ddof=1) / np.sqrt(len(x))
        if se > 0 and abs(m / se) >= t_gate:
            pred[s] = m
    if not pred:
        return None
    parts, cost, hit, tot = [], [], 0, 0
    for s, m in pred.items():
        idx = np.where(mask_test & (state == s))[0]
        if len(idx) == 0:
            continue
        f = fwd[idx] / atr_[idx]
        parts.append(np.sign(m) * f)
        cost.append(spread[idx] / atr_[idx])
        hit += int((np.sign(m) * f > 0).sum())
        tot += len(idx)
    if not parts:
        return None
    g = np.concatenate(parts)
    cs = np.concatenate(cost)
    net = g - cs
    se = net.std(ddof=1) / np.sqrt(len(net))
    return dict(n=tot, hit=hit / tot * 100, gross=g.mean(), cost=cs.mean(),
                net=net.mean(), t=net.mean() / se if se > 0 else np.nan,
                t_inv=(-g.mean() - cs.mean()) / se if se > 0 else np.nan,
                states=len(pred))


def main():
    path = Path(sys.argv[1])
    point = float(sys.argv[2]) if len(sys.argv) > 2 else 1e-5
    t, o, h, l, c, spread = load(path, point)
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    pat = np.full(n, -1, dtype=np.int8)
    pat[2:] = patterns(c)
    year = np.array([int(s[:4]) for s in t])
    hs = renyi_entropy(pat, 25, 0.5)
    hb = np.full(n, -1)
    hb[(hs <= 0.90)] = 0
    hb[(hs > 0.90) & (hs <= 0.95)] = 1
    hb[(hs > 0.95)] = 2

    print(f"\n=== {path.name}  bars={n}  {t[0]}..{t[-1]}  point={point}")
    mask_train = np.isin(year, [2022, 2023]) & (pat >= 0) & (atr_ > 0)
    mask_test = np.isin(year, [2024, 2025, 2026]) & (pat >= 0) & (atr_ > 0)
    print(f"train bars={mask_train.sum()}  test bars={mask_test.sum()}  "
          f"mean spread/ATR={np.nanmean(spread[mask_test] / atr_[mask_test]):.4f}")

    for hz in (1, 3, 6, 12):
        fwd = np.full(n, np.nan)
        fwd[:-hz] = c[hz:] - c[:-hz]
        ok = np.isfinite(fwd) & (atr_ > 0)
        mt, ms = mask_train & ok, mask_test & ok
        combos = {
            "pat": pat,
            "pat+dir": pat * 2 + (np.sign(fwd) > 0).astype(int) * 0,  # placeholder, same as pat
            "pat+H": pat * 3 + hb,
            "H": hb * 6 + 0,
            "pat+updown": pat,
        }
        for name, state in (("pat", pat), ("pat+H", pat * 3 + hb), ("H", hb)):
            st = state.copy()
            st[hb < 0] = -1
            r = score(mt, ms, st, fwd, atr_, spread)
            if r:
                print(f"  h={hz:2d} {name:6s} n={r['n']:6d} hit={r['hit']:5.1f}% "
                      f"gross={r['gross']:+.4f} cost={r['cost']:.4f} "
                      f"net={r['net']:+.4f} t={r['t']:+.1f} t_inv={r['t_inv']:+.1f} "
                      f"states={r['states']}")


if __name__ == "__main__":
    main()
