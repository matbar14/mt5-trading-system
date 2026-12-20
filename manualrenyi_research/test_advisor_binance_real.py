#!/usr/bin/env python3
"""Exact ManualRenyiAdvisor v2.56 Signals x REAL Binance Order Flow (BTCUSDT H1, 2023-2026).

Tests EVERY actual advisor mode (M1 Trend, M4 EarlyBox, M5 EMA14 Pullback, and ALL COMBINED)
with BV14 floor (0.80*ATR) and closed soft H4 D_0.5 gate, enhanced by:
  - REAL Binance Futures Delta6 / Delta12 agreement
  - REAL Binance Whale Trade Size (avg_trade_sz >= 1.2x / 1.25x)
  - REAL Thermodynamic Heating (dT > 0, dV > 0)
  - REAL Spot Delta6 agreement
  - Combined Whale + Delta / Delta + Heat
Strictly compares Train 2023-2025 vs Blind OOS 2026 (PF, E[R], sumR, WR%, maxLS, n).
"""
from __future__ import annotations

import json
from pathlib import Path
import numpy as np
import pandas as pd

from run_signed_renyi_multi import ema_1d, wilder_atr, ordinal_triplets, weighted_renyi_decomposition, hawkes_seasonal
from audit_yesterday_and_prebreakout import rolling_vwap_pressure
from test_cvd_vwap_bv_h1 import bipower_vol_price
from test_supertrend_grid_h1 import compute_st, sim_with_streak

DATA_DIR = Path(__file__).resolve().parent / "data"
OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "advisor_binance_real.json"


def fresh(arr: np.ndarray) -> np.ndarray:
    out = np.zeros_like(arr)
    prev = 0
    for i in range(len(arr)):
        if arr[i] != 0 and arr[i] != prev:
            out[i] = arr[i]
        prev = arr[i]
    return out


def align_h4(df_h1: pd.DataFrame) -> np.ndarray:
    df4 = df_h1.set_index("time").resample("4h").agg({
        "open": "first", "high": "max", "low": "min", "close": "last", "volume": "sum"
    }).dropna().reset_index()
    h4_h, h4_l, h4_c, h4_v = (df4[x].to_numpy(np.float64) for x in ("high", "low", "close", "volume"))
    atr4 = wilder_atr(h4_h, h4_l, h4_c, 14)
    pat4 = ordinal_triplets(h4_c)
    sa4 = np.zeros(len(h4_c))
    sa4[2:] = (np.abs(h4_c[2:] - h4_c[1:-1]) + np.abs(h4_c[1:-1] - h4_c[:-2])) / np.maximum(atr4[2:], 1e-9)
    vr4 = np.clip(h4_v / np.maximum(ema_1d(h4_v, 50), 1e-9), 0.2, 5.0)
    d25_4 = weighted_renyi_decomposition(pat4, sa4 * vr4 + 1e-6, 25)["sr05"]
    close_tm4 = df4["time"] + pd.Timedelta(hours=4)
    close_tm1 = df_h1["time"] + pd.Timedelta(hours=1)
    idx = np.searchsorted(close_tm4.to_numpy(dtype="datetime64[ns]"),
                          close_tm1.to_numpy(dtype="datetime64[ns]"), side="right") - 1
    out = np.zeros(len(df_h1), dtype=np.float64)
    ok = idx >= 27
    out[ok] = d25_4[idx[ok]]
    return out


