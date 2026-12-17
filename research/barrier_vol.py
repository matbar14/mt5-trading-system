#!/usr/bin/env python3
"""Barrier race with a volume-pressure state: does order-flow imbalance pay?

P_t = sum(v_k * sign(dC_k)) / sum(v_k) over a window  (tick-volume pressure)
State = (|z| bucket, sign z, P tercile); rules FADE / FOLLOW as in barrier_states.
Usage: barrier_vol.py <csv> <point> <agg> <tp> <sl> <maxbars> [w] [ema]
"""
import sys
from pathlib import Path
import numpy as np
sys.path.insert(0, str(Path(__file__).parent))
from forward_info import patterns, rolling_atr, renyi_entropy
from fade_states import ema

def load_all(path, point):
    raw = path.read_text().splitlines()
    rows = [x.split(";") for x in raw[1:] if x.count(";") >= 6]
    a = np.array([[float(v) for v in r[1:7]] for r in rows])
    return (a[:, 0], a[:, 1], a[:, 2], a[:, 3], a[:, 4] * point, a[:, 4])

def main():
    path = Path(sys.argv[1]); point = float(sys.argv[2]); agg = int(sys.argv[3])
    tp = float(sys.argv[4]); sl = float(sys.argv[5]); mb = int(sys.argv[6])
    w = int(sys.argv[7]) if len(sys.argv) > 7 else 100
    ema_n = int(sys.argv[8]) if len(sys.argv) > 8 else 50
    o, h, l, c, spread, vol = load_all(path, point)
    n = len(c)//agg*agg
    c = c[:n].reshape(-1, agg)[:, -1]; h = h[:n].reshape(-1, agg).max(axis=1)
    l = l[:n].reshape(-1, agg).min(axis=1); vol = vol[:n].reshape(-1, agg).sum(axis=1)
    spread = spread[:n].reshape(-1, agg).mean(axis=1)
    N = len(c)
    atr_ = rolling_atr(h, l, c, 14)
    dc = np.diff(c, prepend=c[0])
    signed_v = vol * np.sign(dc)
    cs1 = np.cumsum(signed_v)
    cs2 = np.cumsum(vol)
    P = np.full(N, np.nan)
    P[w:] = (cs1[w:] - cs1[:-w]) / np.maximum(1e-9, cs2[w:] - cs2[:-w])
    z = (c - ema(c, ema_n)) / np.maximum(atr_, 1e-12)
    ok = np.isfinite(P) & np.isfinite(z) & (atr_ > 0)
    pq = np.quantile(P[ok], [1/3, 2/3])
    pb = np.digitize(P, pq); zb = np.digitize(np.abs(z), [1.0, 2.0])
    idx = np.where(ok & (np.abs(z) >= 1.0))[0]
    idx = idx[idx < N - mb - 1]
    res = {}
    for i in idx:
        a = atr_[i]
        for rule in ("fade", "follow"):
            side = -np.sign(z[i]) if rule == "fade" else np.sign(z[i])
            up = c[i] + side*tp*a; dn = c[i] - side*sl*a
            out = 0.0
            for j in range(i+1, min(i+mb+1, N)):
                if side > 0:
                    if h[j] >= up: out = tp; break
                    if l[j] <= dn: out = -sl; break
                else:
                    if l[j] <= up: out = tp; break
                    if h[j] >= dn: out = -sl; break
            res.setdefault((rule, int(np.sign(z[i])), zb[i], pb[i]), []).append(out)
    cost = float(np.nanmean(spread[ok]/atr_[ok]))
    print(f"\n=== {path.name} agg={agg} TP={tp} SL={sl} w={w} Pterciles={np.round(pq,3)} cost/ATR={cost:.3f} signals={len(idx)}")
    print(f"{'rule':>7} {'side':>6} {'|z|':>4} {'P':>2} {'n':>7} {'TP%':>6} {'exp':>7} {'exp-cost':>9} {'t':>6}")
    rows = []
    for k, v in res.items():
        v = np.array(v)
        if len(v) < 300: continue
        e = v.mean(); t = e/(v.std(ddof=1)/np.sqrt(len(v))) if v.std() > 0 else 0
        rows.append((k[0], k[1], k[2], k[3], len(v), (v > 0).mean()*100, e, e-cost, t))
    rows.sort(key=lambda x: -x[6])
    for r in rows[:16]:
        print(f"{r[0]:>7} {'long' if r[1]>0 else 'short':>6} {r[2]:>4} {r[3]:>2} {r[4]:>7d} {r[5]:>6.1f} {r[6]:>+7.3f} {r[7]:>+9.3f} {r[8]:>+6.1f}")
if __name__ == "__main__":
    main()
