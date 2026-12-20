#!/usr/bin/env python3
"""Head-to-Head H1 Test: BVC-CVD Divergence, VWAP/POC vs EMA14, and Bipower Variation vs ATR.

Tests on EURUSD, XAUUSD, BTCUSD H1 (Train <= 2025 -> Blind OOS 2026, exact Bid/Ask & gaps):
  1. Level Comparison (inside active SR05 wave + soft H4 D0.5):
       - EMA14 Pullback (current v2.41 baseline)
       - VWAP_24 Pullback (rolling 24h volume-weighted avg price)
       - VWAP_Day Pullback (anchored daily VWAP)
       - POC_24 Pullback (rolling 24h volume-profile Point of Control)
  2. Volatility Yardstick Comparison (on EarlyBox & EMA14 Pullback):
       - Wilder ATR(14) (baseline)
       - Bipower Variation (BV14, jump-resistant!)
       - Garman-Klass (GK14, OHLC log-efficient!)
  3. Cumulative Volume Delta (BVC-CVD) Divergence:
       - Bearish div: Price makes N-bar High, CVD does NOT confirm + CLV <= -0.15
       - Bullish div: Price makes N-bar Low,  CVD does NOT confirm + CLV >= +0.15
       - Tested at N=12 & N=24 (both 2:1.2 and 1.5:1.5), PLUS as a High-H reversal filter!
"""
from __future__ import annotations

import json
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.stats import norm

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
from test_h1_precision_layers import align_closed_h4_to_h1
from audit_yesterday_and_prebreakout import rolling_vwap_pressure

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "cvd_vwap_bv_h1.json"


def bipower_vol_price(c: np.ndarray, win: int = 14) -> np.ndarray:
    """Bipower Variation (jump-immune continuous volatility) scaled to price ATR-like units."""
    n = len(c)
    ac = np.zeros(n, dtype=np.float64)
    ac[1:] = np.abs(np.diff(c))
    bp = np.zeros(n, dtype=np.float64)
    bp[2:] = (np.pi / 2.0) * ac[2:] * ac[1:-1]
    s = pd.Series(bp).rolling(win, min_periods=win).mean().to_numpy(np.float64)
    # Match Wilder ATR scale (~1.25 * sqrt(BV))
    return np.nan_to_num(np.sqrt(np.maximum(s, 1e-18)) * 1.25, nan=0.0)


def garman_klass_price(o: np.ndarray, h: np.ndarray, l: np.ndarray, c: np.ndarray, win: int = 14) -> np.ndarray:
    """Garman-Klass OHLC realized volatility scaled to price units."""
    hl = np.log(np.maximum(h, 1e-12) / np.maximum(l, 1e-12))
    co = np.log(np.maximum(c, 1e-12) / np.maximum(o, 1e-12))
    gk = np.maximum(0.5 * hl * hl - (2.0 * np.log(2.0) - 1.0) * co * co, 0.0)
    s = pd.Series(gk).rolling(win, min_periods=win).mean().to_numpy(np.float64)
    return np.nan_to_num(np.sqrt(np.maximum(s, 0.0)) * c * 1.25, nan=0.0)


def rolling_vwap(h: np.ndarray, l: np.ndarray, c: np.ndarray, v: np.ndarray, win: int = 24) -> np.ndarray:
    typ = (h + l + c) / 3.0
    vv = np.maximum(v, 1.0)
    cs_tv = np.concatenate([[0.0], np.cumsum(typ * vv)])
    cs_v = np.concatenate([[0.0], np.cumsum(vv)])
    out = c.copy()
    if len(c) >= win:
        out[win - 1:] = (cs_tv[win:] - cs_tv[:-win]) / (cs_v[win:] - cs_v[:-win])
    return out


def anchored_daily_vwap(t: pd.Series, h: np.ndarray, l: np.ndarray, c: np.ndarray, v: np.ndarray) -> np.ndarray:
    dates = t.dt.date.to_numpy()
    typ = (h + l + c) / 3.0
    vv = np.maximum(v, 1.0)
    out = c.copy()
    cur_d = dates[0]
    stv, sv = 0.0, 0.0
    for i in range(len(c)):
        if dates[i] != cur_d:
            cur_d = dates[i]
            stv, sv = 0.0, 0.0
        stv += typ[i] * vv[i]
        sv += vv[i]
        out[i] = stv / sv
    return out


