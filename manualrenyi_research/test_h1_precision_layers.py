#!/usr/bin/env python3
"""Rigorous H1 Precision Upgrade Audit (2022–2025 Train + 2026 Blind OOS, Year-by-Year).

Tests 4 concrete precision layers on top of ManualRenyiAdvisor v2.30 (EURUSD, XAUUSD, BTCUSD H1):
  1. HTF (H4) Context Filter (strictly closed H4 bars, zero lookahead!):
       - H4 Flow-Weighted Signed Renyi D0.5_H4 alignment
       - H4 EMA20 trend alignment
  2. Layer Confluence Score (HTF H4 + H1 D0.5 + Fast HiddenFlow10 + EDE-Flow drift):
       - Does filtering out layer CONFLICTS and trading only >= 3/4 agreement improve PF & WR?
  3. Liquidity Sweeps (PDH/PDL & 10-bar Box fakeout reclaim with tight wick stop!):
       - Sweep of yesterday's High/Low (PDH/PDL) closing back inside with rejection CLV
       - Sweep of 10-bar Box closing back inside with volume spike + rejection CLV
  4. Adaptive Rolling Percentile Thresholds vs Fixed Constants (0.28 / 0.14).

All trades: strictly non-overlapping, exact Bid/Ask, Ask-buffered short stops, open-gap slippage.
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
)
from run_h1_h4_oos import sim_st_ride_honest
from audit_yesterday_and_prebreakout import rolling_vwap_pressure
from verify_hud_predictors import causal_state_drift

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "h1_precision_layers.json"


def sim_sweep_wick_stop(sig: np.ndarray, mask: np.ndarray, o: np.ndarray, h: np.ndarray,
                        l: np.ndarray, c: np.ndarray, atr: np.ndarray, sp_price: np.ndarray,
                        rr_target: float = 2.0, max_bars: int = 36) -> dict:
    """Trade sweep reclaim with protective stop just beyond the sweep wick (+0.15 ATR, min 0.8 ATR)."""
    n = len(c)
    idx = np.where(mask & (sig != 0) & (np.arange(n) < n - 4))[0]
    rs = []
    nxt = -1
    for i in idx:
        if i < nxt:
            continue
        side = int(sig[i])
        a = max(atr[i], 1e-12)
        sp_i = sp_price[i]
        if side > 0:
            entry = c[i] + sp_i
            wick_sl = l[i] - 0.15 * a
            r_dist = max(entry - wick_sl, 0.8 * a)
            sl = entry - r_dist
            tp = entry + rr_target * r_dist
        else:
            entry = c[i]
            wick_sl = h[i] + 0.15 * a + sp_i
            r_dist = max(wick_sl - entry, 0.8 * a)
            sl = entry + r_dist
            tp = entry - rr_target * r_dist

        exit_j = min(n - 1, i + max_bars)
        r_out = 0.0
        for j in range(i + 1, min(n, i + max_bars + 1)):
            sp_j = sp_price[j]
            if side > 0:
                if l[j] <= sl:
                    r_out = (min(sl, o[j]) - entry) / r_dist
                    exit_j = j
                    break
                if h[j] >= tp:
                    r_out = (max(tp, o[j]) - entry) / r_dist
                    exit_j = j
                    break
                if j == i + max_bars:
                    r_out = (c[j] - entry) / r_dist
                    exit_j = j
                    break
            else:
                ao, ah, al, ac = o[j] + sp_j, h[j] + sp_j, l[j] + sp_j, c[j] + sp_j
                if ah >= sl:
                    r_out = (entry - max(sl, ao)) / r_dist
                    exit_j = j
                    break
                if al <= tp:
                    r_out = (entry - min(tp, ao)) / r_dist
                    exit_j = j
                    break
                if j == i + max_bars:
                    r_out = (entry - ac) / r_dist
                    exit_j = j
                    break
        rs.append(r_out)
        nxt = exit_j + 1

    if len(rs) < 5:
        return {"n": len(rs), "mean_r": 0.0, "sum_r": 0.0, "pf": 0.0, "wr": 0.0}
    arr = np.array(rs, dtype=np.float64)
    gp = float(arr[arr > 0].sum())
    gl = float(-arr[arr < 0].sum())
    return {
        "n": int(len(arr)),
        "mean_r": round(float(arr.mean()), 4),
        "sum_r": round(float(arr.sum()), 2),
        "pf": round(gp / gl if gl > 1e-9 else 0.0, 3),
        "wr": round(float((arr > 0).mean() * 100.0), 1),
    }


def align_closed_h4_to_h1(t_h1: pd.Series, df_h4: pd.DataFrame, h4_vals: dict[str, np.ndarray]) -> dict[str, np.ndarray]:
    """Strictly causal alignment: for each H1 bar at time `t_h1[i]`, take ONLY the latest
    H4 bar whose CLOSE time (h4_open + 4h) <= t_h1[i] + 1h!
    """
    h4_close_ns = (df_h4["time"] + pd.Timedelta(hours=4)).astype("int64").to_numpy()
    h1_close_ns = (t_h1 + pd.Timedelta(hours=1)).astype("int64").to_numpy()
    idx = np.searchsorted(h4_close_ns, h1_close_ns, side="right") - 1
    valid = idx >= 0
    safe_idx = np.maximum(idx, 0)
    out = {}
    for k, arr in h4_vals.items():
        res = np.zeros(len(t_h1), dtype=np.float64)
        res[valid] = arr[safe_idx[valid]]
        out[k] = res
    return out


def compute_pdh_pdl(t: pd.Series, h: np.ndarray, l: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Strictly causal previous completed calendar day's High/Low."""
    dates = t.dt.date.to_numpy()
    n = len(h)
    pdh = np.full(n, np.nan, dtype=np.float64)
    pdl = np.full(n, np.nan, dtype=np.float64)
    cur_date = dates[0]
    cur_h, cur_l = h[0], l[0]
    prev_h, prev_l = np.nan, np.nan
    for i in range(n):
        if dates[i] != cur_date:
            prev_h, prev_l = cur_h, cur_l
            cur_date = dates[i]
            cur_h, cur_l = h[i], l[i]
        else:
            if h[i] > cur_h:
                cur_h = h[i]
            if l[i] < cur_l:
                cur_l = l[i]
        pdh[i] = prev_h
        pdl[i] = prev_l
    return pdh, pdl


