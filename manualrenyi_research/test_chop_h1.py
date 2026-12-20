#!/usr/bin/env python3
"""Honest H1 test of Choppiness Index (CHOP) for filtering chop/whipsaw on EURUSD, XAUUSD, BTCUSD.

Reuses exact v2.51/v2.52 signals (EarlyBox & Pullback with BV14 floor 0.80*ATR, soft H4 D_0.5).
Tests:
  - CHOP(14) < 61.8, < 55.0, < 50.0  (classic: block high-CHOP chop)
  - CHOP(14) >= 50.0, >= 55.0        (compression check: does EarlyBox actually LIVE in high CHOP?)
  - CHOP(24) < 61.8, < 55.0
  - Same checks on Mode 5 Pullback (VWAP/EMA14)
Reports Train <= 2025 vs Blind OOS 2026: E[R], PF, WR%, sumR, maxLS, n.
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
from test_h1_precision_layers import align_closed_h4_to_h1
from audit_yesterday_and_prebreakout import rolling_vwap_pressure
from test_cvd_vwap_bv_h1 import bipower_vol_price, anchored_daily_vwap
from test_supertrend_grid_h1 import compute_st, sim_with_streak

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "chop_filter_h1.json"


def choppiness_index(h: np.ndarray, l: np.ndarray, c: np.ndarray, win: int = 14) -> np.ndarray:
    n = len(c)
    tr = np.zeros(n, dtype=np.float64)
    tr[0] = h[0] - l[0]
    pc = c[:-1]
    tr[1:] = np.maximum.reduce([h[1:] - l[1:], np.abs(h[1:] - pc), np.abs(l[1:] - pc)])
    sum_tr = pd.Series(tr).rolling(win, min_periods=win).sum().to_numpy(np.float64)
    hh = pd.Series(h).rolling(win, min_periods=win).max().to_numpy(np.float64)
    ll = pd.Series(l).rolling(win, min_periods=win).min().to_numpy(np.float64)
    rng = np.maximum(hh - ll, 1e-12)
    ratio = np.maximum(sum_tr / rng, 1.0)
    chop = 100.0 * np.log10(ratio) / np.log10(float(win))
    return np.nan_to_num(chop, nan=50.0)


def fresh(arr: np.ndarray) -> np.ndarray:
    out = np.zeros_like(arr)
    prev = 0
    for i in range(len(arr)):
        if arr[i] != 0 and arr[i] != prev:
            out[i] = arr[i]
        prev = arr[i]
    return out


def eval_pair(sig, tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, label):
    tr = sim_with_streak(sig, tr_m, o, h, l, c, vu, sp, st_dir, st_val, 72)
    te = sim_with_streak(sig, te_m, o, h, l, c, vu, sp, st_dir, st_val, 72)
    print(f"  {label:<28} | TR {tr['er']:+.3f}R (PF {tr['pf']:.2f}, n={tr['n']:3d}, LS={tr['max_ls']:2d}) -> "
          f"OOS {te['er']:+.3f}R (PF {te['pf']:.2f}, WR {te['wr']:4.1f}%, sum={te['sum_r']:+5.1f}R, LS={te['max_ls']:2d}, n={te['n']:3d})")
    return {"label": label, "train": tr, "oos26": te}


def run_symbol(sym: str, path: Path, point: float, is_24_7: bool) -> dict:
    df = load_and_agg(path, 60)
    df4 = load_and_agg(path, 240)
    t = df["time"]
    o = df["open"].to_numpy(np.float64)
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    v = df["tick_vol"].to_numpy(np.float64)
    sp = df["spread"].to_numpy(np.float64) * point
    n = len(c)

    atr = wilder_atr(h, l, c, 14)
    bv = bipower_vol_price(c, 14)
    vu = np.maximum(bv, 0.80 * atr)
    sp_atr = sp / np.maximum(atr, point)
    st_dir, st_val = compute_st(h, l, c, atr, 3.5)

    chop14 = choppiness_index(h, l, c, 14)
    chop24 = choppiness_index(h, l, c, 24)

    pat = ordinal_triplets(c)
    sa = np.zeros(n, dtype=np.float64)
    sa[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    vr = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = sa * vr + 1e-6
    d10 = weighted_renyi_decomposition(pat, w_flow, 10)
    d25 = weighted_renyi_decomposition(pat, w_flow, 25)
    clv = ((c - l) - (h - c)) / np.maximum(h - l, point)
    _, p_clv10 = rolling_vwap_pressure(h, l, c, v, atr, 10)
    calm_flow10 = 0.55 * p_clv10 + 0.45 * d10["sr05"]

    hi10 = pd.Series(h).shift(1).rolling(10, min_periods=10).max().to_numpy(np.float64)
    lo10 = pd.Series(l).shift(1).rolling(10, min_periods=10).min().to_numpy(np.float64)
    in_box = (c <= hi10) & (c >= lo10)
    up_exh = (c - pd.Series(l).rolling(5).min().to_numpy(np.float64)) > 3.2 * atr
    dn_exh = (pd.Series(h).rolling(5).max().to_numpy(np.float64) - c) > 3.2 * atr

    h4_h, h4_l, h4_c, h4_v = (df4[x].to_numpy(np.float64) for x in ("high", "low", "close", "tick_vol"))
    atr4 = wilder_atr(h4_h, h4_l, h4_c, 14)
    pat4 = ordinal_triplets(h4_c)
    sa4 = np.zeros(len(h4_c), dtype=np.float64)
    sa4[2:] = (np.abs(h4_c[2:] - h4_c[1:-1]) + np.abs(h4_c[1:-1] - h4_c[:-2])) / np.maximum(atr4[2:], point)
    vr4 = np.clip(h4_v / ema_1d(h4_v, 50), 0.2, 5.0)
    d25_h4 = weighted_renyi_decomposition(pat4, sa4 * vr4 + 1e-6, 25)
    htf = align_closed_h4_to_h1(t, df4, {"d05": d25_h4["sr05"]})
    allow_up = htf["d05"] > -0.06
    allow_dn = htf["d05"] < 0.06

    hw_i = hawkes_seasonal(t, c, 24, 2.0)
    calm = hw_i < 6.0

    s_e = fresh(np.where(
        calm & in_box & (calm_flow10 >= 0.28) & (~up_exh) & allow_up, 1,
        np.where(calm & in_box & (calm_flow10 <= -0.28) & (~dn_exh) & allow_dn, -1, 0)
    ).astype(np.int8))
    lvl = ema_1d(c, 14) if is_24_7 else anchored_daily_vwap(t, h, l, c, v)
    s_p = fresh(np.where(
        calm & allow_up & (d25["h05"] <= 0.93) & (d25["sr05"] >= 0.12) & (l <= lvl + 0.25 * atr) & (c > lvl) & (clv >= 0.20), 1,
        np.where(calm & allow_dn & (d25["h05"] <= 0.93) & (d25["sr05"] <= -0.12) & (h >= lvl - 0.25 * atr) & (c < lvl) & (clv <= -0.20), -1, 0)
    ).astype(np.int8))

    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 7) & (hours < 17))
    years = t.dt.year.to_numpy(np.int32)
    base_ok = (np.arange(n) >= 200) & sess_ok & (atr > point) & (sp_atr <= 0.35)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    print(f"\n==================== {sym}_H1 ====================")
    eb_chops = chop14[s_e != 0]
    print(f"  (EarlyBox entry CHOP14 quantiles: p25={np.percentile(eb_chops,25):.1f}, med={np.median(eb_chops):.1f}, p75={np.percentile(eb_chops,75):.1f})")

    rows = []
    print("-- Mode 4 EarlyBox --")
    rows.append(eval_pair(s_e, tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "Base EarlyBox"))
    rows.append(eval_pair(np.where(chop14 < 61.8, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "EarlyBox CHOP14 < 61.8"))
    rows.append(eval_pair(np.where(chop14 < 55.0, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "EarlyBox CHOP14 < 55.0"))
    rows.append(eval_pair(np.where(chop14 < 50.0, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "EarlyBox CHOP14 < 50.0"))
    rows.append(eval_pair(np.where(chop14 >= 50.0, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "EarlyBox CHOP14 >= 50.0"))
    rows.append(eval_pair(np.where(chop14 >= 55.0, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "EarlyBox CHOP14 >= 55.0"))
    rows.append(eval_pair(np.where(chop24 < 61.8, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "EarlyBox CHOP24 < 61.8"))
    rows.append(eval_pair(np.where(chop24 < 55.0, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "EarlyBox CHOP24 < 55.0"))

    pb_rows = []
    print("-- Mode 5 Pullback (VWAP/EMA14) --")
    pb_rows.append(eval_pair(s_p, tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "Base Pullback"))
    pb_rows.append(eval_pair(np.where(chop14 < 61.8, s_p, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "Pullback CHOP14 < 61.8"))
    pb_rows.append(eval_pair(np.where(chop14 < 55.0, s_p, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "Pullback CHOP14 < 55.0"))
    pb_rows.append(eval_pair(np.where(chop14 < 50.0, s_p, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "Pullback CHOP14 < 50.0"))
    pb_rows.append(eval_pair(np.where(chop24 < 55.0, s_p, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, "Pullback CHOP24 < 55.0"))
    return {"earlybox": rows, "pullback": pb_rows}


def main():
    out = {}
    for sym, fn, pt, is247 in [
        ("EURUSD", "eurm1.csv", 1e-5, False),
        ("XAUUSD", "xaum1.csv", 1e-3, False),
        ("BTCUSD", "btcm1.csv", 1e-2, True),
    ]:
        out[sym] = run_symbol(sym, DATA_DIR / fn, pt, is247)
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