def rolling_poc(h: np.ndarray, l: np.ndarray, c: np.ndarray, v: np.ndarray, win: int = 24, n_bins: int = 12) -> np.ndarray:
    """Fast causal rolling volume Point of Control (price bin with highest tick volume)."""
    n = len(c)
    typ = (h + l + c) / 3.0
    vv = np.maximum(v, 1.0)
    out = c.copy()
    for i in range(win, n):
        lo = l[i - win + 1: i + 1].min()
        hi = h[i - win + 1: i + 1].max()
        span = hi - lo
        if span <= 1e-12:
            out[i] = c[i]
            continue
        ts = typ[i - win + 1: i + 1]
        vs = vv[i - win + 1: i + 1]
        bi = np.clip(((ts - lo) / span * n_bins).astype(np.int32), 0, n_bins - 1)
        hist = np.bincount(bi, weights=vs, minlength=n_bins)
        best = int(np.argmax(hist))
        out[i] = lo + (best + 0.5) * span / n_bins
    return out


def sim_pullback_with_vol(sig: np.ndarray, mask: np.ndarray, o: np.ndarray, h: np.ndarray,
                          l: np.ndarray, c: np.ndarray, vol_unit: np.ndarray, sp_price: np.ndarray,
                          st_dir: np.ndarray, st_val: np.ndarray, max_bars: int = 72) -> dict:
    """Same SuperTrend ride as baseline, replacing ATR with any volatility estimator `vol_unit`."""
    return sim_st_ride_honest(sig, mask, o, h, l, c, np.maximum(vol_unit, 1e-12), sp_price, st_dir, st_val, max_bars)


