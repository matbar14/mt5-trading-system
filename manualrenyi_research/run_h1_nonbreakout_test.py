#!/usr/bin/env python3
"""Test Calm Non-Breakout H1 Entry Styles across EURUSD, XAUUSD, BTCUSD (Train <=2025 -> OOS 2026).

Answers the trader's real question: "Chasing a box breakout feels scary — can we enter
calmly WITHOUT chasing spikes and keep positive expectancy?"

Compares 5 H1 entry styles (honest Bid/Ask, Ask-buffered short stops, open-gap slippage):
  1. Market_BoxBreak_AntiEx   - Chase the breakout close (baseline reference)
  2. Retest_Limit_Edge        - Wait up to 6 H1 bars for price to PULL BACK to broken box edge
                                (fills strictly BETTER price, cancels if missed!)
  3. Retest_Limit_Deep025     - Deeper retest limit (0.25 ATR inside the broken box)
  4. Trend_Pullback_EMA14     - Inside active SR05 trend (|D0.5|>=0.12, H<=0.92), wait for
                                pullback bar touching EMA14 with rejection CLV in trend dir
  5. HighH_Fade_Extremes      - Contrarian entry in high-entropy noise (H>=0.91, |z24|>=1.8)
  6. Early_InsideBox_Flow     - Enter INSIDE the box BEFORE breakout on strong flow absorption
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
    hawkes_seasonal,
    ordinal_triplets,
    weighted_renyi_decomposition,
    simulate_barriers_bidask,
    eval_non_overlapping,
)
from run_h1_h4_oos import sim_st_ride_honest
from audit_yesterday_and_prebreakout import rolling_vwap_pressure

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "h1_nonbreakout_entries.json"


def sim_limit_retest_st(brk_sig: np.ndarray, lvl_price: np.ndarray, mask: np.ndarray,
                        o: np.ndarray, h: np.ndarray, l: np.ndarray, c: np.ndarray,
                        atr: np.ndarray, sp_price: np.ndarray, st_dir: np.ndarray,
                        st_val: np.ndarray, offset_atr: float = 0.0, wait_bars: int = 6,
                        max_hold: int = 72) -> dict:
    """When bar i breaks out with brk_sig[i] = +1/-1, place a LIMIT order at
    lvl_price[i] - side * offset_atr * atr[i]. Wait up to wait_bars for a real fill!
    """
    n = len(c)
    idx = np.where(mask & (brk_sig != 0) & (np.arange(n) < n - wait_bars - 4))[0]
    rs = []
    missed = 0
    nxt = -1
    for i in idx:
        if i < nxt:
            continue
        side = int(brk_sig[i])
        a = max(atr[i], 1e-12)
        lim = lvl_price[i] - side * offset_atr * a

        # Search for limit fill in [i+1 .. i+wait_bars]
        fill_j = -1
        for k in range(i + 1, min(n - 2, i + wait_bars + 1)):
            sp_k = sp_price[k]
            if side > 0:
                # Buy Limit fills when Ask_low <= lim -> Bid_low + sp_k <= lim
                if l[k] + sp_k <= lim:
                    fill_j = k
                    break
            else:
                # Sell Limit fills when Bid_high >= lim
                if h[k] >= lim:
                    fill_j = k
                    break
        if fill_j < 0:
            missed += 1
            continue

        entry = lim
        sp_f = sp_price[fill_j]
        if side > 0:
            raw_sl = min(st_val[fill_j], entry - 1.5 * a) if (st_dir[fill_j] > 0 and st_val[fill_j] < entry) else (entry - 2.0 * a)
            r_dist = max(entry - raw_sl, 1.5 * a)
            sl = entry - r_dist
        else:
            raw_sl = max(st_val[fill_j] + sp_f, entry + 1.5 * a) if (st_dir[fill_j] < 0 and st_val[fill_j] > entry) else (entry + 2.0 * a + sp_f)
            r_dist = max(raw_sl - entry, 1.5 * a)
            sl = entry + r_dist

        exit_j = min(n - 1, fill_j + max_hold)
        r_out = 0.0
        for j in range(fill_j + 1, min(n, fill_j + max_hold + 1)):
            sp_j = sp_price[j]
            if side > 0:
                if l[j] <= sl:
                    r_out = (min(sl, o[j]) - entry) / r_dist
                    exit_j = j
                    break
                if st_dir[j] < 0 and c[j] <= sl:
                    r_out = (c[j] - entry) / r_dist
                    exit_j = j
                    break
                if j == fill_j + max_hold:
                    r_out = (c[j] - entry) / r_dist
                    exit_j = j
                    break
                if st_dir[j] > 0 and st_val[j] > sl and st_val[j] < c[j]:
                    sl = st_val[j]
            else:
                ask_o, ask_h, ask_c = o[j] + sp_j, h[j] + sp_j, c[j] + sp_j
                st_ask = st_val[j] + sp_j
                if ask_h >= sl:
                    r_out = (entry - max(sl, ask_o)) / r_dist
                    exit_j = j
                    break
                if st_dir[j] > 0 and ask_c >= sl:
                    r_out = (entry - ask_c) / r_dist
                    exit_j = j
                    break
                if j == fill_j + max_hold:
                    r_out = (entry - ask_c) / r_dist
                    exit_j = j
                    break
                if st_dir[j] < 0 and st_ask < sl and st_ask > ask_c:
                    sl = st_ask
        rs.append(r_out)
        nxt = exit_j + 1

    if len(rs) < 5:
        return {"n": len(rs), "missed": missed, "mean_r": 0.0, "sum_r": 0.0, "pf": 0.0, "wr": 0.0}
    arr = np.array(rs, dtype=np.float64)
    gp = float(arr[arr > 0].sum())
    gl = float(-arr[arr < 0].sum())
    pf = gp / gl if gl > 1e-9 else 0.0
    return {
        "n": int(len(arr)),
        "missed": int(missed),
        "fill_pct": round(len(arr) / max(1, len(arr) + missed) * 100.0, 1),
        "mean_r": round(float(arr.mean()), 4),
        "sum_r": round(float(arr.sum()), 2),
        "pf": round(pf, 3),
        "wr": round(float((arr > 0).mean() * 100.0), 1),
    }


def run_one(sym: str, path: Path, point: float, is_24_7: bool) -> dict:
    df = load_and_agg(path, 60)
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

    hl = 0.5 * (h + l)
    raw_u = hl + 3.5 * atr
    raw_l = hl - 3.5 * atr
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
    step_amp = np.zeros(n, dtype=np.float64)
    step_amp[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    v_rel = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = step_amp * v_rel + 1e-6

    d10 = weighted_renyi_decomposition(pat, w_flow, 10)
    d25 = weighted_renyi_decomposition(pat, w_flow, 25)
    ema14 = ema_1d(c, 14)
    ema24 = ema_1d(c, 24)
    z24 = (c - ema24) / np.maximum(atr, point)
    clv = ((c - l) - (h - c)) / np.maximum(h - l, point)
    _, p_clv10 = rolling_vwap_pressure(h, l, c, v, atr, 10)

    hw_i = hawkes_seasonal(t, c, 24, 2.0)
    calm = hw_i < 6.0

    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 6) & (hours < 20))
    years = t.dt.year.to_numpy(np.int32)
    base_ok = (np.arange(n) >= 120) & sess_ok & (atr > point) & (sp_atr <= 0.30)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    # 10-bar box breakout (Anti-Exhaustion)
    hi10 = pd.Series(h).shift(1).rolling(10, min_periods=10).max().to_numpy(np.float64)
    lo10 = pd.Series(l).shift(1).rolling(10, min_periods=10).min().to_numpy(np.float64)
    brk_raw = np.where(c > hi10, 1, np.where(c < lo10, -1, 0)).astype(np.int8)
    up_exh = (d25["h05"] <= 0.92) & (d25["sr05"] >= 0.12)
    dn_exh = (d25["h05"] <= 0.92) & (d25["sr05"] <= -0.12)
    brk_anti = np.where(calm & (brk_raw == 1) & (~up_exh), 1,
                        np.where(calm & (brk_raw == -1) & (~dn_exh), -1, 0)).astype(np.int8)
    brk_lvl = np.where(brk_anti == 1, hi10, np.where(brk_anti == -1, lo10, c))

    # Pullback inside active SR05 trend (buy dip / sell rally touching EMA14!)
    tr_bull = (d25["h05"] <= 0.93) & (d25["sr05"] >= 0.12) & (l <= ema14 + 0.25 * atr) & (c > ema14) & (clv >= 0.20)
    tr_bear = (d25["h05"] <= 0.93) & (d25["sr05"] <= -0.12) & (h >= ema14 - 0.25 * atr) & (c < ema14) & (clv <= -0.20)
    sig_pull = np.where(calm & tr_bull, 1, np.where(calm & tr_bear, -1, 0)).astype(np.int8)

    # High-Entropy Fade (contrarian reversal at range extreme)
    rej_dn = (z24 >= 1.8) & ((pat == 4) | (pat == 1)) & (clv <= -0.25)
    rej_up = (z24 <= -1.8) & ((pat == 2) | (pat == 3)) & (clv >= 0.25)
    sig_fade = np.where((d25["h05"] >= 0.91) & rej_up, 1,
                        np.where((d25["h05"] >= 0.91) & rej_dn, -1, 0)).astype(np.int8)
    bar_fade = simulate_barriers_bidask(h, l, c, atr, sp_price, 2.0, 1.2, 24)

    # Early INSIDE box (no breakout yet) on strong hidden volume pressure
    in_box = (c <= hi10) & (c >= lo10)
    s_flow = 0.55 * p_clv10 + 0.45 * d10["sr05"]
    sig_early = np.where(calm & in_box & (s_flow >= 0.28) & (~up_exh), 1,
                         np.where(calm & in_box & (s_flow <= -0.28) & (~dn_exh), -1, 0)).astype(np.int8)

    return {
        "1_Market_Breakout_AntiEx": {
            "tr": sim_st_ride_honest(brk_anti, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
            "te": sim_st_ride_honest(brk_anti, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
        },
        "2_Retest_Limit_Edge_0.0ATR": {
            "tr": sim_limit_retest_st(brk_anti, brk_lvl, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 0.0, 6, 72),
            "te": sim_limit_retest_st(brk_anti, brk_lvl, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 0.0, 6, 72),
        },
        "3_Retest_Limit_Deep_0.25ATR": {
            "tr": sim_limit_retest_st(brk_anti, brk_lvl, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 0.25, 6, 72),
            "te": sim_limit_retest_st(brk_anti, brk_lvl, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 0.25, 6, 72),
        },
        "4_Trend_Pullback_EMA14": {
            "tr": sim_st_ride_honest(sig_pull, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
            "te": sim_st_ride_honest(sig_pull, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
        },
        "5_HighH_Fade_Extremes": {
            "tr": eval_non_overlapping(sig_fade, tr_m, bar_fade),
            "te": eval_non_overlapping(sig_fade, te_m, bar_fade),
        },
        "6_Early_InsideBox_Flow": {
            "tr": sim_st_ride_honest(sig_early, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
            "te": sim_st_ride_honest(sig_early, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
        },
    }


def main():
    out = {}
    for sym, fn, pt, is247 in [
        ("EURUSD", "eurm1.csv", 1e-5, False),
        ("XAUUSD", "xaum1.csv", 1e-3, False),
        ("BTCUSD", "btcm1.csv", 1e-2, True),
    ]:
        r = run_one(sym, DATA_DIR / fn, pt, is247)
        out[sym] = r
        print(f"\n================ {sym}_H1 CALM ENTRY COMPARISON ================")
        for k, v in r.items():
            tr, te = v["tr"], v["te"]
            wr_te = te.get("wr", te.get("win_pct", 0))
            fill_s = f" fill={te['fill_pct']}%" if "fill_pct" in te else ""
            print(f"  {k:28s} | TR E[R]={tr['mean_r']:+.3f} (PF {tr['pf']:.2f}, n={tr['n']:3d}) -> "
                  f"OOS26 E[R]={te['mean_r']:+.3f} (PF {te['pf']:.2f}, WR {wr_te:4.1f}%, sum={te['sum_r']:+5.1f}R, n={te['n']:3d}{fill_s})")
    OUT_JSON.write_text(json.dumps(out, indent=2, ensure_ascii=False), encoding="utf-8")


if __name__ == "__main__":
    main()
