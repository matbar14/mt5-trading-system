#!/usr/bin/env python3
"""H1 (60m) and H4 (240m) Multi-Instrument OOS 2026 Test Suite (EURUSD, XAUUSD, BTCUSD).

Evaluates strictly causally (Train <= 2025 -> Blind OOS Test 2026) with exact Bid/Ask,
Ask-buffered short stops, and open-gap slippage:
  1. OLD_ST_Flip         - Classic SuperTrend flip in low-entropy regime
  2. SR05_Ignition       - Flow-Weighted Signed Renyi D_0.5 ignition + SuperTrend ride
  3. HighH_Fade          - High-Entropy stretch reversion (|z_EMA24| >= 1.8 + turn + CLV)
  4. EDE15_Flow          - Causal 15-state Flow-Weighted Entropy x Displacement drift (|t| >= 2.0)
  5. PreBreakout_Box     - 10-bar box first-break Brier calibration & dead-center flow hit
  6. Unified_Calib_ER    - Self-calibrating non-overlapping Bayesian E[R] selector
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
    supertrend,
    rolling_norm_var,
    hawkes_seasonal,
    ordinal_triplets,
    weighted_renyi_decomposition,
    simulate_barriers_bidask,
    eval_non_overlapping,
)
from audit_yesterday_and_prebreakout import box_first_break_target, rolling_vwap_pressure
from verify_hud_predictors import causal_state_drift

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "h1_h4_oos2026.json"


def sim_st_ride_honest(entry_sig: np.ndarray, mask: np.ndarray, o: np.ndarray, h: np.ndarray,
                       l: np.ndarray, c: np.ndarray, atr: np.ndarray, sp_price: np.ndarray,
                       st_dir: np.ndarray, st_val: np.ndarray, max_bars: int = 96) -> dict:
    """Honest non-overlapping SuperTrend-trailing simulation with open-gap slippage & Ask-buffered short stops."""
    n = len(c)
    idx = np.where(mask & (entry_sig != 0) & (np.arange(n) < n - 4))[0]
    rs = []
    nxt = -1
    for i in idx:
        if i < nxt:
            continue
        side = int(entry_sig[i])
        a = max(atr[i], 1e-12)
        sp_i = sp_price[i]
        if side > 0:
            entry = c[i] + sp_i
            raw_sl = min(st_val[i], c[i] - 1.5 * a) if (st_dir[i] > 0 and st_val[i] < c[i]) else (c[i] - 2.0 * a)
            r_dist = max(entry - raw_sl, 1.5 * a)
            sl = entry - r_dist
        else:
            entry = c[i]
            raw_sl = max(st_val[i] + sp_i, c[i] + 1.5 * a) if (st_dir[i] < 0 and st_val[i] > c[i]) else (c[i] + 2.0 * a + sp_i)
            r_dist = max(raw_sl - entry, 1.5 * a)
            sl = entry + r_dist

        exit_j = min(n - 1, i + max_bars)
        r_out = 0.0
        for j in range(i + 1, min(n, i + max_bars + 1)):
            sp_j = sp_price[j]
            if side > 0:
                if l[j] <= sl:
                    fill = min(sl, o[j])
                    r_out = (fill - entry) / r_dist
                    exit_j = j
                    break
                if st_dir[j] < 0 and c[j] <= sl:
                    r_out = (c[j] - entry) / r_dist
                    exit_j = j
                    break
                if j == i + max_bars:
                    r_out = (c[j] - entry) / r_dist
                    exit_j = j
                    break
                if st_dir[j] > 0 and st_val[j] > sl and st_val[j] < c[j]:
                    sl = st_val[j]
            else:
                ask_o = o[j] + sp_j
                ask_h = h[j] + sp_j
                ask_c = c[j] + sp_j
                st_ask = st_val[j] + sp_j
                if ask_h >= sl:
                    fill = max(sl, ask_o)
                    r_out = (entry - fill) / r_dist
                    exit_j = j
                    break
                if st_dir[j] > 0 and ask_c >= sl:
                    r_out = (entry - ask_c) / r_dist
                    exit_j = j
                    break
                if j == i + max_bars:
                    r_out = (entry - ask_c) / r_dist
                    exit_j = j
                    break
                if st_dir[j] < 0 and st_ask < sl and st_ask > ask_c:
                    sl = st_ask
        rs.append(r_out)
        nxt = exit_j + 1

    if len(rs) < 5:
        return {"n": len(rs), "mean_r": 0.0, "sum_r": 0.0, "pf": 0.0, "wr": 0.0, "t": 0.0}
    arr = np.array(rs, dtype=np.float64)
    gp = float(arr[arr > 0].sum())
    gl = float(-arr[arr < 0].sum())
    pf = gp / gl if gl > 1e-9 else 0.0
    sd = float(arr.std(ddof=1)) if len(arr) > 1 else 0.0
    t_stat = float(arr.mean() / (sd / np.sqrt(len(arr)))) if sd > 1e-12 else 0.0
    return {
        "n": int(len(arr)),
        "mean_r": round(float(arr.mean()), 4),
        "sum_r": round(float(arr.sum()), 2),
        "pf": round(pf, 3),
        "wr": round(float((arr > 0).mean() * 100.0), 1),
        "t": round(t_stat, 2),
    }


def run_tf(sym: str, path: Path, point: float, tf_min: int, is_24_7: bool) -> dict:
    df = load_and_agg(path, tf_min)
    t = df["time"]
    o = df["open"].to_numpy(np.float64)
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    v = df["tick_vol"].to_numpy(np.float64)
    sp_price = df["spread"].to_numpy(np.float64) * point
    n = len(c)

    atr = wilder_atr(h, l, c, 14)
    sp_atr = sp_price / np.maximum(atr, point)

    st_mult = 3.5 if tf_min <= 60 else 3.0
    h_cut = 0.92
    # st_dir, st_val
    hl = 0.5 * (h + l)
    raw_u = hl + st_mult * atr
    raw_l = hl - st_mult * atr
    st_dir = np.ones(n, dtype=np.int8)
    st_val = np.zeros(n, dtype=np.float64)
    upper = raw_u[0]
    lower = raw_l[0]
    d_cur = 1
    for i in range(n):
        if i < 14:
            upper = raw_u[i]
            lower = raw_l[i]
            d_cur = 1 if c[i] >= hl[i] else -1
        else:
            pu, pl, pd_ = upper, lower, d_cur
            upper = min(raw_u[i], pu) if c[i - 1] <= pu else raw_u[i]
            lower = max(raw_l[i], pl) if c[i - 1] >= pl else raw_l[i]
            if pd_ == 1 and c[i] < lower:
                d_cur = -1
            elif pd_ == -1 and c[i] > upper:
                d_cur = 1
        st_dir[i] = d_cur
        st_val[i] = lower if d_cur > 0 else upper

    st_flip = np.zeros(n, dtype=np.int8)
    st_flip[1:] = np.where(st_dir[1:] != st_dir[:-1], st_dir[1:], 0)

    norm_var = rolling_norm_var(c, atr, 25, point)
    pat = ordinal_triplets(c)

    step_amp = np.zeros(n, dtype=np.float64)
    step_amp[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    v_rel = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = step_amp * v_rel + 1e-6

    d10 = weighted_renyi_decomposition(pat, w_flow, 10)
    d25 = weighted_renyi_decomposition(pat, w_flow, 25)
    ema24 = ema_1d(c, 24)
    z24 = (c - ema24) / np.maximum(atr, point)
    clv = ((c - l) - (h - c)) / np.maximum(h - l, point)

    # Hawkes scaled for H1/H4 (use 24-bar lookback on H1=1d, 18-bar on H4=3d)
    hw_win = 24 if tf_min <= 60 else 18
    hw_i = hawkes_seasonal(t, c, hw_win, 2.0)
    calm = hw_i < (12.0 * hw_win / 48.0)

    # On H1/H4 trade full liquid day (no tight 7-17 UTC cut on H4 because 1 bar = 4h!)
    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if (is_24_7 or tf_min >= 240) else ((hours >= 6) & (hours < 20))
    years = t.dt.year.to_numpy(np.int32)
    base_ok = (np.arange(n) >= 120) & sess_ok & (atr > point) & (sp_atr <= 0.30)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    # 1. OLD_ST_Flip (classic low-entropy ST flip)
    sig_old = np.where((d25["h05"] <= h_cut) & (norm_var >= 0.47) & (st_flip != 0), st_flip, 0).astype(np.int8)

    # 2. SR05_Ignition (Flow-Weighted Signed Renyi D0.5 ignition)
    raw_tr = np.where(calm & (norm_var >= 0.47) & (d25["h05"] <= h_cut) & (np.abs(d25["sr05"]) >= 0.14),
                      np.sign(d25["sr05"]), 0).astype(np.int8)
    prev_tr = np.r_[0, raw_tr[:-1]]
    sig_sr05 = np.where((raw_tr != 0) & ((raw_tr != prev_tr) | ((st_flip != 0) & (st_flip == raw_tr))),
                        raw_tr, 0).astype(np.int8)
    # Also test SR05_NoHawkes (H4/H1 bars are already smoothed)
    raw_tr_nh = np.where((norm_var >= 0.47) & (d25["h05"] <= h_cut) & (np.abs(d25["sr05"]) >= 0.14),
                         np.sign(d25["sr05"]), 0).astype(np.int8)
    prev_tr_nh = np.r_[0, raw_tr_nh[:-1]]
    sig_sr05_nh = np.where((raw_tr_nh != 0) & ((raw_tr_nh != prev_tr_nh) | ((st_flip != 0) & (st_flip == raw_tr_nh))),
                           raw_tr_nh, 0).astype(np.int8)

    # 3. HighH_Fade (equilibrium stretch reversion)
    rej_dn = (z24 >= 1.8) & ((pat == 4) | (pat == 1)) & (clv <= -0.25)
    rej_up = (z24 <= -1.8) & ((pat == 2) | (pat == 3)) & (clv >= 0.25)
    sig_fade = np.where((d25["h05"] >= 0.91) & rej_up, 1,
                        np.where((d25["h05"] >= 0.91) & rej_dn, -1, 0)).astype(np.int8)
    bar_fade = simulate_barriers_bidask(h, l, c, atr, sp_price, 2.0, 1.2, 24)

    # 4. EDE15_Flow (causal 6-bar forward drift at |t| >= 2.0)
    q4 = np.zeros(n, dtype=np.float64)
    q4[4:] = (c[4:] - c[:-4]) / np.maximum(atr[4:], point)
    db5 = np.where(q4 <= -2.0, 0, np.where(q4 <= -1.0, 1, np.where(q4 < 1.0, 2, np.where(q4 < 2.0, 3, 4))))
    hb3 = np.where(d25["h05"] <= 0.88, 0, np.where(d25["h05"] <= 0.94, 1, 2))
    cell15 = (db5 * 3 + hb3).astype(np.int32)
    mu15, t15, _ = causal_state_drift(c, atr, cell15, 15, horizon=6, decay=0.997, min_n=35.0)
    fwd6 = np.zeros(n, dtype=np.float64)
    fwd6[:-6] = (c[6:] - c[:-6]) / np.maximum(atr[:-6], point)

    def ede_eval(m_sel):
        idx = np.where(m_sel & (np.arange(n) < n - 6) & (np.abs(t15) >= 2.0) & (fwd6 != 0))[0]
        picked, nxt = [], -1
        for ix in idx:
            if ix >= nxt:
                picked.append(ix)
                nxt = ix + 6
        if len(picked) < 10:
            return {"n": len(picked), "hit_pct": 0.0, "gross_atr": 0.0, "net_atr": 0.0}
        pa = np.array(picked)
        s = np.sign(mu15[pa])
        g = s * fwd6[pa]
        net = g - sp_atr[pa]
        return {
            "n": int(len(pa)),
            "hit_pct": round(float((g > 0).mean() * 100.0), 1),
            "gross_atr": round(float(g.mean()), 4),
            "net_atr": round(float(net.mean()), 4),
        }

    # 5. Box 10-bar First-Break calibration
    box_hi = pd.Series(h).rolling(10, min_periods=10).max().to_numpy(np.float64)
    box_lo = pd.Series(l).rolling(10, min_periods=10).min().to_numpy(np.float64)
    box_pos = np.nan_to_num(2.0 * (c - box_lo) / np.maximum(box_hi - box_lo, point) - 1.0, nan=0.0)
    y_box = box_first_break_target(h, l, box_hi, box_lo, 24)
    z_vwap10, p_clv10 = rolling_vwap_pressure(h, l, c, v, atr, 10)
    s_flow = 0.45 * p_clv10 + 0.35 * d10["sr05"] + 0.20 * np.tanh(z_vwap10)
    p_comb = np.clip(0.5 + 0.35 * box_pos + 0.14 * s_flow + 0.08 * np.tanh(mu15 * 3.0), 0.05, 0.95)
    vb = te_m & (y_box != 0)
    p_side = np.maximum(p_comb, 1.0 - p_comb)
    d_side = np.where(p_comb >= 0.5, 1, -1)
    box_hit_65 = float((d_side[vb & (p_side >= 0.65)] == y_box[vb & (p_side >= 0.65)]).mean() * 100.0) if (vb & (p_side >= 0.65)).sum() > 20 else 0.0

    # 6. Anti-Exhaustion 10-bar Box Breakout (closed-bar version for H1/H4)
    hi10_prev = pd.Series(h).shift(1).rolling(10, min_periods=10).max().to_numpy(np.float64)
    lo10_prev = pd.Series(l).shift(1).rolling(10, min_periods=10).min().to_numpy(np.float64)
    brk_dir = np.where(c > hi10_prev, 1, np.where(c < lo10_prev, -1, 0)).astype(np.int8)
    up_exh = (d25["h05"] <= h_cut) & (d25["sr05"] >= 0.12)
    dn_exh = (d25["h05"] <= h_cut) & (d25["sr05"] <= -0.12)
    sig_brk_all = brk_dir
    sig_brk_anti = np.where((brk_dir == 1) & (~up_exh), 1, np.where((brk_dir == -1) & (~dn_exh), -1, 0)).astype(np.int8)

    max_hold = 72 if tf_min <= 60 else 48
    return {
        "n_bars_2026": int(te_m.sum()),
        "spread_pct_atr_2026": round(float(np.median(sp_atr[te_m])) * 100.0, 2),
        "OLD_ST_Flip": {
            "tr": sim_st_ride_honest(sig_old, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
            "te": sim_st_ride_honest(sig_old, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
        },
        "SR05_Ignition_Hawkes": {
            "tr": sim_st_ride_honest(sig_sr05, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
            "te": sim_st_ride_honest(sig_sr05, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
        },
        "SR05_Ignition_NoHawkes": {
            "tr": sim_st_ride_honest(sig_sr05_nh, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
            "te": sim_st_ride_honest(sig_sr05_nh, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
        },
        "HighH_Fade_2to1.2": {
            "tr": eval_non_overlapping(sig_fade, tr_m, bar_fade),
            "te": eval_non_overlapping(sig_fade, te_m, bar_fade),
        },
        "BoxBreak10_All_ST": {
            "tr": sim_st_ride_honest(sig_brk_all, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
            "te": sim_st_ride_honest(sig_brk_all, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
        },
        "BoxBreak10_AntiExhaust_ST": {
            "tr": sim_st_ride_honest(sig_brk_anti, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
            "te": sim_st_ride_honest(sig_brk_anti, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, max_hold),
        },
        "EDE15_Flow": {
            "tr": ede_eval(tr_m),
            "te": ede_eval(te_m),
        },
        "box_first_break_hit_p65": round(box_hit_65, 1),
    }


def main():
    datasets = [
        ("EURUSD", DATA_DIR / "eurm1.csv", 1e-5, False),
        ("XAUUSD", DATA_DIR / "xaum1.csv", 1e-3, False),
        ("BTCUSD", DATA_DIR / "btcm1.csv", 1e-2, True),
    ]
    out = {}
    for tf in (60, 240):
        tf_lbl = f"H{tf // 60}"
        for sym, path, pt, is247 in datasets:
            k = f"{sym}_{tf_lbl}"
            r = run_tf(sym, path, pt, tf, is247)
            out[k] = r
            print(f"\n================ {k} (spread/ATR={r['spread_pct_atr_2026']:.2f}%, 2026 bars={r['n_bars_2026']}) ================")
            for strat in ("OLD_ST_Flip", "SR05_Ignition_Hawkes", "SR05_Ignition_NoHawkes", "HighH_Fade_2to1.2", "BoxBreak10_All_ST", "BoxBreak10_AntiExhaust_ST"):
                tr, te = r[strat]["tr"], r[strat]["te"]
                wr_tr = tr.get("wr", tr.get("win_pct", 0))
                wr_te = te.get("wr", te.get("win_pct", 0))
                print(f"  {strat:26s} | TR E[R]={tr['mean_r']:+.3f} (PF {tr['pf']:.2f}, n={tr['n']:4d}) -> "
                      f"OOS26 E[R]={te['mean_r']:+.3f} (PF {te['pf']:.2f}, WR {wr_te:4.1f}%, sum={te['sum_r']:+6.1f}R, n={te['n']:4d})")
            e_tr, e_te = r["EDE15_Flow"]["tr"], r["EDE15_Flow"]["te"]
            print(f"  {'EDE15_Flow_|t|>=2':26s} | TR net={e_tr['net_atr']:+.3f} (hit={e_tr['hit_pct']:4.1f}%, n={e_tr['n']:3d}) -> "
                  f"OOS26 net={e_te['net_atr']:+.3f} (gross={e_te['gross_atr']:+.3f}, hit={e_te['hit_pct']:4.1f}%, n={e_te['n']:3d})")
            print(f"  BoxFirstBreak P>=65% Hit   | OOS26 = {r['box_first_break_hit_p65']:.1f}%")

    OUT_JSON.write_text(json.dumps(out, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
