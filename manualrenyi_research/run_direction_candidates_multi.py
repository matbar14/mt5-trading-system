#!/usr/bin/env python3
"""Deep Multi-Instrument Directional Discovery (EURUSD, XAUUSD, BTCUSD | M5 & M15).

Why pure static W=25 Signed Renyi (SR05) gave only PF ~1.06 on BTC/XAU and <1 on EUR:
  1) W=25 bars is late (already mid/end of impulse when H0.5 <= 0.90 & Var >= 0.47).
  2) FX (EURUSD) mean-reverts after 25-bar runs, while BTCUSD & XAUUSD continue.
  3) Continuous bar-polling enters mid-swing without structural asymmetry.

Here we test 5 universal, scale-free directional architectures strictly OOS on 2026
(exact MT5 Bid/Ask spread inside barriers, non-overlapping sequential positions):

  A. Fast Signed Renyi Ignition (W_fast=10 inside Hawkes Calm + Entropy Drop dH < 0)
  B. Compression -> Breakout + Flow-Weighted Signed Renyi (Donchian N=12 + zVol + SR05 + Hawkes Calm)
  C. Trend-Pullback Resume: Slow Signed Renyi (W=60) sets side, Fast dip (z_ema or fast J_mono)
     reverts against slow side, trigger on bullish/bearish reversal triplet (pat 2 / pat 4) or CLV
  D. High-Entropy Stretch Fade: H0.5 > 0.93 (efficient noise / range) + |z_ema24| >= 1.8 + rejection CLV
  E. Universal Causal Rolling Barrier-Expectancy Engine (5760-bar sliding Beta-shrunk posterior
     P(TP < SL | State) -> E[R | State] net of live spread/ATR, trade only when E[R] >= min_edge)!
     This exact engine runs in O(1) per bar in MQL5 on ANY instrument without external Python!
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

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "direction_engines_multi.json"


def rolling_max_prev(x: np.ndarray, k: int) -> np.ndarray:
    """max of x[i-k .. i-1]."""
    s = pd.Series(x).shift(1).rolling(k, min_periods=k).max()
    return s.to_numpy(np.float64)


def rolling_min_prev(x: np.ndarray, k: int) -> np.ndarray:
    """min of x[i-k .. i-1]."""
    s = pd.Series(x).shift(1).rolling(k, min_periods=k).min()
    return s.to_numpy(np.float64)


def log_vol_z(v: np.ndarray, win: int = 40) -> np.ndarray:
    lv = np.log(np.maximum(v, 1.0))
    s = pd.Series(lv)
    m = s.shift(1).rolling(win, min_periods=win).mean().to_numpy(np.float64)
    sd = s.shift(1).rolling(win, min_periods=win).std(ddof=0).to_numpy(np.float64)
    z = np.where(sd > 1e-9, (lv - m) / sd, 0.0)
    return np.nan_to_num(z, nan=0.0)


def causal_online_barrier_engine(
    state_id: np.ndarray,
    n_states: int,
    bar_out: dict[str, np.ndarray],
    max_hold: int,
    u_atr: float,
    l_atr: float,
    sp_atr: np.ndarray,
    valid_gate: np.ndarray,
    decay: float = 0.9985,
    prior_strength: float = 25.0,
    min_eff_n: float = 30.0,
    min_er: float = 0.08,
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Strictly causal online estimator of E[R_long | state] and E[R_short | state].

    CRITICAL NO-LOOKAHEAD RULE:
      An observation gathered at bar `q` is ONLY folded into the state table at bar
      `q + max_hold` (after its full barrier horizon has strictly elapsed in real time!).
      Before folding, probabilities are shrunk toward the exact zero-drift Brownian
      barrier prior adjusted for live spread: p0 = max(0.05, (l_atr - sp_atr) / (u_atr + l_atr)).
    """
    n = len(state_id)
    rr = u_atr / l_atr

    eff_n = np.zeros(n_states, dtype=np.float64)
    win_l = np.zeros(n_states, dtype=np.float64)
    win_s = np.zeros(n_states, dtype=np.float64)
    sum_rl = np.zeros(n_states, dtype=np.float64)
    sum_rs = np.zeros(n_states, dtype=np.float64)

    sig = np.zeros(n, dtype=np.int8)
    pred_er = np.zeros(n, dtype=np.float64)
    pred_pwin = np.zeros(n, dtype=np.float64)

    long_r = bar_out["long_r"]
    short_r = bar_out["short_r"]
    long_w = bar_out["long_win"]
    short_w = bar_out["short_win"]

    for i in range(max_hold + 50, n):
        # 1. Fold strictly completed observation from bar q = i - max_hold
        q = i - max_hold
        sq = int(state_id[q])
        if sq >= 0 and np.isfinite(long_r[q]) and np.isfinite(short_r[q]):
            eff_n[sq] = eff_n[sq] * decay + 1.0
            win_l[sq] = win_l[sq] * decay + (1.0 if long_w[q] else 0.0)
            win_s[sq] = win_s[sq] * decay + (1.0 if short_w[q] else 0.0)
            sum_rl[sq] = sum_rl[sq] * decay + long_r[q]
            sum_rs[sq] = sum_rs[sq] * decay + short_r[q]

        if not valid_gate[i]:
            continue
        s = int(state_id[i])
        if s < 0 or eff_n[s] < min_eff_n:
            continue

        # Zero-drift spread-adjusted barrier prior at current bar's live spread
        c_atr = min(sp_atr[i], 0.9 * l_atr)
        p0 = max(0.05, (l_atr - c_atr) / (u_atr + l_atr))
        er0 = p0 * rr - (1.0 - p0)  # negative by exact spread cost!

        w_tot = eff_n[s] + prior_strength
        # Posterior expected R (shrunk toward negative-expectancy random walk er0!)
        er_l = (sum_rl[s] + prior_strength * er0) / w_tot
        er_s = (sum_rs[s] + prior_strength * er0) / w_tot
        pl = (win_l[s] + prior_strength * p0) / w_tot
        ps = (win_s[s] + prior_strength * p0) / w_tot

        # Extra live spread penalty adjustment if current spread differs from cell average
        if er_l >= er_s and er_l >= min_er:
            sig[i] = 1
            pred_er[i] = er_l
            pred_pwin[i] = pl
        elif er_s > er_l and er_s >= min_er:
            sig[i] = -1
            pred_er[i] = er_s
            pred_pwin[i] = ps

    return sig, pred_er, pred_pwin


