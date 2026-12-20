#!/usr/bin/env python3
"""Exact line-for-line audit of ManualRenyiAdvisor.mq5 v2.52 arrows on H1 (EURUSD, XAUUSD, BTCUSD).

Measures:
  1. Per-mode accuracy (M1 Trend, M2 Fade, M4 EarlyBox, M5 Pullback) using EXACT MQL5 formulas
     (including up_exh = (h05 <= 0.92) & (d05 >= 0.12)).
  2. How many EXTRA overlapping arrows v2.52 draws on the chart compared to non-overlapping trades!
  3. Whether M4/M5/M1/M2 has a real bug in v2.52 vs Python research.
"""
from __future__ import annotations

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
    eval_non_overlapping,
)
from test_h1_precision_layers import align_closed_h4_to_h1
from audit_yesterday_and_prebreakout import rolling_vwap_pressure
from test_cvd_vwap_bv_h1 import bipower_vol_price, anchored_daily_vwap
from test_supertrend_grid_h1 import compute_st, sim_with_streak


def fresh(arr: np.ndarray) -> np.ndarray:
    out = np.zeros_like(arr)
    prev = 0
    for i in range(len(arr)):
        if arr[i] != 0 and arr[i] != prev:
            out[i] = arr[i]
        prev = arr[i]
    return out


