#!/usr/bin/env python3
"""SuperTrend multiplier grid (2.0..4.5) & anti-chop test on H1 (EURUSD, XAUUSD, BTCUSD).

Evaluates exact v2.51 logic (BV14 with 0.80*ATR floor, soft H4 D_0.5 gate, Daily VWAP on FX/Metals, EMA14 on BTC)
across Train <= 2025 vs Blind OOS 2026, reporting E[R], PF, WR%, sumR, n, and max losing streak (maxLS).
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
from test_h1_precision_layers import align_closed_h4_to_h1
from audit_yesterday_and_prebreakout import rolling_vwap_pressure
from test_cvd_vwap_bv_h1 import bipower_vol_price, anchored_daily_vwap

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "supertrend_grid_h1.json"


def compute_st(h: np.ndarray, l: np.ndarray, c: np.ndarray, atr: np.ndarray, mult: float):
    n = len(c)
    hl = 0.5 * (h + l)
    raw_u, raw_l = hl + mult * atr, hl - mult * atr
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
    return st_dir, st_val


def sim_with_streak(sig: np.ndarray, mask: np.ndarray, o: np.ndarray, h: np.ndarray,
                    l: np.ndarray, c: np.ndarray, vol_unit: np.ndarray, sp_price: np.ndarray,
                    st_dir: np.ndarray, st_val: np.ndarray, max_bars: int = 72) -> dict:
    """Honest non-overlapping SuperTrend-riding sim with max losing streak."""
    n = len(c)
    rs = []
    i = 1
    while i < n - 2:
        if mask[i] and sig[i] != 0:
            side = int(sig[i])
            sp = sp_price[i]
            entry = (c[i] + sp) if side > 0 else c[i]
            vu = max(vol_unit[i], 1e-12)
            # Match ComputeTrendLevels: SL at ST if on valid side and distance in [0.8, 3.0]*vu, else 2.0*vu
            if side > 0:
                if st_dir[i] > 0 and st_val[i] < entry:
                    d_st = entry - st_val[i]
                    sl = st_val[i] if (0.8 * vu <= d_st <= 3.0 * vu) else (entry - 2.0 * vu)
                else:
                    sl = entry - 2.0 * vu
                r_dist = max(entry - sl, 0.8 * vu)
                sl = entry - r_dist
            else:
                st_ask = st_val[i] + sp
                if st_dir[i] < 0 and st_ask > entry:
                    d_st = st_ask - entry
                    sl = st_ask if (0.8 * vu <= d_st <= 3.0 * vu) else (entry + 2.0 * vu)
                else:
                    sl = entry + 2.0 * vu
                r_dist = max(sl - entry, 0.8 * vu)
                sl = entry + r_dist

            exit_r = None
            j_end = min(n - 1, i + max_bars)
            for j in range(i + 1, j_end + 1):
                spj = sp_price[j]
                if side > 0:
                    if l[j] <= sl:
                        fill = min(sl, o[j])
                        exit_r = (fill - entry) / r_dist
                        i = j
                        break
                    if st_dir[j] < 0 and c[j] <= sl:
                        exit_r = (c[j] - entry) / r_dist
                        i = j
                        break
                    if st_dir[j] > 0 and st_val[j] > sl and st_val[j] < c[j]:
                        sl = st_val[j]
                else:
                    ao, ah, ac = o[j] + spj, h[j] + spj, c[j] + spj
                    st_a = st_val[j] + spj
                    if ah >= sl:
                        fill = max(sl, ao)
                        exit_r = (entry - fill) / r_dist
                        i = j
                        break
                    if st_dir[j] > 0 and ac >= sl:
                        exit_r = (entry - ac) / r_dist
                        i = j
                        break
                    if st_dir[j] < 0 and st_a < sl and st_a > ac:
                        sl = st_a
            if exit_r is None:
                j = j_end
                exit_c = c[j] if side > 0 else (c[j] + sp_price[j])
                exit_r = ((exit_c - entry) if side > 0 else (entry - exit_c)) / r_dist
                i = j
            rs.append(float(exit_r))
        i += 1

    if not rs:
        return {"n": 0, "er": 0.0, "pf": 0.0, "wr": 0.0, "sum_r": 0.0, "max_ls": 0}
    arr = np.asarray(rs, dtype=np.float64)
    wins = arr[arr > 0]
    losses = arr[arr <= 0]
    pf = float(wins.sum() / abs(losses.sum())) if losses.size and abs(losses.sum()) > 1e-12 else (9.99 if wins.size else 0.0)
    max_ls = 0
    cur_ls = 0
    for x in arr:
        if x <= 0:
            cur_ls += 1
            if cur_ls > max_ls:
                max_ls = cur_ls
        else:
            cur_ls = 0
    return {
        "n": int(len(arr)),
        "er": round(float(arr.mean()), 4),
        "pf": round(pf, 2),
        "wr": round(float((arr > 0).mean() * 100.0), 1),
        "sum_r": round(float(arr.sum()), 1),
        "max_ls": int(max_ls),
    }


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
    vu = np.maximum(bv, 0.80 * atr)  # exact v2.51 floor
    sp_atr = sp / np.maximum(atr, point)

    # Kaufman Efficiency Ratio (14) for anti-chop check
    dc_abs = np.zeros(n, dtype=np.float64)
    dc_abs[1:] = np.abs(np.diff(c))
    er14 = np.zeros(n, dtype=np.float64)
    net14 = np.abs(c[14:] - c[:-14])
    sum14 = pd.Series(dc_abs).rolling(14, min_periods=14).sum().to_numpy(np.float64)[14:]
    er14[14:] = net14 / np.maximum(sum14, point)

    # Flow-weighted Renyi + CalmFlow10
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

    # Previous 10-bar box
    hi10 = pd.Series(h).shift(1).rolling(10, min_periods=10).max().to_numpy(np.float64)
    lo10 = pd.Series(l).shift(1).rolling(10, min_periods=10).min().to_numpy(np.float64)
    in_box = (c <= hi10) & (c >= lo10)
    # Anti-exhaustion
    up_exh = (c - pd.Series(l).rolling(5).min().to_numpy(np.float64)) > 3.2 * atr
    dn_exh = (pd.Series(h).rolling(5).max().to_numpy(np.float64) - c) > 3.2 * atr

    # Closed H4 soft gate (exact v2.41/v2.51)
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

    # EarlyBox base signal
    raw_early = np.where(
        calm & in_box & (calm_flow10 >= 0.28) & (~up_exh) & allow_up, 1,
        np.where(calm & in_box & (calm_flow10 <= -0.28) & (~dn_exh) & allow_dn, -1, 0)
    ).astype(np.int8)
    # Pullback signal (Daily VWAP on FX/XAU, EMA14 on 24/7 BTC)
    lvl = ema_1d(c, 14) if is_24_7 else anchored_daily_vwap(t, h, l, c, v)
    raw_pull = np.where(
        calm & allow_up & (d25["h05"] <= 0.93) & (d25["sr05"] >= 0.12) & (l <= lvl + 0.25 * atr) & (c > lvl) & (clv >= 0.20), 1,
        np.where(calm & allow_dn & (d25["h05"] <= 0.93) & (d25["sr05"] <= -0.12) & (h >= lvl - 0.25 * atr) & (c < lvl) & (clv <= -0.20), -1, 0)
    ).astype(np.int8)

    # Fresh transitions only (matches fireArrow in ManualRenyiAdvisor.mq5)
    def fresh(arr):
        out = np.zeros_like(arr)
        prev = 0
        for i in range(len(arr)):
            if arr[i] != 0 and arr[i] != prev:
                out[i] = arr[i]
            prev = arr[i]
        return out

    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 7) & (hours < 17))
    years = t.dt.year.to_numpy(np.int32)
    base_ok = (np.arange(n) >= 200) & sess_ok & (atr > point) & (sp_atr <= 0.35)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    print(f"\n==================== {sym}_H1 ====================")
    res = {"symbol": sym, "st_grid": [], "anti_chop": []}

    print("-- 1) SuperTrend Multiplier Grid (EarlyBox ALL vs WITH_ST) --")
    for mult in (2.0, 2.5, 3.0, 3.5, 4.0, 4.5):
        st_dir, st_val = compute_st(h, l, c, atr, mult)
        s_early = fresh(raw_early)
        s_early_st = np.where(s_early * st_dir > 0, s_early, 0).astype(np.int8)
        r_all = eval_pair(s_early, tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, f"ST={mult:.1f} EarlyBox ALL")
        r_w = eval_pair(s_early_st, tr_m, te_m, o, h, l, c, vu, sp, st_dir, st_val, f"ST={mult:.1f} EarlyBox WITH_ST")
        res["st_grid"].append({"mult": mult, "all": r_all, "with_st": r_w})

    print("-- 2) Anti-Chop Filters at ST=3.5 (EarlyBox ALL) --")
    st_dir35, st_val35 = compute_st(h, l, c, atr, 3.5)
    flips = np.zeros(n, dtype=np.int32)
    flips[1:] = (st_dir35[1:] != st_dir35[:-1]).astype(np.int32)
    flips24 = pd.Series(flips).rolling(24, min_periods=1).sum().to_numpy(np.int32)

    s_e = fresh(raw_early)
    s_p = fresh(raw_pull)
    res["anti_chop"].append(eval_pair(s_e, tr_m, te_m, o, h, l, c, vu, sp, st_dir35, st_val35, "Base EarlyBox (no chop)"))
    res["anti_chop"].append(eval_pair(np.where(flips24 <= 1, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir35, st_val35, "EarlyBox flips24 <= 1"))
    res["anti_chop"].append(eval_pair(np.where(er14 >= 0.25, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir35, st_val35, "EarlyBox ER14 >= 0.25"))
    res["anti_chop"].append(eval_pair(np.where(er14 >= 0.30, s_e, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir35, st_val35, "EarlyBox ER14 >= 0.30"))
    res["anti_chop"].append(eval_pair(s_p, tr_m, te_m, o, h, l, c, vu, sp, st_dir35, st_val35, "Base Pullback (VWAP/EMA14)"))
    res["anti_chop"].append(eval_pair(np.where(flips24 <= 1, s_p, 0).astype(np.int8), tr_m, te_m, o, h, l, c, vu, sp, st_dir35, st_val35, "Pullback flips24 <= 1"))
    return res


def main():
    specs = [
        ("EURUSD", DATA_DIR / "eurm1.csv", 1e-5, False),
        ("XAUUSD", DATA_DIR / "xaum1.csv", 1e-3, False),
        ("BTCUSD", DATA_DIR / "btcm1.csv", 1e-2, True),
    ]
    out = {}
    for sym, path, pt, is247 in specs:
        out[sym] = run_symbol(sym, path, pt, is247)
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
