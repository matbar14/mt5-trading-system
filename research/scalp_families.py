#!/usr/bin/env python3
"""Two trend-agnostic scalping families, measured as a barrier race.

A) COMPRESSION -> EXPANSION
   state: atr / mean(atr, n)  (compression percentile) x entropy tercile
   trigger: close breaks the Donchian range of the last m bars while compressed
   direction: the side of the break (no trend bias, both sides allowed)

B) LIQUIDITY PROBE -> REVERSION
   state: bar has a wick >= wick_atr * ATR and closes back inside the range
   entry: against the probe (limit at the extreme of the previous bar)
   both sides, so no directional bias either

Both are scored by P(TP first), payoff in ATR and expectancy after cost.

Usage: scalp_families.py <csv> <point> <agg> <cost_atr> [ema]
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
from forward_info import patterns, rolling_atr, renyi_entropy  # noqa: E402


def load_all(path, point):
    raw = path.read_text().splitlines()
    rows = [x.split(";") for x in raw[1:] if x.count(";") >= 6]
    a = np.array([[float(v) for v in r[1:7]] for r in rows])
    return a[:, 0], a[:, 1], a[:, 2], a[:, 3], a[:, 4] * point, a[:, 4]


def agg_series(x, agg, how="last"):
    n = len(x) // agg * agg
    x = x[:n].reshape(-1, agg)
    return {"last": x[:, -1], "max": x.max(axis=1), "min": x.min(axis=1),
            "sum": x.sum(axis=1), "mean": x.mean(axis=1)}[how]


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


def report(name, keys, res, cost, ncols):
    print(f"\n--- {name}")
    print(f"{'cell':>26} {'n':>7} {'TP%':>6} {'exp':>7} {'exp-cost':>9} {'t':>6}")
    rows = []
    for k, v in res.items():
        v = np.array(v)
        if len(v) < 200:
            continue
        e = v.mean()
        t = e / (v.std(ddof=1) / np.sqrt(len(v))) if v.std() > 0 else 0.0
        rows.append((k, len(v), (v > 0).mean() * 100, e, e - cost, t))
    rows.sort(key=lambda x: -x[3])
    shown = 0
    for k, nn, tph, e, ec, t in rows:
        if shown >= 12:
            break
        print(f"{str(k):>26} {nn:>7d} {tph:>6.1f} {e:>+7.3f} {ec:>+9.3f} {t:>+6.1f}")
        shown += 1
    usable = [r for r in rows if r[4] > 0 and abs(r[5]) > 2.0]
    print(f"cells beating cost with |t|>2: {len(usable)} of {len(rows)}")
    for k, nn, tph, e, ec, t in usable[:6]:
        print(f"   BEST {k} n={nn} exp_cost={ec:+.3f} t={t:+.1f} tp={tph:.1f}%")


def main():
    path = Path(sys.argv[1])
    point = float(sys.argv[2])
    agg = int(sys.argv[3])
    cost = float(sys.argv[4])
    o, h, l, c, spread, vol = load_all(path, point)
    o = agg_series(o, agg, "last"); h = agg_series(h, agg, "max")
    l = agg_series(l, agg, "min"); c = agg_series(c, agg, "last")
    vol = agg_series(vol, agg, "sum")
    n = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    pat = np.full(n, -1, dtype=np.int8)
    pat[2:] = patterns(c)
    hs = renyi_entropy(pat, 25, 0.5)
    ok = np.isfinite(hs) & (atr_ > 0)
    print(f"\n=== {path.name} agg={agg} bars={n} cost={cost}ATR")

    # ---------------- A: compression -> expansion ----------------
    m = 24
    atr_mean = np.full(n, np.nan)
    cs = np.cumsum(np.nan_to_num(atr_))
    for i in range(m, n):
        atr_mean[i] = cs[i] - cs[i - m]
        atr_mean[i] /= m
    comp = atr_ / np.maximum(atr_mean, 1e-12)
    hi_n = np.full(n, np.nan); lo_n = np.full(n, np.nan)
    for i in range(m, n):
        hi_n[i] = h[i - m:i].max()
        lo_n[i] = l[i - m:i].min()
    cq = np.nanquantile(comp[ok], [1 / 3, 2 / 3])
    cb = np.digitize(comp, cq)
    hb = np.digitize(hs, np.nanquantile(hs[ok], [1 / 3, 2 / 3]))
    resA = {}
    for i in range(m + 1, n - 40):
        if not ok[i] or not np.isfinite(hi_n[i]):
            continue
        a = atr_[i]
        side = 0
        if c[i] > hi_n[i]:
            side = 1
        elif c[i] < lo_n[i]:
            side = -1
        if side == 0:
            continue
        resA.setdefault((cb[i], hb[i], "long" if side > 0 else "short"), []).append(
            race(h, l, i, side, c[i], 1.5 * a, 0.8 * a, 24, n))
    report("A compression breakout (TP1.5/SL0.8, 24 bars)", None, resA, cost, 3)

    # ---------------- B: liquidity probe -> reversion ----------------
    resB = {}
    for i in range(26, n - 20):
        if not ok[i]:
            continue
        a = atr_[i]
        rng = max(h[i] - l[i], 1e-12)
        up_wick = h[i] - max(o[i], c[i])
        dn_wick = min(o[i], c[i]) - l[i]
        side = 0
        if up_wick >= 1.0 * a and (c[i] - l[i]) / rng < 0.4:
            side = -1
        elif dn_wick >= 1.0 * a and (h[i] - c[i]) / rng < 0.4:
            side = 1
        if side == 0:
            continue
        resB.setdefault((cb[i], hb[i], "fade_up" if side < 0 else "fade_dn"), []).append(
            race(h, l, i, side, c[i], 1.0 * a, 0.8 * a, 12, n))
    report("B liquidity probe reversion (TP1.0/SL0.8, 12 bars)", None, resB, cost, 3)

    # ---------------- B': probe with limit fill proxy ----------------
    # limit at the wick extreme; the trade only exists if price returns there,
    # which it must by construction for the next bars to matter, so we measure
    # the reversion from the extreme instead of from the close (better fill)
    resC = {}
    for i in range(26, n - 20):
        if not ok[i]:
            continue
        a = atr_[i]
        rng = max(h[i] - l[i], 1e-12)
        up_wick = h[i] - max(o[i], c[i])
        dn_wick = min(o[i], c[i]) - l[i]
        if up_wick >= 1.0 * a and (c[i] - l[i]) / rng < 0.4:
            entry = h[i]          # short filled at the probe extreme
            resC.setdefault(("fade_up", cb[i], hb[i]), []).append(
                race(h, l, i, -1, entry, 1.0 * a, 0.8 * a, 12, n))
        elif dn_wick >= 1.0 * a and (h[i] - c[i]) / rng < 0.4:
            entry = l[i]
            resC.setdefault(("fade_dn", cb[i], hb[i]), []).append(
                race(h, l, i, 1, entry, 1.0 * a, 0.8 * a, 12, n))
    report("B' probe reversion filled at the extreme (TP1.0/SL0.8)", None, resC, cost, 3)


if __name__ == "__main__":
    main()
