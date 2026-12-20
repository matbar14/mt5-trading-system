#!/usr/bin/env python3
"""Test Scalper Mode: M5 (and M15) trading TF gated by strictly closed HTF H1 Flow-Weighted D0.5!

Tests on EURUSD, XAUUSD, BTCUSD (Train <= 2025 -> Blind OOS 2026, exact Bid/Ask & gaps):
  - Entry 1: EarlyBox (0.55*CLV_vol10 + 0.45*D0.5_10 >= 0.28 + Anti-Exhaust) + H1 D0.5
  - Entry 2: EMA14 Pullback inside SR05 wave + H1 D0.5
  - Entry 3: High-H Stretch Fade (|z24| >= 1.8)
  - Geometries:
      * Tight Scalper TP/SL = 1.8 : 1.0 ATR (max 24 bars)
      * Balanced Scalper TP/SL = 2.0 : 1.2 ATR (max 24 bars)
      * Wave Ride (SuperTrend 4.5 on M5 / 3.5 on M15)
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
from run_h1_h4_oos import sim_st_ride_honest
from audit_yesterday_and_prebreakout import rolling_vwap_pressure

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "scalper_m5_htf_h1.json"


def align_closed_htf(t_ltf: pd.Series, ltf_min: int, df_htf: pd.DataFrame, htf_min: int,
                     vals: dict[str, np.ndarray]) -> dict[str, np.ndarray]:
    htf_close_ns = (df_htf["time"] + pd.Timedelta(minutes=htf_min)).astype("int64").to_numpy()
    ltf_close_ns = (t_ltf + pd.Timedelta(minutes=ltf_min)).astype("int64").to_numpy()
    idx = np.searchsorted(htf_close_ns, ltf_close_ns, side="right") - 1
    valid = idx >= 0
    sidx = np.maximum(idx, 0)
    out = {}
    for k, arr in vals.items():
        r = np.zeros(len(t_ltf), dtype=np.float64)
        r[valid] = arr[sidx[valid]]
        out[k] = r
    return out


def run_one(sym: str, path: Path, point: float, ltf_min: int, is_24_7: bool) -> dict:
    df = load_and_agg(path, ltf_min)
    df_h1 = load_and_agg(path, 60)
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

    st_mult = 4.5 if ltf_min <= 5 else 3.5
    h_cut = 0.90 if ltf_min <= 5 else 0.92
    hl = 0.5 * (h + l)
    raw_u, raw_l = hl + st_mult * atr, hl - st_mult * atr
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

    pat = ordinal_triplets(c)
    sa = np.zeros(n, dtype=np.float64)
    sa[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    vr = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = sa * vr + 1e-6

    d10 = weighted_renyi_decomposition(pat, w_flow, 10)
    d25 = weighted_renyi_decomposition(pat, w_flow, 25)
    ema14 = ema_1d(c, 14)
    ema24 = ema_1d(c, 24)
    z24 = (c - ema24) / np.maximum(atr, point)
    clv = ((c - l) - (h - c)) / np.maximum(h - l, point)
    _, p_clv10 = rolling_vwap_pressure(h, l, c, v, atr, 10)
    calm_flow10 = 0.55 * p_clv10 + 0.45 * d10["sr05"]

    # Strictly closed H1 context
    h1_h = df_h1["high"].to_numpy(np.float64)
    h1_l = df_h1["low"].to_numpy(np.float64)
    h1_c = df_h1["close"].to_numpy(np.float64)
    h1_v = df_h1["tick_vol"].to_numpy(np.float64)
    h1_atr = wilder_atr(h1_h, h1_l, h1_c, 14)
    h1_pat = ordinal_triplets(h1_c)
    h1_sa = np.zeros(len(h1_c), dtype=np.float64)
    h1_sa[2:] = (np.abs(h1_c[2:] - h1_c[1:-1]) + np.abs(h1_c[1:-1] - h1_c[:-2])) / np.maximum(h1_atr[2:], point)
    h1_vr = np.clip(h1_v / ema_1d(h1_v, 50), 0.2, 5.0)
    d25_h1 = weighted_renyi_decomposition(h1_pat, h1_sa * h1_vr + 1e-6, 25)
    htf = align_closed_htf(t, ltf_min, df_h1, 60, {"d05": d25_h1["sr05"]})

    # Hawkes
    hw_win = max(16, int(240 // ltf_min))
    hw_i = hawkes_seasonal(t, c, hw_win, 2.0)
    calm = hw_i < (12.0 * hw_win / 48.0)

    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 7) & (hours < 17))
    years = t.dt.year.to_numpy(np.int32)
    base_ok = (np.arange(n) >= 350) & sess_ok & (atr > point) & (sp_atr <= 0.30)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    hi10 = pd.Series(h).shift(1).rolling(10, min_periods=10).max().to_numpy(np.float64)
    lo10 = pd.Series(l).shift(1).rolling(10, min_periods=10).min().to_numpy(np.float64)
    in_box = (c <= hi10) & (c >= lo10)
    up_exh = (d25["h05"] <= h_cut) & (d25["sr05"] >= 0.12)
    dn_exh = (d25["h05"] <= h_cut) & (d25["sr05"] <= -0.12)

    sig_early = np.where(calm & in_box & (calm_flow10 >= 0.28) & (~up_exh), 1,
                         np.where(calm & in_box & (calm_flow10 <= -0.28) & (~dn_exh), -1, 0)).astype(np.int8)
    sig_early_h1 = np.where(sig_early * np.sign(htf["d05"]) > 0, sig_early, 0).astype(np.int8)

    sig_pull = np.where(
        calm & (d25["h05"] <= h_cut + 0.01) & (d25["sr05"] >= 0.12) & (l <= ema14 + 0.25 * atr) & (c > ema14) & (clv >= 0.20), 1,
        np.where(calm & (d25["h05"] <= h_cut + 0.01) & (d25["sr05"] <= -0.12) & (h >= ema14 - 0.25 * atr) & (c < ema14) & (clv <= -0.20), -1, 0),
    ).astype(np.int8)
    sig_pull_h1 = np.where(sig_pull * np.sign(htf["d05"]) > 0, sig_pull, 0).astype(np.int8)

    bar_tight = simulate_barriers_bidask(h, l, c, atr, sp_price, 1.8, 1.0, 24)
    bar_bal = simulate_barriers_bidask(h, l, c, atr, sp_price, 2.0, 1.2, 24)

    out = {"spread_pct_atr_2026": round(float(np.median(sp_atr[te_m])) * 100.0, 2)}
    for nm, sg in [
        ("EarlyBox_NoHTF", sig_early),
        ("EarlyBox_+H1_D0.5", sig_early_h1),
        ("EMA14_Pull_NoHTF", sig_pull),
        ("EMA14_Pull_+H1_D0.5", sig_pull_h1),
    ]:
        out[nm] = {
            "tight_1.8x1.0_te": eval_non_overlapping(sg, te_m, bar_tight),
            "bal_2.0x1.2_tr": eval_non_overlapping(sg, tr_m, bar_bal),
            "bal_2.0x1.2_te": eval_non_overlapping(sg, te_m, bar_bal),
            "st_ride_tr": sim_st_ride_honest(sg, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
            "st_ride_te": sim_st_ride_honest(sg, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
        }
    return out


def main():
    res = {}
    for ltf in (5, 15):
        for sym, fn, pt, is247 in [
            ("EURUSD", "eurm1.csv", 1e-5, False),
            ("XAUUSD", "xaum1.csv", 1e-3, False),
            ("BTCUSD", "btcm1.csv", 1e-2, True),
        ]:
            k = f"{sym}_M{ltf}_HTF_H1"
            r = run_one(sym, DATA_DIR / fn, pt, ltf, is247)
            res[k] = r
            print(f"\n================ {k} (spread/ATR={r['spread_pct_atr_2026']:.1f}%) ================")
            for nm in ("EarlyBox_NoHTF", "EarlyBox_+H1_D0.5", "EMA14_Pull_NoHTF", "EMA14_Pull_+H1_D0.5"):
                v = r[nm]
                t1 = v["tight_1.8x1.0_te"]
                bt, be = v["bal_2.0x1.2_tr"], v["bal_2.0x1.2_te"]
                st_tr, st_te = v["st_ride_tr"], v["st_ride_te"]
                print(f"  {nm:20s} | 1.8:1 OOS26={t1['mean_r']:+.3f}R (PF {t1['pf']:.2f}, n={t1['n']:3d}) | "
                      f"2:1.2 TR={bt['mean_r']:+.3f}R→OOS26={be['mean_r']:+.3f}R (PF {be['pf']:.2f}) | "
                      f"ST TR={st_tr['mean_r']:+.3f}R→OOS26={st_te['mean_r']:+.3f}R (PF {st_te['pf']:.2f}, n={st_te['n']:3d})")
    OUT_JSON.write_text(json.dumps(res, indent=2, ensure_ascii=False), encoding="utf-8")


if __name__ == "__main__":
    main()
