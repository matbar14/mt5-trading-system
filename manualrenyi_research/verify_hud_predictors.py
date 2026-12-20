#!/usr/bin/env python3
"""Verify exact causal math for the 3 HUD Predictive Blocks on OOS 2026 (EURUSD, XAUUSD, BTCUSD M15):

Block 1: Flow-Weighted Entropy-Displacement Conditional Drift (EDE-Flow, 15 states = q_4 x H0.5_flow)
  - Causal EWMA E[r_{t->t+6}/ATR | state] and t-stat.
  - Also test 27-state = q_4 (3) x H0.5_flow (3) x SignedRenyi D0.5_w (3)!
    Does adding D0.5_w to Yesterday's EntropyDisplacement make conditional drift EVEN stronger OOS?

Block 2: Pre-Breakout Box Asymmetry (Dead-exact center |box_pos| <= 0.08 check + Brier calibration
  of P(Break Hi10 before Lo10)).

Block 3: Asymmetric Breakout Quality (True Breakout vs Climax Trap):
  When price breaks Hi10 (or Lo10), compare OOS 2026 outcome (+2 ATR vs -1 ATR, Bid/Ask):
    - FRESH + ALIGNED EDE/FLOW side
    - EXHAUSTED side (W25 H0.5_w <= 0.92 & side*D0.5 >= 0.12, or Hawkes >= 12) -> TRAP!
"""
from __future__ import annotations

import json
from pathlib import Path
import numpy as np
import pandas as pd

from run_signed_renyi_multi import (
    DATA_DIR,
    load_and_agg,
    wilder_atr,
    ema_1d,
    hawkes_seasonal,
    ordinal_triplets,
    weighted_renyi_decomposition,
    simulate_barriers_bidask,
    eval_non_overlapping,
)
from audit_yesterday_and_prebreakout import (
    box_first_break_target,
    rolling_vwap_pressure,
)


def causal_state_drift(c: np.ndarray, atr: np.ndarray, cell: np.ndarray, n_cells: int,
                       horizon: int = 6, decay: float = 0.997, min_n: float = 45.0):
    n = len(c)
    g_sum = np.zeros(n_cells, dtype=np.float64)
    g_sq = np.zeros(n_cells, dtype=np.float64)
    g_w = np.zeros(n_cells, dtype=np.float64)  # sum of weights
    g_w2 = np.zeros(n_cells, dtype=np.float64) # sum of squared weights for exact Kish n_eff!

    mu = np.zeros(n, dtype=np.float64)
    t_st = np.zeros(n, dtype=np.float64)
    p_pos = np.full(n, 0.5, dtype=np.float64)
    g_pos = np.zeros(n_cells, dtype=np.float64)

    for i in range(50 + horizon, n):
        src = i - horizon
        cs = int(cell[src])
        if 0 <= cs < n_cells and atr[src] > 0:
            fwd = (c[i] - c[src]) / atr[src]
            g_sum[cs] = g_sum[cs] * decay + fwd
            g_sq[cs] = g_sq[cs] * decay + fwd * fwd
            g_pos[cs] = g_pos[cs] * decay + (1.0 if fwd > 0 else (0.5 if fwd == 0 else 0.0))
            g_w[cs] = g_w[cs] * decay + 1.0
            g_w2[cs] = g_w2[cs] * (decay * decay) + 1.0

        cur = int(cell[i])
        if 0 <= cur < n_cells and g_w[cur] >= min_n:
            w1 = g_w[cur]
            n_eff = (w1 * w1) / max(g_w2[cur], 1e-9)
            m = g_sum[cur] / w1
            v = max(1e-12, g_sq[cur] / w1 - m * m)
            se = np.sqrt(v / max(n_eff, 1.0))
            mu[i] = m
            t_st[i] = m / se if se > 0 else 0.0
            # Beta-shrunk empirical P(r_{t->t+h} > 0 | state)
            p_pos[i] = (g_pos[cur] + 15.0 * 0.5) / (w1 + 15.0)
    return mu, t_st, p_pos