def run_one(symbol: str, m1_path: Path, point: float, tf_min: int, is_24_7: bool) -> dict:
    df = load_and_agg(m1_path, tf_min)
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
    norm_var = rolling_norm_var(c, atr, 25, point)

    hawkes_win = max(16, int(240 // tf_min))
    hawkes_i = hawkes_seasonal(t, c, hawkes_win, 2.0)
    hawkes_cut = 12.0 * (hawkes_win / 48.0)
    calm = hawkes_i < hawkes_cut

    pat = ordinal_triplets(c)
    step_amp = np.zeros(n, dtype=np.float64)
    step_amp[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    v_rel = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = step_amp * v_rel + 1e-6

    d10 = weighted_renyi_decomposition(pat, w_flow, 10)
    d25 = weighted_renyi_decomposition(pat, w_flow, 25)
    d60 = weighted_renyi_decomposition(pat, w_flow, 60)

    # Structural & flow features (all scale-free)
    rng = np.maximum(h - l, point)
    clv = ((c - l) - (h - c)) / rng  # in [-1, +1]
    z_vol = log_vol_z(v, 40)
    ema24 = ema_1d(c, 24)
    ema60 = ema_1d(c, 60)
    z_ema24 = (c - ema24) / np.maximum(atr, point)
    z_ema60 = (c - ema60) / np.maximum(atr, point)

    hi12 = rolling_max_prev(h, 12)
    lo12 = rolling_min_prev(l, 12)
    brk12 = np.where(c > hi12, 1, np.where(c < lo12, -1, 0)).astype(np.int8)

    # Entropy drop (ignition of structure)
    dh25 = np.zeros(n, dtype=np.float64)
    dh25[3:] = d25["h05"][3:] - d25["h05"][:-3]

    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 7) & (hours < 17))
    base_ok = (np.arange(n) >= 300) & sess_ok & (atr > point) & (sp_atr <= 0.30)

    years = t.dt.year.to_numpy(np.int32)
    train_mask = base_ok & (years <= 2025)
    test_mask = base_ok & (years == 2026)

    max_hold = 36 if tf_min <= 5 else 24
    bar_2to1 = simulate_barriers_bidask(h, l, c, atr, sp_price, 2.0, 1.0, max_hold)
    bar_3to1 = simulate_barriers_bidask(h, l, c, atr, sp_price, 3.0, 1.0, max_hold + 12)
    bar_1to1 = simulate_barriers_bidask(h, l, c, atr, sp_price, 1.5, 1.5, max_hold)

    h_cut = 0.90 if tf_min <= 5 else 0.92
    out = {}

    # --- A. Fast Signed Renyi Ignition (dH < -0.02 + |SR05_10| >= 0.25 + Hawkes Calm) ---
    ign_gate = base_ok & calm & (d25["h05"] <= h_cut) & (dh25 <= -0.015) & (norm_var >= 0.45)
    sig_A = np.where(ign_gate & (np.abs(d10["sr05"]) >= 0.25), np.sign(d10["sr05"]), 0).astype(np.int8)
    out["A_FastRenyi_Ignition_CONT"] = {
        "train_2to1": eval_non_overlapping(sig_A, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_A, test_mask, bar_2to1),
        "test_1to1": eval_non_overlapping(sig_A, test_mask, bar_1to1),
    }

    # --- B1. Breakout + Signed Renyi Alignment + Volume Explosion + Hawkes Calm ---
    brk_gate = base_ok & calm & (brk12 != 0) & (z_vol >= 1.0) & (np.abs(clv) >= 0.35)
    align_sr = (np.sign(d10["sr05"]) == brk12) & (np.sign(clv) == brk12)
    # Variant B1: Low/falling entropy breakout
    sig_B1 = np.where(brk_gate & align_sr & (d25["h05"] <= h_cut + 0.02), brk12, 0).astype(np.int8)
    out["B1_Breakout_SignedRenyi_Vol_2to1"] = {
        "train_2to1": eval_non_overlapping(sig_B1, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_B1, test_mask, bar_2to1),
        "test_3to1": eval_non_overlapping(sig_B1, test_mask, bar_3to1),
        "test_1to1": eval_non_overlapping(sig_B1, test_mask, bar_1to1),
    }

    # Variant B2: Pre-breakout Compression (High H or Low NormVar before breakout bar) -> Impulse Breakout!
    prev_nv = np.r_[0.0, norm_var[:-1]]
    sig_B2 = np.where(brk_gate & align_sr & (prev_nv <= 0.85), brk12, 0).astype(np.int8)
    out["B2_SqueezeBreakout_SignedRenyi_Vol"] = {
        "train_2to1": eval_non_overlapping(sig_B2, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_B2, test_mask, bar_2to1),
        "test_3to1": eval_non_overlapping(sig_B2, test_mask, bar_3to1),
        "test_1to1": eval_non_overlapping(sig_B2, test_mask, bar_1to1),
    }

    # --- C. Trend-Pullback Resume: Slow Signed Renyi (W=60) + Fast Dip + V/Lambda Turn (pat 2 / pat 4) ---
    # Slow regime polarized: |SR05_60| >= 0.10 & H05_60 <= 0.95
    # Fast pullback: price pulled back near EMA24 (|z_ema24| <= 0.8) and current bar turns back with slow dir
    slow_dir = np.where((d60["h05"] <= 0.96) & (np.abs(d60["sr05"]) >= 0.10), np.sign(d60["sr05"]), 0).astype(np.int8)
    turn_up = (slow_dir > 0) & (z_ema24 <= 0.5) & (z_ema24 >= -1.5) & ((pat == 2) | (pat == 0)) & (clv >= 0.30)
    turn_dn = (slow_dir < 0) & (z_ema24 >= -0.5) & (z_ema24 <= 1.5) & ((pat == 4) | (pat == 5)) & (clv <= -0.30)
    sig_C = np.where(base_ok & calm & turn_up, 1, np.where(base_ok & calm & turn_dn, -1, 0)).astype(np.int8)
    out["C_SlowRenyi_PullbackTurn"] = {
        "train_2to1": eval_non_overlapping(sig_C, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_C, test_mask, bar_2to1),
        "test_1to1": eval_non_overlapping(sig_C, test_mask, bar_1to1),
    }

    # --- D. High-Entropy Stretch Fade (H0.5 >= 0.92 = noise/equilibrium + |z_ema24| >= 1.8 + rejection) ---
    rej_dn = (z_ema24 >= 1.8) & ((pat == 4) | (pat == 1)) & (clv <= -0.25)
    rej_up = (z_ema24 <= -1.8) & ((pat == 2) | (pat == 3)) & (clv >= 0.25)
    sig_D = np.where(
        base_ok & (d25["h05"] >= 0.91) & rej_up, 1,
        np.where(base_ok & (d25["h05"] >= 0.91) & rej_dn, -1, 0),
    ).astype(np.int8)
    out["D_HighEntropy_StretchFade"] = {
        "train_2to1": eval_non_overlapping(sig_D, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_D, test_mask, bar_2to1),
        "test_1to1": eval_non_overlapping(sig_D, test_mask, bar_1to1),
    }

    # --- E. Universal Causal Online Barrier Engine (State = Entropy Regime x Signed Renyi x Stretch/Breakout) ---
    # 36 compact interpretable states:
    #   h_bin (3): 0 = low H0.5 (<= h_cut), 1 = mid (<= 0.95), 2 = high (> 0.95)
    #   sr_bin (3): 0 = bear (SR05 <= -0.10), 1 = neutral, 2 = bull (SR05 >= +0.10)
    #   loc_bin (4): 0 = breakout DN / stretch DN (z_ema24 < -1.2), 1 = below mean (-1.2..0),
    #                2 = above mean (0..+1.2), 3 = breakout UP / stretch UP (> +1.2)
    h_bin = np.where(d25["h05"] <= h_cut, 0, np.where(d25["h05"] <= 0.95, 1, 2))
    sr_bin = np.where(d25["sr05"] <= -0.10, 0, np.where(d25["sr05"] >= 0.10, 2, 1))
    loc_bin = np.where(z_ema24 < -1.2, 0, np.where(z_ema24 < 0.0, 1, np.where(z_ema24 <= 1.2, 2, 3)))
    state36 = (h_bin * 12 + sr_bin * 4 + loc_bin).astype(np.int32)

    sig_E08, er_E08, pw_E08 = causal_online_barrier_engine(
        state36, 36, bar_2to1, max_hold, 2.0, 1.0, sp_atr,
        valid_gate=(base_ok & calm), decay=0.999, prior_strength=30.0, min_eff_n=40.0, min_er=0.06,
    )
    sig_E12, _, _ = causal_online_barrier_engine(
        state36, 36, bar_2to1, max_hold, 2.0, 1.0, sp_atr,
        valid_gate=(base_ok & calm), decay=0.999, prior_strength=30.0, min_eff_n=40.0, min_er=0.12,
    )
    out["E1_CausalPosterior_ER_ge_0.06"] = {
        "train_2to1": eval_non_overlapping(sig_E08, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_E08, test_mask, bar_2to1),
        "test_1to1": eval_non_overlapping(sig_E08, test_mask, bar_1to1),
    }
    out["E2_CausalPosterior_ER_ge_0.12"] = {
        "train_2to1": eval_non_overlapping(sig_E12, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_E12, test_mask, bar_2to1),
        "test_1to1": eval_non_overlapping(sig_E12, test_mask, bar_1to1),
    }

    return {
        "symbol": symbol,
        "tf": f"M{tf_min}",
        "spread_pct_atr_2026": round(float(np.median(sp_atr[test_mask])) * 100.0, 2),
        "engines": out,
    }


def main() -> None:
    datasets = [
        ("EURUSD", DATA_DIR / "eurm1.csv", 1e-5, False),
        ("XAUUSD", DATA_DIR / "xaum1.csv", 1e-3, False),
        ("BTCUSD", DATA_DIR / "btcm1.csv", 1e-2, True),
    ]
    summary = {}
    for sym, path, pt, is247 in datasets:
        for tf in (5, 15):
            key = f"{sym}_M{tf}"
            print(f"\n================ {key} ================")
            r = run_one(sym, path, pt, tf, is247)
            summary[key] = r
            for name, m in r["engines"].items():
                tr = m["train_2to1"]
                te = m["test_2to1"]
                t1 = m["test_1to1"]
                t3 = f" | 3:1 E[R]={m['test_3to1']['mean_r']:+.3f} (PF {m['test_3to1']['pf']:.2f})" if "test_3to1" in m else ""
                print(f"  {name:34s} | TR E[R]={tr['mean_r']:+.3f} (PF {tr['pf']:.2f}, n={tr['n']:4d}) -> "
                      f"OOS26 E[R]={te['mean_r']:+.3f} (PF {te['pf']:.2f}, WR {te['win_pct']:4.1f}%, "
                      f"t={te['t_stat']:+.2f}, n={te['n']:4d}) | 1:1 WR={t1['win_pct']:4.1f}%{t3}")

    OUT_JSON.write_text(json.dumps(summary, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
