#!/usr/bin/env python3
"""Comprehensive OOS 2026 Audit of ALL Yesterday's Predictive Developments + Pre-Breakout Predictor.

Evaluates strictly causally on EURUSD, XAUUSD, BTCUSD (M5 & M15), OOS = 2026:
  1. EntropyStateDrift (ESD: 18 cells = H_0.5 x NormVar x SMA50_trend, causal EWMA decay=0.995, h=4)
  2. EntropyDisplacementEA (EDE: 15 cells = Disp_k4 x H_0.5, causal EWMA decay=0.998, h=6)
  3. OrdinalTransitionEA (OTE: 6x6 Markov M[p_{t-1}, p_t], decay=0.9985):
       - Yesterday's buggy UP={0,1,5}
       - Bug-fixed UP={0,1,2}
       - Flow-weighted Markov M_w[p_{t-1}, p_t] with fixed UP={0,1,2}
  4. TransferEntropy TE(Volume -> Return, rolling 300 bars):
       - Does high TE separate breakout quality / directional persistence OOS?
  5. Pre-Breakout Box-Exit Predictor (INSIDE accumulation / before 10-bar box breaks!):
       Which side of the current 10-bar box [Lo10, Hi10] will be broken FIRST?
       Tests whether combining:
         - Position in box / micro-pressure (Close vs box midpoint & Volume-weighted CLV)
         - Fast & medium Flow-Weighted Signed Renyi (D0.5_W12, D0.5_W25) & Dip-absorption J_rev
         - Causal State-Drift (EDE/ESD) + Fixed Ordinal Transition M_w
       predicts WHICH border of the accumulation box breaks first AND forward conditional drift!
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
    rolling_norm_var,
    ordinal_triplets,
    weighted_renyi_decomposition,
)

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "yesterday_audit_oos2026.json"


def eval_esd_causal(c: np.ndarray, atr: np.ndarray, h_unw: np.ndarray, norm_var: np.ndarray,
                    te_mask: np.ndarray, sp_atr: np.ndarray, horizon: int = 4, decay: float = 0.995):
    """Exact 1:1 port of mq5/Indicators/EntropyStateDrift.mq5."""
    n = len(c)
    sma50 = pd.Series(c).rolling(50, min_periods=50).mean().to_numpy(np.float64)
    hb = np.where(h_unw <= 0.90, 0, np.where(h_unw <= 0.95, 1, 2))
    vb = np.where(norm_var <= 0.35, 0, np.where(norm_var <= 0.55, 1, 2))
    tr = np.where(c > sma50, 1, 0)
    cell = np.where(np.isfinite(sma50) & (atr > 0), hb * 6 + vb * 2 + tr, -1).astype(np.int32)

    g_sum = np.zeros(18, dtype=np.float64)
    g_sq = np.zeros(18, dtype=np.float64)
    g_n = np.zeros(18, dtype=np.float64)

    mu_arr = np.zeros(n, dtype=np.float64)
    t_arr = np.zeros(n, dtype=np.float64)

    for i in range(65 + horizon, n):
        src = i - horizon
        cs = cell[src]
        if 0 <= cs < 18 and atr[src] > 0:
            fwd = (c[i] - c[src]) / atr[src]
            g_sum[cs] = g_sum[cs] * decay + fwd
            g_sq[cs] = g_sq[cs] * decay + fwd * fwd
            g_n[cs] = g_n[cs] * decay + 1.0
        cur = cell[i]
        if 0 <= cur < 18 and g_n[cur] >= 40.0:
            m = g_sum[cur] / g_n[cur]
            v = max(1e-12, g_sq[cur] / g_n[cur] - m * m)
            se = np.sqrt(v / g_n[cur])
            mu_arr[i] = m
            t_arr[i] = m / se if se > 0 else 0.0

    # Score OOS 2026 on h=horizon forward return
    valid = te_mask & (np.arange(n) < n - horizon) & (atr > 0)
    fwd_real = np.zeros(n, dtype=np.float64)
    fwd_real[:-horizon] = (c[horizon:] - c[:-horizon]) / np.maximum(atr[:-horizon], 1e-12)

    res = {}
    for label, t_min in [("all_|t|>=1.5", 1.5), ("sig_|t|>=2.0", 2.0), ("beat_cost_|t|>=2_mu>=1.5sp", -1.0)]:
        if t_min > 0:
            m = valid & (np.abs(t_arr) >= t_min) & (fwd_real != 0)
        else:
            m = valid & (np.abs(t_arr) >= 2.0) & (np.abs(mu_arr) >= 1.5 * sp_atr) & (fwd_real != 0)
        idx = np.where(m)[0]
        if len(idx) < 20:
            res[label] = {"n_bars": int(len(idx)), "hit_pct": 0.0, "gross_atr": 0.0, "net_atr": 0.0}
            continue
        # Non-overlapping step=horizon
        picked = []
        nxt = -1
        for ix in idx:
            if ix >= nxt:
                picked.append(ix)
                nxt = ix + horizon
        p = np.array(picked)
        s = np.sign(mu_arr[p])
        g = s * fwd_real[p]
        net = g - sp_atr[p]
        res[label] = {
            "n_nonoverlap": int(len(p)),
            "hit_pct": round(float((g > 0).mean() * 100.0), 2),
            "gross_atr": round(float(g.mean()), 4),
            "net_atr": round(float(net.mean()), 4),
        }
    return res, mu_arr, t_arr


def eval_ede_causal(c: np.ndarray, atr: np.ndarray, h_val: np.ndarray,
                    te_mask: np.ndarray, sp_atr: np.ndarray,
                    k_disp: int = 4, horizon: int = 6, decay: float = 0.998,
                    lo_h: float = 0.945, hi_h: float = 0.972):
    """Exact 1:1 port of mq5/EntropyDisplacementEA.mq5."""
    n = len(c)
    q = np.zeros(n, dtype=np.float64)
    q[k_disp:] = (c[k_disp:] - c[:-k_disp]) / np.maximum(atr[k_disp:], 1e-12)
    db = np.where(q <= -2.0, 0, np.where(q <= -1.0, 1, np.where(q < 1.0, 2, np.where(q < 2.0, 3, 4))))
    hb = np.where(h_val <= lo_h, 0, np.where(h_val <= hi_h, 1, 2))
    cell = (db * 3 + hb).astype(np.int32)

    g_sum = np.zeros(15, dtype=np.float64)
    g_sq = np.zeros(15, dtype=np.float64)
    g_n = np.zeros(15, dtype=np.float64)

    mu_arr = np.zeros(n, dtype=np.float64)
    t_arr = np.zeros(n, dtype=np.float64)

    for i in range(40 + horizon, n):
        src = i - horizon
        cs = cell[src]
        if 0 <= cs < 15 and atr[src] > 0:
            fwd = (c[i] - c[src]) / atr[src]
            g_sum[cs] = g_sum[cs] * decay + fwd
            g_sq[cs] = g_sq[cs] * decay + fwd * fwd
            g_n[cs] = g_n[cs] * decay + 1.0
        cur = cell[i]
        if 0 <= cur < 15 and g_n[cur] >= 60.0:
            m = g_sum[cur] / g_n[cur]
            v = max(1e-12, g_sq[cur] / g_n[cur] - m * m)
            se = np.sqrt(v / g_n[cur])
            mu_arr[i] = m
            t_arr[i] = m / se if se > 0 else 0.0

    valid = te_mask & (np.arange(n) < n - horizon) & (atr > 0)
    fwd_real = np.zeros(n, dtype=np.float64)
    fwd_real[:-horizon] = (c[horizon:] - c[:-horizon]) / np.maximum(atr[:-horizon], 1e-12)

    res = {}
    for label, cond in [
        ("t>=2.0", np.abs(t_arr) >= 2.0),
        ("EDE_rule_t>=2_mu>=2sp", (np.abs(t_arr) >= 2.0) & (np.abs(mu_arr) >= np.maximum(0.05, 2.0 * sp_atr))),
    ]:
        idx = np.where(valid & cond & (fwd_real != 0))[0]
        picked = []
        nxt = -1
        for ix in idx:
            if ix >= nxt:
                picked.append(ix)
                nxt = ix + horizon
        if len(picked) < 15:
            res[label] = {"n_nonoverlap": len(picked), "hit_pct": 0.0, "gross_atr": 0.0, "net_atr": 0.0}
            continue
        p = np.array(picked)
        s = np.sign(mu_arr[p])
        g = s * fwd_real[p]
        net = g - sp_atr[p]
        res[label] = {
            "n_nonoverlap": int(len(p)),
            "hit_pct": round(float((g > 0).mean() * 100.0), 2),
            "gross_atr": round(float(g.mean()), 4),
            "net_atr": round(float(net.mean()), 4),
        }
    return res, mu_arr, t_arr


def eval_ote_causal(c: np.ndarray, pat: np.ndarray, w_flow: np.ndarray,
                    atr: np.ndarray, te_mask: np.ndarray, sp_atr: np.ndarray,
                    decay: float = 0.9985):
    """Exact causal evaluation of OrdinalTransitionEA (Buggy {0,1,5} vs Fixed {0,1,2} vs Flow-Weighted)."""
    n = len(c)
    M_unw = np.zeros((6, 6), dtype=np.float64)
    M_flw = np.zeros((6, 6), dtype=np.float64)

    u_bug = np.zeros(n, dtype=np.float64)
    u_fix = np.zeros(n, dtype=np.float64)
    u_flw = np.zeros(n, dtype=np.float64)
    t_flw = np.zeros(n, dtype=np.float64)

    up_bug = np.array([1, 1, -1, -1, -1, 1], dtype=np.float64)
    up_fix = np.array([1, 1, 1, -1, -1, -1], dtype=np.float64)

    for i in range(3, n):
        p0, p1 = pat[i - 1], pat[i]
        if p0 >= 0 and p1 >= 0:
            M_unw *= decay
            M_flw *= decay
            M_unw[p0, p1] += 1.0
            M_flw[p0, p1] += w_flow[i]

            rs_u = M_unw[p1].sum()
            rs_w = M_flw[p1].sum()
            if rs_u >= 80.0:
                pr_u = M_unw[p1] / rs_u
                u_bug[i] = float(np.dot(pr_u, up_bug))
                u_fix[i] = float(np.dot(pr_u, up_fix))
            if rs_w >= 80.0:
                pr_w = M_flw[p1] / rs_w
                uw = float(np.dot(pr_w, up_fix))
                u_flw[i] = uw
                # Effective sample size of row p1
                t_flw[i] = uw / np.sqrt(max(1e-9, (1.0 - uw * uw) / max(rs_u, 1.0)))

    # Note: pattern(t+1) covers (C_{t-1}, C_t, C_{t+1}), so pat(t+1) being net-UP means C_{t+1} >= C_{t-1}.
    # For actual tradable forward return from C_t, we MUST test C_{t+1} - C_t and C_{t+3} - C_t!
    fwd1 = np.zeros(n, dtype=np.float64)
    fwd1[:-1] = (c[1:] - c[:-1]) / np.maximum(atr[:-1], 1e-12)
    fwd3 = np.zeros(n, dtype=np.float64)
    fwd3[:-3] = (c[3:] - c[:-3]) / np.maximum(atr[:-3], 1e-12)

    out = {}
    for name, u_vec in [("Buggy_{0,1,5}", u_bug), ("Fixed_{0,1,2}", u_fix), ("FlowWeighted_Fixed", u_flw)]:
        m1 = te_mask & (np.arange(n) < n - 3) & (np.abs(u_vec) > 1e-4) & (fwd1 != 0)
        m_sig = m1 & (np.abs(u_vec) >= 0.08)
        out[name] = {
            "all_h1_hit_pct": round(float((np.sign(u_vec[m1]) == np.sign(fwd1[m1])).mean() * 100.0), 2) if m1.sum() else 0.0,
            "sig_u>=0.08_n": int(m_sig.sum()),
            "sig_h1_hit_pct": round(float((np.sign(u_vec[m_sig]) == np.sign(fwd1[m_sig])).mean() * 100.0), 2) if m_sig.sum() > 20 else 0.0,
            "sig_h3_hit_pct": round(float((np.sign(u_vec[m_sig]) == np.sign(fwd3[m_sig])).mean() * 100.0), 2) if m_sig.sum() > 20 else 0.0,
            "sig_h3_gross_atr": round(float((np.sign(u_vec[m_sig]) * fwd3[m_sig]).mean()), 4) if m_sig.sum() > 20 else 0.0,
        }
    return out, u_flw, t_flw


def box_first_break_target(h: np.ndarray, l: np.ndarray, box_hi: np.ndarray, box_lo: np.ndarray, max_look: int = 24) -> np.ndarray:
    """For every bar currently INSIDE [box_lo, box_hi], returns +1 if future High > box_hi BEFORE Low < box_lo, -1 if Low < box_lo first."""
    n = len(h)
    vend = n - max_look
    b_hi = box_hi[:vend]
    b_lo = box_lo[:vend]
    done = np.zeros(vend, dtype=bool)
    out = np.zeros(vend, dtype=np.int8)
    for s in range(1, max_look + 1):
        hi = h[s: vend + s]
        lo = l[s: vend + s]
        hu = (~done) & (hi > b_hi)
        hd = (~done) & (lo < b_lo)
        both = hu & hd
        ou = hu & (~hd)
        od = hd & (~hu)
        if both.any():
            done[both] = True
            out[both] = 0
        if ou.any():
            done[ou] = True
            out[ou] = 1
        if od.any():
            done[od] = True
            out[od] = -1
    return np.concatenate([out, np.zeros(n - vend, dtype=np.int8)])


def symmetric_barrier_1atr(h: np.ndarray, l: np.ndarray, c: np.ndarray, atr: np.ndarray,
                           dist_atr: float = 1.0, max_look: int = 16) -> np.ndarray:
    """Pure symmetric race from current Close: +1 if Close + dist*ATR hit before Close - dist*ATR!
    Notice: unlike box-border break, this starts AT EXACT EQUAL DISTANCE (+1 ATR vs -1 ATR) from Close_t,
    so geometric proximity to top/bottom of box CANNOT cheat!
    """
    n = len(c)
    vend = n - max_look
    up = c[:vend] + dist_atr * atr[:vend]
    dn = c[:vend] - dist_atr * atr[:vend]
    done = np.zeros(vend, dtype=bool)
    out = np.zeros(vend, dtype=np.int8)
    for s in range(1, max_look + 1):
        hi = h[s: vend + s]
        lo = l[s: vend + s]
        hu = (~done) & (hi >= up)
        hd = (~done) & (lo <= dn)
        both = hu & hd
        ou = hu & (~hd)
        od = hd & (~hu)
        if both.any():
            done[both] = True
            out[both] = 0
        if ou.any():
            done[ou] = True
            out[ou] = 1
        if od.any():
            done[od] = True
            out[od] = -1
    return np.concatenate([out, np.zeros(n - vend, dtype=np.int8)])


def rolling_vwap_pressure(h: np.ndarray, l: np.ndarray, c: np.ndarray, v: np.ndarray, atr: np.ndarray, win: int = 10):
    typ = (h + l + c) / 3.0
    vv = np.maximum(v, 1.0)
    tv = typ * vv
    cs_tv = np.concatenate([[0.0], np.cumsum(tv)])
    cs_v = np.concatenate([[0.0], np.cumsum(vv)])
    vwap = c.copy()
    vwap[win - 1:] = (cs_tv[win:] - cs_tv[:-win]) / (cs_v[win:] - cs_v[:-win])
    z_vwap = (c - vwap) / np.maximum(atr, 1e-12)

    rng = np.maximum(h - l, 1e-12)
    clv = ((c - l) - (h - c)) / rng
    cs_vc = np.concatenate([[0.0], np.cumsum(vv * clv)])
    p_clv = np.zeros(len(c), dtype=np.float64)
    p_clv[win - 1:] = (cs_vc[win:] - cs_vc[:-win]) / (cs_v[win:] - cs_v[:-win])
    return z_vwap, p_clv


def run_symbol(sym: str, path: Path, point: float, tf_min: int):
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
    norm_var = rolling_norm_var(c, atr, 25, point)
    pat = ordinal_triplets(c)

    step_amp = np.zeros(n, dtype=np.float64)
    step_amp[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    v_rel = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = step_amp * v_rel + 1e-6

    d10 = weighted_renyi_decomposition(pat, w_flow, 10)
    d25 = weighted_renyi_decomposition(pat, w_flow, 25)

    # Unweighted H0.5 for exact ESD/EDE reproduction
    d25_unw = weighted_renyi_decomposition(pat, np.ones(n, dtype=np.float64), 25)

    years = t.dt.year.to_numpy(np.int32)
    te_m = (np.arange(n) >= 350) & (years == 2026) & (atr > point)

    esd_res, esd_mu, esd_t = eval_esd_causal(c, atr, d25_unw["h05"], norm_var, te_m, sp_atr, 4, 0.995)
    ede_res, ede_mu, ede_t = eval_ede_causal(c, atr, d25_unw["h05"], te_m, sp_atr, 4, 6, 0.998, 0.945, 0.972)
    # Also test EDE with Flow-Weighted H0.5 terciles!
    ede_flw_res, ede_w_mu, ede_w_t = eval_ede_causal(c, atr, d25["h05"], te_m, sp_atr, 4, 6, 0.997, 0.88, 0.94)
    ote_res, ote_u, ote_t = eval_ote_causal(c, pat, w_flow, atr, te_m, sp_atr, 0.9985)

    # --- Pre-Breakout Box Analysis (10-bar closed box [box_lo, box_hi]) ---
    box_hi = pd.Series(h).rolling(10, min_periods=10).max().to_numpy(np.float64)
    box_lo = pd.Series(l).rolling(10, min_periods=10).min().to_numpy(np.float64)
    box_w_atr = np.nan_to_num((box_hi - box_lo) / np.maximum(atr, point), nan=3.0)
    box_pos = np.nan_to_num(2.0 * (c - box_lo) / np.maximum(box_hi - box_lo, point) - 1.0, nan=0.0)  # [-1..+1]

    y_box_first = box_first_break_target(h, l, box_hi, box_lo, 24)
    y_sym_1atr = symmetric_barrier_1atr(h, l, c, atr, 1.0, 16)

    z_vwap10, p_clv10 = rolling_vwap_pressure(h, l, c, v, atr, 10)

    # Inside quiet / unspent box:
    med_bw = float(np.nanmedian(box_w_atr[te_m]))
    in_box = te_m & (box_w_atr <= med_bw * 1.15)

    # Test A: Which border of the 10-bar accumulation box breaks FIRST?
    # Notice:
    #   1) Pure geometric Brownian threshold from position `box_pos` in [-1, 1]: P_geom(UP) = 0.5 * (1 + box_pos)
    #   2) Microstructure Pressure Score: S_flow = 0.45*p_clv10 + 0.35*d10["sr05"] + 0.20*np.tanh(z_vwap10)
    #   3) Combined Box-Breakout Probability: P_box(UP) = clip(0.5 + 0.32*box_pos + 0.22*S_flow + 0.12*ote_u, 0.05, 0.95)
    s_flow = 0.45 * p_clv10 + 0.35 * d10["sr05"] + 0.20 * np.tanh(z_vwap10)
    p_box_up = np.clip(0.5 + 0.30 * box_pos + 0.22 * s_flow + 0.12 * ote_u, 0.05, 0.95)

    # Crucial hard test: what when price is NEAR THE MIDDLE OF THE BOX (|box_pos| <= 0.35, so geometry can't help!),
    # OR on the SYMMETRIC +/- 1.0 ATR race from Close_t?
    mid_box = in_box & (np.abs(box_pos) <= 0.35)

    pre_brk = {}
    for name, mask_sel, score_vec, target_vec in [
        ("BoxFirstBreak_AllInBox_P>=58%", in_box & (y_box_first != 0) & (np.abs(p_box_up - 0.5) >= 0.08), p_box_up - 0.5, y_box_first),
        ("BoxFirstBreak_AllInBox_P>=65%", in_box & (y_box_first != 0) & (np.abs(p_box_up - 0.5) >= 0.15), p_box_up - 0.5, y_box_first),
        ("BoxFirstBreak_DEAD_CENTER_|pos|<=0.35_Flow", mid_box & (y_box_first != 0) & (np.abs(s_flow) >= 0.12), s_flow, y_box_first),
        ("Symmetric_1ATR_InBox_Flow>=0.15", in_box & (y_sym_1atr != 0) & (np.abs(s_flow) >= 0.15), s_flow, y_sym_1atr),
        ("Symmetric_1ATR_InBox_OTE_Flow", in_box & (y_sym_1atr != 0) & (np.abs(0.6*s_flow + 0.4*ote_u) >= 0.12), 0.6*s_flow + 0.4*ote_u, y_sym_1atr),
        ("Symmetric_1ATR_AllBars_EDE_w_t>=2", te_m & (y_sym_1atr != 0) & (np.abs(ede_w_t) >= 2.0), ede_w_mu, y_sym_1atr),
        ("Symmetric_1ATR_AllBars_ESD_t>=2", te_m & (y_sym_1atr != 0) & (np.abs(esd_t) >= 2.0), esd_mu, y_sym_1atr),
    ]:
        idx = np.where(mask_sel)[0]
        if len(idx) < 25:
            pre_brk[name] = {"n": int(len(idx)), "hit_pct": 0.0}
        else:
            hit = float((np.sign(score_vec[idx]) == target_vec[idx]).mean() * 100.0)
            pre_brk[name] = {"n": int(len(idx)), "hit_pct": round(hit, 2)}

    return {
        "ESD_EntropyStateDrift": esd_res,
        "EDE_EntropyDisplacement_Unweighted": ede_res,
        "EDE_EntropyDisplacement_FlowWeighted": ede_flw_res,
        "OTE_OrdinalTransition": ote_res,
        "PreBreakout_Tests": pre_brk,
    }


def main():
    datasets = [
        ("EURUSD", DATA_DIR / "eurm1.csv", 1e-5),
        ("XAUUSD", DATA_DIR / "xaum1.csv", 1e-3),
        ("BTCUSD", DATA_DIR / "btcm1.csv", 1e-2),
    ]
    out = {}
    for sym, path, pt in datasets:
        for tf in (5, 15):
            k = f"{sym}_M{tf}"
            r = run_symbol(sym, path, pt, tf)
            out[k] = r
            print(f"\n==================== {k} (OOS 2026) ====================")
            print("  [1] EntropyStateDrift (ESD):", r["ESD_EntropyStateDrift"])
            print("  [2] EntropyDisplacement (EDE unw):", r["EDE_EntropyDisplacement_Unweighted"])
            print("  [3] EntropyDisplacement (EDE flow):", r["EDE_EntropyDisplacement_FlowWeighted"])
            print("  [4] OrdinalTransition (OTE):", r["OTE_OrdinalTransition"])
            print("  [5] Pre-Breakout & Symmetric +/-1 ATR:")
            for pk, pv in r["PreBreakout_Tests"].items():
                print(f"      {pk:44s} -> n={pv['n']:5d} | Hit = {pv['hit_pct']:5.2f}%")

    OUT_JSON.write_text(json.dumps(out, indent=2), encoding="utf-8")
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
