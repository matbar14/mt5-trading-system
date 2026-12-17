#!/usr/bin/env python3
"""Per-year stability of one displacement x entropy state vs the unconditional baseline.

Usage: state_years.py <csv> <point> <k> <h> <disp_low> <disp_high> <Hlo> <Hhi>
"""
import sys
from pathlib import Path
import numpy as np
sys.path.insert(0, str(Path(__file__).parent))
from forward_info import load, patterns, rolling_atr, renyi_entropy

path = Path(sys.argv[1]); point = float(sys.argv[2]); k = int(sys.argv[3]); hz = int(sys.argv[4])
dlo, dhi = float(sys.argv[5]), float(sys.argv[6]); hlo, hhi = float(sys.argv[7]), float(sys.argv[8])
t, o, h, l, c, spread = load(path, point)
n = len(c)
atr_ = rolling_atr(h, l, c, 14)
pat = np.full(n, -1, dtype=np.int8); pat[2:] = patterns(c)
hs = renyi_entropy(pat, 25, 0.5)
disp = np.full(n, np.nan); disp[k:] = (c[k:] - c[:-k]) / np.maximum(atr_[k:], 1e-12)
fwd = np.full(n, np.nan); fwd[:-hz] = c[hz:] - c[:-hz]
year = np.array([int(s[:4]) for s in t])
ok = np.isfinite(fwd) & np.isfinite(hs) & np.isfinite(disp) & (atr_ > 0)
r = fwd / atr_; cost = spread / atr_
st = ok & (disp >= dlo) & (disp < dhi) & (hs >= hlo) & (hs < hhi)
print(f"{path.name} k={k} h={hz} state: disp in [{dlo},{dhi}) H in [{hlo},{hhi})")
print(f"{'year':>6} {'n':>6} {'mu':>8} {'t':>6} {'hit%':>6} {'cost':>6} {'net':>8} | {'uncond mu':>10} {'n_all':>7}")
for y in (2022, 2023, 2024, 2025, 2026):
    m = ok & st & (year == y); b = ok & (year == y)
    if m.sum() < 50: continue
    x = r[m]; mm = x.mean(); se = x.std(ddof=1) / np.sqrt(len(x))
    hit = (x > 0).mean() * 100
    cs = cost[m].mean()
    print(f"{y:>6} {len(x):>6d} {mm:>+8.4f} {mm/se:>+6.1f} {hit:>6.1f} {cs:>6.3f} {mm-cs:>+8.4f} | "
          f"{r[b].mean():>+10.4f} {b.sum():>7d}")