def main():
    df = pd.read_csv(DATA_DIR / "binance_btc_fut_1h.csv", parse_dates=["time"]).sort_values("time").reset_index(drop=True)
    ds = pd.read_csv(DATA_DIR / "binance_btc_spot_1h.csv", parse_dates=["time"]).sort_values("time").reset_index(drop=True)
    df = df.merge(ds[["time", "delta_ratio"]], on="time", how="inner", suffixes=("", "_spot")).sort_values("time").reset_index(drop=True)

    t = df["time"]
    o, h, l, c = (df[x].to_numpy(np.float64) for x in ("open", "high", "low", "close"))
    vol = np.maximum(df["volume"].to_numpy(np.float64), 1e-9)
    dr_f = df["delta_ratio"].to_numpy(np.float64)
    dr_s = df["delta_ratio_spot"].to_numpy(np.float64)
    ats = np.maximum(df["avg_trade_sz"].to_numpy(np.float64), 1e-12)
    n = len(c)

    atr = wilder_atr(h, l, c, 14)
    bv = bipower_vol_price(c, 14)
    vu = np.maximum(bv, 0.80 * atr)  # exact v2.51-v2.56 floor!
    st_dir, st_val = compute_st(h, l, c, atr, 3.5)
    sp_est = c * 0.0006  # ~0.06% round-trip Binance taker+spread

    # REAL-volume weighted Renyi H_0.5 / D_0.5 (W25 & W10)
    pat = ordinal_triplets(c)
    sa = np.zeros(n)
    sa[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], 1e-9)
    v_rel = np.clip(vol / np.maximum(ema_1d(vol, 50), 1e-9), 0.2, 5.0)
    w_real = sa * v_rel + 1e-6
    d10 = weighted_renyi_decomposition(pat, w_real, 10)
    d25 = weighted_renyi_decomposition(pat, w_real, 25)

    clv = ((c - l) - (h - c)) / np.maximum(h - l, 1e-9)
    _, p_clv10 = rolling_vwap_pressure(h, l, c, vol, atr, 10)
    calm_flow10 = 0.55 * p_clv10 + 0.45 * d10["sr05"]

    ema14 = ema_1d(c, 14)
    ret_atr = np.zeros(n); ret_atr[1:] = np.diff(c) / np.maximum(atr[1:], 1e-9)
    vr_norm = np.nan_to_num(pd.Series(ret_atr).rolling(25, min_periods=25).var(ddof=0).to_numpy(np.float64), nan=0.0)

    hi10 = pd.Series(h).shift(1).rolling(10, min_periods=10).max().to_numpy(np.float64)
    lo10 = pd.Series(l).shift(1).rolling(10, min_periods=10).min().to_numpy(np.float64)
    in_box = (c <= hi10) & (c >= lo10)
    up_exh = (d25["h05"] <= 0.92) & (d25["sr05"] >= 0.12)
    dn_exh = (d25["h05"] <= 0.92) & (d25["sr05"] <= -0.12)

    h4_d05 = align_h4(df)
    allow_up = h4_d05 > -0.06
    allow_dn = h4_d05 < 0.06

    hw_i = hawkes_seasonal(t, c, 24, 2.0)
    calm = hw_i < 6.0

    # EXACT ManualRenyiAdvisor v2.56 signals
    raw_m1 = np.where(calm & (vr_norm >= 0.47) & (d25["h05"] <= 0.92) & (np.abs(d25["sr05"]) >= 0.14),
                      np.where(d25["sr05"] > 0, 1, -1), 0).astype(np.int8)
    raw_m4 = np.where(calm & in_box & (calm_flow10 >= 0.28) & (~up_exh) & allow_up, 1,
                      np.where(calm & in_box & (calm_flow10 <= -0.28) & (~dn_exh) & allow_dn, -1, 0)).astype(np.int8)
    raw_m5 = np.where(calm & allow_up & (d25["h05"] <= 0.93) & (d25["sr05"] >= 0.12) & (l <= ema14 + 0.25 * atr) & (c > ema14) & (clv >= 0.20), 1,
                      np.where(calm & allow_dn & (d25["h05"] <= 0.93) & (d25["sr05"] <= -0.12) & (h >= ema14 - 0.25 * atr) & (c < ema14) & (clv <= -0.20), -1, 0)).astype(np.int8)
    raw_all = np.where(raw_m5 != 0, raw_m5, np.where(raw_m4 != 0, raw_m4, raw_m1)).astype(np.int8)

    # REAL Binance order-flow filters
    dr_f6 = pd.Series(dr_f).rolling(6, min_periods=6).mean().fillna(0.0).to_numpy(np.float64)
    dr_f12 = pd.Series(dr_f).rolling(12, min_periods=12).mean().fillna(0.0).to_numpy(np.float64)
    dr_s6 = pd.Series(dr_s).rolling(6, min_periods=6).mean().fillna(0.0).to_numpy(np.float64)
    whale12 = (ats / np.maximum(ema_1d(ats, 100), 1e-12)) >= 1.20
    whale125 = (ats / np.maximum(ema_1d(ats, 100), 1e-12)) >= 1.25

    log_r = np.zeros(n); log_r[1:] = np.diff(np.log(np.maximum(c, 1e-12)))
    bv6 = np.maximum(pd.Series(np.abs(log_r)).rolling(6, min_periods=6).mean().to_numpy(np.float64), 1e-9)
    V6 = np.maximum(pd.Series(vol).rolling(6, min_periods=6).mean().to_numpy(np.float64), 1e-9)
    dlnT = np.zeros(n); dlnV = np.zeros(n)
    dlnT[6:] = np.log(bv6[6:]) - np.log(bv6[:-6])
    dlnV[6:] = np.log(V6[6:]) - np.log(V6[:-6])
    heat = (dlnT > 0) & (dlnV > 0)

    years = t.dt.year.to_numpy(np.int32)
    base_ok = (np.arange(n) >= 200) & (atr > 1e-9)
    tr = base_ok & (years <= 2025)
    te = base_ok & (years == 2026)

    out = {}
    for mname, raw_sig in [("M1 Trend", raw_m1), ("M4 EarlyBox", raw_m4), ("M5 EMA14 Pullback", raw_m5), ("ALL COMBINED (v2.56)", raw_all)]:
        print(f"\n==================== {mname} x REAL BINANCE ORDER FLOW (BTCUSDT H1) ====================")
        rows = {}
        variants = [
            ("Base (no real-OF filter)", raw_sig),
            ("+ REAL Fut Delta6 AGREES", np.where(raw_sig * dr_f6 > 0, raw_sig, 0).astype(np.int8)),
            ("+ REAL Fut Delta12 AGREES", np.where(raw_sig * dr_f12 > 0, raw_sig, 0).astype(np.int8)),
            ("+ REAL Fut Delta12 >= 0.03", np.where(raw_sig * dr_f12 >= 0.03, raw_sig, 0).astype(np.int8)),
            ("+ REAL SPOT Delta6 AGREES", np.where(raw_sig * dr_s6 > 0, raw_sig, 0).astype(np.int8)),
            ("+ REAL Whale >= 1.20x", np.where((raw_sig != 0) & whale12, raw_sig, 0).astype(np.int8)),
            ("+ REAL Whale >= 1.25x", np.where((raw_sig != 0) & whale125, raw_sig, 0).astype(np.int8)),
            ("+ REAL Thermo HEAT (dT,dV>0)", np.where((raw_sig != 0) & heat, raw_sig, 0).astype(np.int8)),
            ("+ Delta6 AGREES & Whale>=1.20", np.where((raw_sig * dr_f6 > 0) & whale12, raw_sig, 0).astype(np.int8)),
            ("+ Delta6 AGREES & HEAT", np.where((raw_sig * dr_f6 > 0) & heat, raw_sig, 0).astype(np.int8)),
        ]
        for vname, s in variants:
            sf = fresh(s)
            r_tr = sim_with_streak(sf, tr, o, h, l, c, vu, sp_est, st_dir, st_val, 72)
            r_te = sim_with_streak(sf, te, o, h, l, c, vu, sp_est, st_dir, st_val, 72)
            print(f"  {vname:<31} | TR PF={r_tr['pf']:.2f} ({r_tr['er']:+.3f}R, n={r_tr['n']:3d}, LS={r_tr['max_ls']:2d}) -> "
                  f"OOS PF={r_te['pf']:.2f} ({r_te['er']:+.3f}R, sum={r_te['sum_r']:+5.1f}R, WR={r_te['wr']:4.1f}%, LS={r_te['max_ls']:2d}, n={r_te['n']:3d})")
            rows[vname] = {"tr": r_tr, "oos": r_te}
        out[mname] = rows

    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