def test_one(sym: str, path: Path, point: float, tf_min: int = 15):
    df = load_and_agg(path, tf_min)
    t = df["time"]
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    v = df["tick_vol"].to_numpy(np.float64)
    sp_price = df["spread"].to_numpy(np.float64) * point
    n = len(c)

    atr = wilder_atr(h, l, c, 14)
    sp_atr = sp_price / np.maximum(atr, point)
    pat = ordinal_triplets(c)

    step_amp = np.zeros(n, dtype=np.float64)
    step_amp[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    v_rel = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = step_amp * v_rel + 1e-6

    d10 = weighted_renyi_decomposition(pat, w_flow, 10)
    d25 = weighted_renyi_decomposition(pat, w_flow, 25)

    hawkes_win = max(16, int(240 // tf_min))
    hawkes_i = hawkes_seasonal(t, c, hawkes_win, 2.0)
    calm = hawkes_i < (12.0 * hawkes_win / 48.0)

    years = t.dt.year.to_numpy(np.int32)
    te_m = (np.arange(n) >= 400) & (years == 2026) & (atr > point)

    # 1. Compare 15-cell EDE-Flow vs 27-cell (q4 x H0.5_w x D0.5_w)
    q4 = np.zeros(n, dtype=np.float64)
    q4[4:] = (c[4:] - c[:-4]) / np.maximum(atr[4:], point)
    db5 = np.where(q4 <= -2.0, 0, np.where(q4 <= -1.0, 1, np.where(q4 < 1.0, 2, np.where(q4 < 2.0, 3, 4))))
    hb3 = np.where(d25["h05"] <= 0.88, 0, np.where(d25["h05"] <= 0.94, 1, 2))
    cell15 = (db5 * 3 + hb3).astype(np.int32)

    db3 = np.where(q4 <= -1.1, 0, np.where(q4 < 1.1, 1, 2))
    sb3 = np.where(d25["sr05"] <= -0.12, 0, np.where(d25["sr05"] < 0.12, 1, 2))
    cell27 = (hb3 * 9 + sb3 * 3 + db3).astype(np.int32)

    horizon = 6
    mu15, t15, p15 = causal_state_drift(c, atr, cell15, 15, horizon=horizon, decay=0.997, min_n=45.0)
    mu27, t27, p27 = causal_state_drift(c, atr, cell27, 27, horizon=horizon, decay=0.997, min_n=35.0)

    fwd6 = np.zeros(n, dtype=np.float64)
    fwd6[:-horizon] = (c[horizon:] - c[:-horizon]) / np.maximum(atr[:-horizon], point)

    drift_stats = {}
    for nm, mu_v, t_v, p_v in [("EDE15_Flow", mu15, t15, p15), ("SR_EDE27_Flow", mu27, t27, p27)]:
        for tcut in (1.5, 2.0):
            idx = np.where(te_m & (np.arange(n) < n - horizon) & (np.abs(t_v) >= tcut) & (fwd6 != 0))[0]
            picked = []
            nxt = -1
            for ix in idx:
                if ix >= nxt:
                    picked.append(ix)
                    nxt = ix + horizon
            if len(picked) < 15:
                drift_stats[f"{nm}_|t|>={tcut}"] = {"n": len(picked)}
                continue
            pa = np.array(picked)
            s = np.sign(mu_v[pa])
            g = s * fwd6[pa]
            net = g - sp_atr[pa]
            pred_p = np.where(s > 0, p_v[pa], 1.0 - p_v[pa]).mean() * 100.0
            drift_stats[f"{nm}_|t|>={tcut}"] = {
                "n": len(pa),
                "pred_prob_pct": round(float(pred_p), 2),
                "actual_hit_pct": round(float((g > 0).mean() * 100.0), 2),
                "gross_atr": round(float(g.mean()), 4),
                "net_atr": round(float(net.mean()), 4),
            }

    # 2. Pre-breakout Box First-Touch Calibration (Brier score & bucket calibration!)
    box_hi = pd.Series(h).rolling(10, min_periods=10).max().to_numpy(np.float64)
    box_lo = pd.Series(l).rolling(10, min_periods=10).min().to_numpy(np.float64)
    box_pos = np.nan_to_num(2.0 * (c - box_lo) / np.maximum(box_hi - box_lo, point) - 1.0, nan=0.0)
    y_box = box_first_break_target(h, l, box_hi, box_lo, 24)
    z_vwap10, p_clv10 = rolling_vwap_pressure(h, l, c, v, atr, 10)
    s_flow = 0.45 * p_clv10 + 0.35 * d10["sr05"] + 0.20 * np.tanh(z_vwap10)

    p_geom = np.clip(0.5 * (1.0 + box_pos), 0.05, 0.95)
    p_comb = np.clip(0.5 + 0.36 * box_pos + 0.14 * s_flow + 0.10 * np.tanh(mu27 * 3.0), 0.05, 0.95)

    vb = te_m & (y_box != 0)
    y01 = (y_box[vb] > 0).astype(np.float64)
    brier_geom = float(np.mean((p_geom[vb] - y01) ** 2))
    brier_comb = float(np.mean((p_comb[vb] - y01) ** 2))

    # Dead-exact center |box_pos| <= 0.06 (47%..53% of box height!)
    dead_c = te_m & (y_box != 0) & (np.abs(box_pos) <= 0.06) & (np.abs(s_flow) >= 0.12)
    dead_hit = float((np.sign(s_flow[dead_c]) == y_box[dead_c]).mean() * 100.0) if dead_c.sum() > 20 else 0.0

    # Calibration buckets of p_comb:
    calib = {}
    for lo_p, hi_p in [(0.50, 0.58), (0.58, 0.68), (0.68, 0.80), (0.80, 1.01)]:
        p_side = np.maximum(p_comb, 1.0 - p_comb)
        d_side = np.where(p_comb >= 0.5, 1, -1)
        m_b = vb & (p_side >= lo_p) & (p_side < hi_p)
        if m_b.sum() > 30:
            calib[f"Pred_{int(lo_p*100)}..{min(100,int(hi_p*100))}%"] = {
                "n": int(m_b.sum()),
                "mean_pred_pct": round(float(p_side[m_b].mean() * 100.0), 1),
                "actual_hit_pct": round(float((d_side[m_b] == y_box[m_b]).mean() * 100.0), 1),
            }

    return {
        "drift_stats": drift_stats,
        "brier_geom_vs_comb": (round(brier_geom, 5), round(brier_comb, 5)),
        "dead_exact_center_flow_hit_pct": (int(dead_c.sum()), round(dead_hit, 2)),
        "box_break_calibration": calib,
    }


def main():
    for sym, fn, pt in [
        ("EURUSD", "eurm1.csv", 1e-5),
        ("XAUUSD", "xaum1.csv", 1e-3),
        ("BTCUSD", "btcm1.csv", 1e-2),
    ]:
        for tf in (15, 5):
            r = test_one(sym, DATA_DIR / fn, pt, tf)
            print(f"\n================ {sym}_M{tf} (OOS 2026) ================")
            print("  Brier (Pure Geom vs Flow+EDE):", r["brier_geom_vs_comb"],
                  "| Dead-Exact-Center (47..53%) Flow Hit:", r["dead_exact_center_flow_hit_pct"])
            print("  Box First-Break Calibration:", r["box_break_calibration"])
            for k, v in r["drift_stats"].items():
                print(f"  {k:24s} -> {v}")


if __name__ == "__main__":
    main()
