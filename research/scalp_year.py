#!/usr/bin/env python3
"""Per-year stability and side symmetry of the two scalping families."""
import sys
from pathlib import Path
import numpy as np
sys.path.insert(0, str(Path(__file__).parent))
from forward_info import patterns, rolling_atr, renyi_entropy
from scalp_families import load_all, agg_series, race

path = Path(sys.argv[1]); point = float(sys.argv[2]); agg = int(sys.argv[3]); cost = float(sys.argv[4])
o, h, l, c, spread, vol = load_all(path, point)
o = agg_series(o, agg); h = agg_series(h, agg, "max"); l = agg_series(l, agg, "min"); c = agg_series(c, agg)
n = len(c)
atr_ = rolling_atr(h, l, c, 14)
pat = np.full(n, -1, dtype=np.int8); pat[2:] = patterns(c)
hs = renyi_entropy(pat, 25, 0.5)
ok = np.isfinite(hs) & (atr_ > 0)
m = 24
csum = np.cumsum(np.nan_to_num(atr_))
comp = np.full(n, np.nan)
hi_n = np.full(n, np.nan); lo_n = np.full(n, np.nan)
for i in range(m, n):
    comp[i] = atr_[i] / max((csum[i] - csum[i - m]) / m, 1e-12)
    hi_n[i] = h[i - m:i].max(); lo_n[i] = l[i - m:i].min()
cq = np.nanquantile(comp[ok], [1/3, 2/3]); cb = np.digitize(comp, cq)
hb = np.digitize(hs, np.nanquantile(hs[ok], [1/3, 2/3]))
years = np.array([int(s[:4]) for s in [x.split(";")[0] for x in path.read_text().splitlines()[1:] if x.count(";") >= 6]][::agg][:n])

A = {}; B = {}
for i in range(m + 1, n - 40):
    if not ok[i] or not np.isfinite(hi_n[i]):
        continue
    a = atr_[i]; side = 0
    if c[i] > hi_n[i]: side = 1
    elif c[i] < lo_n[i]: side = -1
    if side and cb[i] == 2:
        A.setdefault((int(years[i]), "long" if side > 0 else "short"), []).append(
            race(h, l, i, side, c[i], 1.5 * a, 0.8 * a, 24, n))
for i in range(26, n - 20):
    if not ok[i] or cb[i] != 2 or hb[i] != 2:
        continue
    a = atr_[i]; rng = max(h[i] - l[i], 1e-12)
    up_wick = h[i] - max(o[i], c[i]); dn_wick = min(o[i], c[i]) - l[i]
    if up_wick >= a and (c[i] - l[i]) / rng < 0.4:
        B.setdefault((int(years[i]), "fade_up"), []).append(race(h, l, i, -1, c[i], 1.0 * a, 0.8 * a, 12, n))
    elif dn_wick >= a and (h[i] - c[i]) / rng < 0.4:
        B.setdefault((int(years[i]), "fade_dn"), []).append(race(h, l, i, 1, c[i], 1.0 * a, 0.8 * a, 12, n))

for name, data, sides in (("A compression breakout", A, ("long", "short")),
                          ("B liquidity probe reversion", B, ("fade_up", "fade_dn"))):
    print(f"\n--- {name} (cell: expanded vol x H tercile)  cost={cost}ATR")
    print(f"{'year':>6} " + "  ".join(f"{s:>22}" for s in sides))
    for y in sorted(set(k[0] for k in data)):
        parts = []
        for s in sides:
            v = np.array(data.get((y, s), []))
            if len(v) < 30:
                parts.append(f"{'n/a':>22}"); continue
            e = v.mean()
            parts.append(f"n={len(v):<5d} exp={e:+.3f} net={e-cost:+.3f}")
        print(f"{y:>6} " + "  ".join(parts))
    allv = [np.array(v) for v in data.values() if len(v) >= 30]
    v = np.concatenate(allv) if allv else np.array([])
    if len(v):
        t = v.mean() / (v.std(ddof=1) / np.sqrt(len(v)))
        print(f"pooled n={len(v)} exp={v.mean():+.3f} net={v.mean()-cost:+.3f} t={t:+.1f}")