def run_one(sym: str, path: Path, point: float, is_24_7: bool) -> dict:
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
    bv = bipower_vol_price(c, 14)
    gk = garman_klass_price(o, h, l, c, 14)
    sp_atr = sp_price / np.maximum(atr, point)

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

    # Reference levels
    ema14 = ema_1d(c, 14)
    vwap24 = rolling_vwap(h, l, c, v, 24)
    vwap_day = anchored_daily_vwap(t, h, l, c, v)
    poc24 = rolling_poc(h, l, c, v, 24, 12)

    # Closed H4 context (soft gate matching v2.41!)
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

    # Cumulative Volume Delta (BVC proxy: CLV-weighted AND Gaussian CDF BVC!)
    cvd_clv = np.cumsum(v * clv)
    dc = np.zeros(n, dtype=np.float64)
    dc[1:] = np.diff(c)
    sig_dc = pd.Series(dc).rolling(24, min_periods=10).std(ddof=0).to_numpy(np.float64)
    sig_dc = np.nan_to_num(sig_dc, nan=1.0)
    z_dc = dc / np.maximum(sig_dc, point)
    delta_bvc = v * (2.0 * norm.cdf(z_dc) - 1.0)
    cvd_bvc = np.cumsum(delta_bvc)

    hw_i = hawkes_seasonal(t, c, 24, 2.0)
    calm = hw_i < 6.0

    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 6) & (hours < 20))
    years = t.dt.year.to_numpy(np.int32)
    base_ok = (np.arange(n) >= 200) & sess_ok & (atr > point) & (sp_atr <= 0.30)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    # --- 1. Level Comparison (Pullback inside SR05 wave + soft H4) ---
    def make_pull(lvl: np.ndarray):
        bu = calm & allow_up & (d25["h05"] <= 0.93) & (d25["sr05"] >= 0.12) & (l <= lvl + 0.25 * atr) & (c > lvl) & (clv >= 0.20)
        bd = calm & allow_dn & (d25["h05"] <= 0.93) & (d25["sr05"] <= -0.12) & (h >= lvl - 0.25 * atr) & (c < lvl) & (clv <= -0.20)
        return np.where(bu, 1, np.where(bd, -1, 0)).astype(np.int8)

    sig_ema14 = make_pull(ema14)
    sig_vwap24 = make_pull(vwap24)
    sig_vwap_d = make_pull(vwap_day)
    sig_poc24 = make_pull(poc24)

    # --- 2. EarlyBox (for Vol estimator comparison + CVD filter) ---
    hi10 = pd.Series(h).shift(1).rolling(10, min_periods=10).max().to_numpy(np.float64)
    lo10 = pd.Series(l).shift(1).rolling(10, min_periods=10).min().to_numpy(np.float64)
    in_box = (c <= hi10) & (c >= lo10)
    up_exh = (d25["h05"] <= 0.92) & (d25["sr05"] >= 0.12)
    dn_exh = (d25["h05"] <= 0.92) & (d25["sr05"] <= -0.12)
    sig_early = np.where(calm & allow_up & in_box & (calm_flow10 >= 0.28) & (~up_exh), 1,
                         np.where(calm & allow_dn & in_box & (calm_flow10 <= -0.28) & (~dn_exh), -1, 0)).astype(np.int8)

    # --- 3. BVC-CVD Divergence Signals (price new N-bar high/low, CVD fails to confirm!) ---
    def make_cvd_div(cvd_arr: np.ndarray, lb: int = 12, rej_clv: float = 0.15):
        ph = pd.Series(h).shift(1).rolling(lb, min_periods=lb).max().to_numpy(np.float64)
        pl = pd.Series(l).shift(1).rolling(lb, min_periods=lb).min().to_numpy(np.float64)
        ch = pd.Series(cvd_arr).shift(1).rolling(lb, min_periods=lb).max().to_numpy(np.float64)
        cl_ = pd.Series(cvd_arr).shift(1).rolling(lb, min_periods=lb).min().to_numpy(np.float64)
        bear_div = (h > ph) & (cvd_arr < ch) & (clv <= -rej_clv)
        bull_div = (l < pl) & (cvd_arr > cl_) & (clv >= rej_clv)
        return np.where(bull_div, 1, np.where(bear_div, -1, 0)).astype(np.int8)

    sig_cdiv_clv12 = make_cvd_div(cvd_clv, 12, 0.15)
    sig_cdiv_clv24 = make_cvd_div(cvd_clv, 24, 0.15)
    sig_cdiv_bvc24 = make_cvd_div(cvd_bvc, 24, 0.15)
    sig_cdiv_bvc24_hh = np.where(d25["h05"] >= 0.90, sig_cdiv_bvc24, 0).astype(np.int8)

    # CVD Divergence as a counter-signal filter against EarlyBox (skip if CVD disagrees!)
    ph12 = pd.Series(h).shift(1).rolling(12, min_periods=12).max().to_numpy(np.float64)
    pl12 = pd.Series(l).shift(1).rolling(12, min_periods=12).min().to_numpy(np.float64)
    cvdh12 = pd.Series(cvd_clv).shift(1).rolling(12, min_periods=12).max().to_numpy(np.float64)
    cvdl12 = pd.Series(cvd_clv).shift(1).rolling(12, min_periods=12).min().to_numpy(np.float64)
    bear_warn = (h > ph12) & (cvd_clv < cvdh12)
    bull_warn = (l < pl12) & (cvd_clv > cvdl12)
    sig_early_nocvd = np.where((sig_early == 1) & (~bear_warn), 1,
                               np.where((sig_early == -1) & (~bull_warn), -1, 0)).astype(np.int8)

    bar_2_12 = simulate_barriers_bidask(h, l, c, atr, sp_price, 2.0, 1.2, 24)
    bar_15_15 = simulate_barriers_bidask(h, l, c, atr, sp_price, 1.5, 1.5, 24)

    res = {
        "LEVELS_ST_RIDE": {
            "EMA14 (baseline)": {"tr": sim_st_ride_honest(sig_ema14, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
                                 "te": sim_st_ride_honest(sig_ema14, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72)},
            "VWAP_24":          {"tr": sim_st_ride_honest(sig_vwap24, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
                                 "te": sim_st_ride_honest(sig_vwap24, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72)},
            "VWAP_Day":         {"tr": sim_st_ride_honest(sig_vwap_d, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
                                 "te": sim_st_ride_honest(sig_vwap_d, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72)},
            "POC_24":           {"tr": sim_st_ride_honest(sig_poc24, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
                                 "te": sim_st_ride_honest(sig_poc24, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72)},
        },
        "VOL_YARDSTICK_ON_EARLYBOX": {
            "ATR_14 (baseline)": {"tr": sim_pullback_with_vol(sig_early, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
                                  "te": sim_pullback_with_vol(sig_early, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72)},
            "Bipower_BV14":      {"tr": sim_pullback_with_vol(sig_early, tr_m, o, h, l, c, bv, sp_price, st_dir, st_val, 72),
                                  "te": sim_pullback_with_vol(sig_early, te_m, o, h, l, c, bv, sp_price, st_dir, st_val, 72)},
            "GarmanKlass_GK14":  {"tr": sim_pullback_with_vol(sig_early, tr_m, o, h, l, c, gk, sp_price, st_dir, st_val, 72),
                                  "te": sim_pullback_with_vol(sig_early, te_m, o, h, l, c, gk, sp_price, st_dir, st_val, 72)},
        },
        "CVD_DIVERGENCE_REVERSAL": {
            "CVD_CLV_12 (2:1.2)":    {"tr": eval_non_overlapping(sig_cdiv_clv12, tr_m, bar_2_12),
                                      "te": eval_non_overlapping(sig_cdiv_clv12, te_m, bar_2_12)},
            "CVD_CLV_24 (2:1.2)":    {"tr": eval_non_overlapping(sig_cdiv_clv24, tr_m, bar_2_12),
                                      "te": eval_non_overlapping(sig_cdiv_clv24, te_m, bar_2_12)},
            "CVD_BVC_24 (2:1.2)":    {"tr": eval_non_overlapping(sig_cdiv_bvc24, tr_m, bar_2_12),
                                      "te": eval_non_overlapping(sig_cdiv_bvc24, te_m, bar_2_12)},
            "CVD_BVC_24 (1.5:1.5)":  {"tr": eval_non_overlapping(sig_cdiv_bvc24, tr_m, bar_15_15),
                                      "te": eval_non_overlapping(sig_cdiv_bvc24, te_m, bar_15_15)},
            "CVD_BVC_24_HighH>=0.9": {"tr": eval_non_overlapping(sig_cdiv_bvc24_hh, tr_m, bar_2_12),
                                      "te": eval_non_overlapping(sig_cdiv_bvc24_hh, te_m, bar_2_12)},
            "EarlyBox_+NoCVDDiv":    {"tr": sim_st_ride_honest(sig_early_nocvd, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72),
                                      "te": sim_st_ride_honest(sig_early_nocvd, te_m, o, h, l, c, atr, sp_price, st_dir, st_val, 72)},
        },
    }
    return res


def main():
    out = {}
    for sym, fn, pt, is247 in [
        ("EURUSD", "eurm1.csv", 1e-5, False),
        ("XAUUSD", "xaum1.csv", 1e-3, False),
        ("BTCUSD", "btcm1.csv", 1e-2, True),
    ]:
        r = run_one(sym, DATA_DIR / fn, pt, is247)
        out[sym] = r
        print(f"\n==================== {sym}_H1 ====================")
        for grp, items in r.items():
            print(f"  --- {grp} ---")
            for nm, v in items.items():
                tr, te = v["tr"], v["te"]
                wr = te.get("wr", te.get("win_pct", 0))
                print(f"    {nm:22s} | TR E[R]={tr['mean_r']:+.3f} (PF {tr['pf']:.2f}, n={tr['n']:3d}) -> "
                      f"OOS26 E[R]={te['mean_r']:+.3f} (PF {te['pf']:.2f}, WR {wr:4.1f}%, sum={te['sum_r']:+5.1f}R, n={te['n']:3d})")
    OUT_JSON.write_text(json.dumps(out, indent=2, ensure_ascii=False), encoding="utf-8")


if __name__ == "__main__":
    main()