def audit_symbol(sym: str, fn: str, pt: float, is_24_7: bool):
    df = load_and_agg(DATA_DIR / fn, 60)
    df4 = load_and_agg(DATA_DIR / fn, 240)
    t = df["time"]
    o = df["open"].to_numpy(np.float64)
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    v = df["tick_vol"].to_numpy(np.float64)
    sp = df["spread"].to_numpy(np.float64) * pt
    n = len(c)

    atr = wilder_atr(h, l, c, 14)
    bv = bipower_vol_price(c, 14)
    vu = np.maximum(bv, 0.80 * atr)
    sp_atr = sp / np.maximum(atr, pt)
    st_dir, st_val = compute_st(h, l, c, atr, 3.5)

    pat = ordinal_triplets(c)
    sa = np.zeros(n, dtype=np.float64)
    sa[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], pt)
    vr = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = sa * vr + 1e-6
    d10 = weighted_renyi_decomposition(pat, w_flow, 10)
    d25 = weighted_renyi_decomposition(pat, w_flow, 25)

    clv = ((c - l) - (h - c)) / np.maximum(h - l, pt)
    _, p_clv10 = rolling_vwap_pressure(h, l, c, v, atr, 10)
    calm_flow10 = 0.55 * p_clv10 + 0.45 * d10["sr05"]

    ema14 = ema_1d(c, 14)
    ema24 = ema_1d(c, 24)
    z_str = (c - ema24) / np.maximum(atr, pt)
    vwap_day = anchored_daily_vwap(t, h, l, c, v)
    pull_lvl = ema14 if is_24_7 else vwap_day

    # NormVar
    ret_atr = np.zeros(n, dtype=np.float64)
    ret_atr[1:] = np.diff(c) / np.maximum(atr[1:], pt)
    vr_norm = pd.Series(ret_atr).rolling(25, min_periods=25).var(ddof=0).to_numpy(np.float64)
    vr_norm = np.nan_to_num(vr_norm, nan=0.0)

    # Box
    hi10 = pd.Series(h).shift(1).rolling(10, min_periods=10).max().to_numpy(np.float64)
    lo10 = pd.Series(l).shift(1).rolling(10, min_periods=10).min().to_numpy(np.float64)
    in_box = (c <= hi10) & (c >= lo10)

    # EXACT MQL5 upExh_i / dnExh_i (NOT price exhaustion!)
    up_exh_mql = (d25["h05"] <= 0.92) & (d25["sr05"] >= 0.12)
    dn_exh_mql = (d25["h05"] <= 0.92) & (d25["sr05"] <= -0.12)

    # Soft H4 D_0.5
    h4_h, h4_l, h4_c, h4_v = (df4[x].to_numpy(np.float64) for x in ("high", "low", "close", "tick_vol"))
    atr4 = wilder_atr(h4_h, h4_l, h4_c, 14)
    pat4 = ordinal_triplets(h4_c)
    sa4 = np.zeros(len(h4_c), dtype=np.float64)
    sa4[2:] = (np.abs(h4_c[2:] - h4_c[1:-1]) + np.abs(h4_c[1:-1] - h4_c[:-2])) / np.maximum(atr4[2:], pt)
    vr4 = np.clip(h4_v / ema_1d(h4_v, 50), 0.2, 5.0)
    d25_h4 = weighted_renyi_decomposition(pat4, sa4 * vr4 + 1e-6, 25)
    htf = align_closed_h4_to_h1(t, df4, {"d05": d25_h4["sr05"]})
    allow_up = htf["d05"] > -0.06
    allow_dn = htf["d05"] < 0.06

    hw_i = hawkes_seasonal(t, c, 24, 2.0)
    calm = hw_i < 6.0

    # EXACT MQL5 signals
    raw_m1 = np.where(
        calm & (vr_norm >= 0.47) & (d25["h05"] <= 0.92) & (np.abs(d25["sr05"]) >= 0.14),
        np.where(d25["sr05"] > 0, 1, -1), 0
    ).astype(np.int8)
    s_m1 = fresh(raw_m1)

    s_m2 = np.where(
        (d25["h05"] >= 0.91) & (
            ((z_str <= -1.8) & ((pat == 2) | (pat == 3)) & (clv >= 0.25)) |
            ((z_str >=  1.8) & ((pat == 4) | (pat == 1)) & (clv <= -0.25))
        ),
        np.where(z_str <= -1.8, 1, -1), 0
    ).astype(np.int8)

    raw_m4 = np.where(
        calm & in_box & (calm_flow10 >= 0.28) & (~up_exh_mql) & allow_up, 1,
        np.where(calm & in_box & (calm_flow10 <= -0.28) & (~dn_exh_mql) & allow_dn, -1, 0)
    ).astype(np.int8)
    s_m4 = fresh(raw_m4)

    raw_m5 = np.where(
        calm & allow_up & (d25["h05"] <= 0.93) & (d25["sr05"] >= 0.12) & (l <= pull_lvl + 0.25 * atr) & (c > pull_lvl) & (clv >= 0.20), 1,
        np.where(calm & allow_dn & (d25["h05"] <= 0.93) & (d25["sr05"] <= -0.12) & (h >= pull_lvl - 0.25 * atr) & (c < pull_lvl) & (clv <= -0.20), -1, 0)
    ).astype(np.int8)
    s_m5 = fresh(raw_m5)

    # Combined priority (like ManualRenyiAdvisor.mq5 fireArrow)
    s_all = np.where(s_m5 != 0, s_m5, np.where(s_m4 != 0, s_m4, np.where(s_m1 != 0, s_m1, s_m2))).astype(np.int8)

    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 7) & (hours < 17))
    years = t.dt.year.to_numpy(np.int32)
    base_ok = (np.arange(n) >= 200) & sess_ok & (atr > pt) & (sp_atr <= 0.35)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    print(f"\n==================== {sym}_H1 EXACT MQL5 v2.52 AUDIT ====================")
    # Count raw arrows DRAWN on chart in 2026 (overlapping!)
    for name, s in [("M1 Trend", s_m1), ("M2 Fade", s_m2), ("M4 EarlyBox (MQL)", s_m4), ("M5 Pullback", s_m5), ("ALL COMBINED", s_all)]:
        n_raw_26 = int(np.sum((s != 0) & te_m))
        tr = sim_with_streak(s, tr_m, o, h, l, c, vu, sp, st_dir, st_val, 72)
        te = sim_with_streak(s, te_m, o, h, l, c, vu, sp, st_dir, st_val, 72)
        print(f"  {name:<18} | arrows26={n_raw_26:4d} (taken={te['n']:3d}) | "
              f"TR {tr['er']:+.3f}R (PF {tr['pf']:.2f}) -> OOS {te['er']:+.3f}R (PF {te['pf']:.2f}, WR {te['wr']:4.1f}%, sum={te['sum_r']:+5.1f}R, LS={te['max_ls']:2d})")


def main():
    for sym, fn, pt, is247 in [
        ("EURUSD", "eurm1.csv", 1e-5, False),
        ("XAUUSD", "xaum1.csv", 1e-3, False),
        ("BTCUSD", "btcm1.csv", 1e-2, True),
    ]:
        audit_symbol(sym, fn, pt, is247)


if __name__ == "__main__":
    main()