def run_symbol(sym: str, path: Path, point: float, is_24_7: bool) -> dict:
    df = load_and_agg(path, 60)
    df4 = load_and_agg(path, 240)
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

    # H1 SuperTrend (3.5)
    hl = 0.5 * (h + l)
    raw_u, raw_l = hl + 3.5 * atr, hl - 3.5 * atr
    st_dir = np.ones(n, dtype=np.int8)
    st_val = np.zeros(n, dtype=np.float64)
    upper, lower, d_cur = raw_u[0], raw_l[0], 1
    for i in range(n):
        if i < 14:
            upper, lower, d_cur = raw_u[i], raw_l[i], (1 if c[i] >= hl[i] else -1)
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

    # H1 Flow-Weighted Signed Renyi
    pat = ordinal_triplets(c)
    step_amp = np.zeros(n, dtype=np.float64)
    step_amp[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    v_rel = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = step_amp * v_rel + 1e-6

    d10 = weighted_renyi_decomposition(pat, w_flow, 10)
    d25 = weighted_renyi_decomposition(pat, w_flow, 25)
    ema14 = ema_1d(c, 14)
    clv = ((c - l) - (h - c)) / np.maximum(h - l, point)
    _, p_clv10 = rolling_vwap_pressure(h, l, c, v, atr, 10)
    calm_flow10 = 0.55 * p_clv10 + 0.45 * d10["sr05"]

    # H1 EDE-Flow 15-state conditional drift
    q4 = np.zeros(n, dtype=np.float64)
    q4[4:] = (c[4:] - c[:-4]) / np.maximum(atr[4:], point)
    db5 = np.where(q4 <= -2.0, 0, np.where(q4 <= -1.0, 1, np.where(q4 < 1.0, 2, np.where(q4 < 2.0, 3, 4))))
    hb3 = np.where(d25["h05"] <= 0.88, 0, np.where(d25["h05"] <= 0.94, 1, 2))
    cell15 = (db5 * 3 + hb3).astype(np.int32)
    mu15, t15, _ = causal_state_drift(c, atr, cell15, 15, horizon=6, decay=0.997, min_n=35.0)

    # H4 HTF Context (strictly closed!)
    h4 = df4["high"].to_numpy(np.float64)
    l4 = df4["low"].to_numpy(np.float64)
    c4 = df4["close"].to_numpy(np.float64)
    v4 = df4["tick_vol"].to_numpy(np.float64)
    atr4 = wilder_atr(h4, l4, c4, 14)
    pat4 = ordinal_triplets(c4)
    sa4 = np.zeros(len(c4), dtype=np.float64)
    sa4[2:] = (np.abs(c4[2:] - c4[1:-1]) + np.abs(c4[1:-1] - c4[:-2])) / np.maximum(atr4[2:], point)
    vr4 = np.clip(v4 / ema_1d(v4, 50), 0.2, 5.0)
    d25_h4 = weighted_renyi_decomposition(pat4, sa4 * vr4 + 1e-6, 25)
    ema20_h4 = ema_1d(c4, 20)
    z20_h4 = (c4 - ema20_h4) / np.maximum(atr4, point)
    htf = align_closed_h4_to_h1(t, df4, {
        "d05": d25_h4["sr05"],
        "h05": d25_h4["h05"],
        "ema_dir": np.where(c4 >= ema20_h4, 1.0, -1.0),
        "z20": z20_h4,
    })

    # Hawkes
    hw_i = hawkes_seasonal(t, c, 24, 2.0)
    calm = hw_i < 6.0

    # Masks
    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 6) & (hours < 20))
    years = t.dt.year.to_numpy(np.int32)
    base_ok = (np.arange(n) >= 520) & sess_ok & (atr > point) & (sp_atr <= 0.30)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    # Box & exhaustion
    hi10 = pd.Series(h).shift(1).rolling(10, min_periods=10).max().to_numpy(np.float64)
    lo10 = pd.Series(l).shift(1).rolling(10, min_periods=10).min().to_numpy(np.float64)
    in_box = (c <= hi10) & (c >= lo10)
    up_exh = (d25["h05"] <= 0.92) & (d25["sr05"] >= 0.12)
    dn_exh = (d25["h05"] <= 0.92) & (d25["sr05"] <= -0.12)

    # Base v2.30 signals
    sig_early = np.where(calm & in_box & (calm_flow10 >= 0.28) & (~up_exh), 1,
                         np.where(calm & in_box & (calm_flow10 <= -0.28) & (~dn_exh), -1, 0)).astype(np.int8)
    sig_pull = np.where(
        calm & (d25["h05"] <= 0.93) & (d25["sr05"] >= 0.12) & (l <= ema14 + 0.25 * atr) & (c > ema14) & (clv >= 0.20), 1,
        np.where(calm & (d25["h05"] <= 0.93) & (d25["sr05"] <= -0.12) & (h >= ema14 - 0.25 * atr) & (c < ema14) & (clv <= -0.20), -1, 0),
    ).astype(np.int8)

    # --- Layer 1: HTF H4 Alignment ---
    sig_pull_h4d = np.where(sig_pull * np.sign(htf["d05"]) > 0, sig_pull, 0).astype(np.int8)
    sig_pull_h4e = np.where(sig_pull * htf["ema_dir"] > 0, sig_pull, 0).astype(np.int8)
    sig_early_h4e = np.where(sig_early * htf["ema_dir"] > 0, sig_early, 0).astype(np.int8)
    sig_early_h4d = np.where(sig_early * np.sign(htf["d05"]) > 0, sig_early, 0).astype(np.int8)

    # --- Layer 2: Confluence Score (4 independent votes: H4 EMA, H1 D0.5, FastFlow10, EDE-Flow) ---
    v_h4 = np.sign(htf["ema_dir"])
    v_h1 = np.where(np.abs(d25["sr05"]) >= 0.08, np.sign(d25["sr05"]), 0.0)
    v_fl = np.where(np.abs(calm_flow10) >= 0.12, np.sign(calm_flow10), 0.0)
    v_ed = np.where(np.abs(t15) >= 1.5, np.sign(mu15), 0.0)
    conf_sum = v_h4 + v_h1 + v_fl + v_ed  # in [-4..+4]

    # Combined calm signal gated by confluence >= 3 vs CONFLICT (|conf_sum| <= 1)
    sig_calm_base = np.where(sig_pull != 0, sig_pull, sig_early).astype(np.int8)
    sig_calm_conf3 = np.where(sig_calm_base * conf_sum >= 2.0, sig_calm_base, 0).astype(np.int8)
    sig_calm_conflict = np.where((sig_calm_base != 0) & (np.abs(conf_sum) <= 1.0), sig_calm_base, 0).astype(np.int8)

    # --- Layer 3: Liquidity Sweeps (PDH/PDL & 10-bar Box fakeout reclaim) ---
    pdh, pdl = compute_pdh_pdl(t, h, l)
    swp_pdh = np.isfinite(pdh) & (h > pdh) & (c < pdh) & (clv <= -0.25)
    swp_pdl = np.isfinite(pdl) & (l < pdl) & (c > pdl) & (clv >= 0.25)
    sig_swp_pd = np.where(swp_pdl, 1, np.where(swp_pdh, -1, 0)).astype(np.int8)
    sig_swp_pd_h4 = np.where(sig_swp_pd * htf["ema_dir"] > 0, sig_swp_pd, 0).astype(np.int8)

    swp_bhi = (h > hi10) & (c < hi10) & (clv <= -0.30) & (v_rel >= 1.15)
    swp_blo = (l < lo10) & (c > lo10) & (clv >= 0.30) & (v_rel >= 1.15)
    sig_swp_box = np.where(swp_blo, 1, np.where(swp_bhi, -1, 0)).astype(np.int8)
    sig_swp_box_h4 = np.where(sig_swp_box * htf["ema_dir"] > 0, sig_swp_box, 0).astype(np.int8)

    # --- Layer 4: Adaptive Rolling 500-bar 80th Percentile Threshold (per symbol!) ---
    q_fl = pd.Series(np.abs(calm_flow10)).shift(1).rolling(500, min_periods=200).quantile(0.80).to_numpy(np.float64)
    q_d25 = pd.Series(np.abs(d25["sr05"])).shift(1).rolling(500, min_periods=200).quantile(0.75).to_numpy(np.float64)
    q_fl = np.nan_to_num(q_fl, nan=0.28)
    q_d25 = np.nan_to_num(q_d25, nan=0.14)
    sig_early_adapt = np.where(calm & in_box & (calm_flow10 >= q_fl) & (~up_exh), 1,
                               np.where(calm & in_box & (calm_flow10 <= -q_fl) & (~dn_exh), -1, 0)).astype(np.int8)
    sig_pull_adapt = np.where(
        calm & (d25["h05"] <= 0.93) & (d25["sr05"] >= q_d25) & (l <= ema14 + 0.25 * atr) & (c > ema14) & (clv >= 0.20), 1,
        np.where(calm & (d25["h05"] <= 0.93) & (d25["sr05"] <= -q_d25) & (h >= ema14 - 0.25 * atr) & (c < ema14) & (clv <= -0.20), -1, 0),
    ).astype(np.int8)

    tests_st = {
        "EMA14_Pullback_Base": sig_pull,
        "EMA14_Pullback_+H4_EMA20": sig_pull_h4e,
        "EMA14_Pullback_+H4_D0.5": sig_pull_h4d,
        "EMA14_Pullback_AdaptiveQ75": sig_pull_adapt,
        "EarlyBox_Base": sig_early,
        "EarlyBox_+H4_EMA20": sig_early_h4e,
        "EarlyBox_+H4_D0.5": sig_early_h4d,
        "EarlyBox_AdaptiveQ80": sig_early_adapt,
        "Calm_Base (Pull+Early)": sig_calm_base,
        "Calm_CONFLUENCE_>=3/4": sig_calm_conf3,
        "Calm_CONFLICT (skip test)": sig_calm_conflict,
    }
    res = {}
    for nm, sg in tests_st.items():
        res[nm] = {
            "tr": sim_st_ride_honest(sg, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
            "te": sim_st_ride_honest(sg, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
        }

    tests_swp = {
        "SWEEP_PDH_PDL (2R wick)": sig_swp_pd,
        "SWEEP_PDH_PDL_+H4_EMA20": sig_swp_pd_h4,
        "SWEEP_Box10_Vol (2R wick)": sig_swp_box,
        "SWEEP_Box10_Vol_+H4_EMA20": sig_swp_box_h4,
    }
    for nm, sg in tests_swp.items():
        res[nm] = {
            "tr": sim_sweep_wick_stop(sg, tr_m, o, h, l, c, atr, sp_price, 2.0, 36),
            "te": sim_sweep_wick_stop(sg, te_m, o, h, l, c, atr, sp_price, 2.0, 36),
        }
    return res


def main():
    out = {}
    for sym, fn, pt, is247 in [
        ("EURUSD", "eurm1.csv", 1e-5, False),
        ("XAUUSD", "xaum1.csv", 1e-3, False),
        ("BTCUSD", "btcm1.csv", 1e-2, True),
    ]:
        r = run_symbol(sym, DATA_DIR / fn, pt, is247)
        out[sym] = r
        print(f"\n==================== {sym}_H1 PRECISION LAYERS (Train <=2025 -> OOS 2026) ====================")
        for nm, v in r.items():
            tr, te = v["tr"], v["te"]
            print(f"  {nm:28s} | TR E[R]={tr['mean_r']:+.3f} (PF {tr['pf']:.2f}, WR {tr['wr']:4.1f}%, n={tr['n']:3d}) "
                  f"-> OOS26 E[R]={te['mean_r']:+.3f} (PF {te['pf']:.2f}, WR {te['wr']:4.1f}%, sum={te['sum_r']:+5.1f}R, n={te['n']:3d})")
    OUT_JSON.write_text(json.dumps(out, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
