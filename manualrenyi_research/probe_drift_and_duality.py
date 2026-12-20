#!/usr/bin/env python3
"""Pure Forward-Drift Anatomy & Wider-Barrier Regime Check across EURUSD, XAUUSD, BTCUSD.

Answers two fundamental mathematical questions before touching MQL5:
  Q1: Without any TP/SL geometry artifact, what is the raw OOS conditional drift
      E[(C_{t+h} - C_t) / ATR_t | regime, Signed Renyi] at h = 2, 6, 12, 24 bars
      for EURUSD, XAUUSD, BTCUSD (Train <=2025 vs OOS 2026)?
  Q2: When barrier scale matches regime volatility:
      - Low-Entropy Inefficiency (H0.5_flow <= cut, Hawkes Calm): wider trend barriers
        (SL=2.0 ATR / TP=4.0 ATR, max_hold=48) + SuperTrend-flip exit comparison
      - High-Entropy Equilibrium Stretch (H0.5_flow > cut, |z_ema24| >= 1.8 + ordinal turn):
        mean-reversion barriers (SL=1.2 ATR / TP=2.0 ATR, max_hold=24)
      Does a unified Dual-Regime / Signed-Renyi model hold OOS across all 3 instruments?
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

OUT_FILE = Path(__file__).resolve().parent / "reports" / "tables" / "drift_and_duality.json"


def non_overlap_drift(sig: np.ndarray, mask: np.ndarray, c: np.ndarray,
                      atr: np.ndarray, sp_price: np.ndarray, h: int) -> dict:
    n = len(c)
    idx = np.where(mask & (sig != 0) & (np.arange(n) < n - h))[0]
    if len(idx) < 10:
        return {"n": len(idx), "gross_atr": 0.0, "net_atr": 0.0, "hit_gross_pct": 0.0, "t_net": 0.0}
    gross = []
    net = []
    next_free = -1
    for i in idx:
        if i < next_free:
            continue
        d = float(sig[i])
        a = max(atr[i], 1e-12)
        g = d * (c[i + h] - c[i]) / a
        cost = sp_price[i] / a
        gross.append(g)
        net.append(g - cost)
        next_free = i + h
    ga = np.array(gross)
    na = np.array(net)
    if len(na) < 10:
        return {"n": len(na), "gross_atr": 0.0, "net_atr": 0.0, "hit_gross_pct": 0.0, "t_net": 0.0}
    sd = float(na.std(ddof=1))
    t_net = float(na.mean() / (sd / np.sqrt(len(na)))) if sd > 1e-12 else 0.0
    return {
        "n": int(len(na)),
        "gross_atr": round(float(ga.mean()), 4),
        "net_atr": round(float(na.mean()), 4),
        "hit_gross_pct": round(float((ga > 0).mean() * 100.0), 2),
        "t_net": round(t_net, 2),
    }


def eval_st_trail(sig_entry: np.ndarray, mask: np.ndarray, st_dir: np.ndarray,
                  c: np.ndarray, atr: np.ndarray, sp_price: np.ndarray, max_bars: int = 96) -> dict:
    """Enter on sig_entry != 0 inside mask; exit when st_dir flips against trade (or max_bars)."""
    n = len(c)
    idx = np.where(mask & (sig_entry != 0) & (np.arange(n) < n - max_bars))[0]
    if len(idx) < 10:
        return {"n": len(idx), "mean_atr": 0.0, "pf": 0.0, "win_pct": 0.0, "t_stat": 0.0}
    rets = []
    next_free = -1
    for i in idx:
        if i < next_free:
            continue
        d = int(sig_entry[i])
        exit_j = i + max_bars
        for j in range(i + 1, min(n, i + max_bars + 1)):
            if st_dir[j] == -d:
                exit_j = j
                break
        a = max(atr[i], 1e-12)
        if d > 0:
            pnl_atr = (c[exit_j] - (c[i] + sp_price[i])) / a
        else:
            pnl_atr = (c[i] - (c[exit_j] + sp_price[exit_j])) / a
        rets.append(pnl_atr)
        next_free = exit_j + 1
    arr = np.array(rets)
    if len(arr) < 10:
        return {"n": len(arr), "mean_atr": 0.0, "pf": 0.0, "win_pct": 0.0, "t_stat": 0.0}
    gp = float(arr[arr > 0].sum())
    gl = float(-arr[arr < 0].sum())
    pf = gp / gl if gl > 1e-9 else 0.0
    sd = float(arr.std(ddof=1))
    return {
        "n": int(len(arr)),
        "mean_atr": round(float(arr.mean()), 4),
        "pf": round(float(pf), 3),
        "win_pct": round(float((arr > 0).mean() * 100.0), 2),
        "t_stat": round(float(arr.mean() / (sd / np.sqrt(len(arr)))) if sd > 1e-12 else 0.0, 2),
    }


def analyze(sym: str, path: Path, point: float, tf_min: int, is_24_7: bool) -> dict:
    df = load_and_agg(path, tf_min)
    t = df["time"]
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    v = df["tick_vol"].to_numpy(np.float64)
    sp_price = df["spread"].to_numpy(np.float64) * point
    n = len(c)

    atr = wilder_atr(h, l, c, 14)
    sp_atr = sp_price / np.maximum(atr, point)
    st_mult = 4.5 if tf_min <= 5 else 3.5
    h_cut = 0.90 if tf_min <= 5 else 0.92
    st_dir, st_flip = supertrend(h, l, c, atr, st_mult, 14)
    norm_var = rolling_norm_var(c, atr, 25, point)

    hawkes_win = max(16, int(240 // tf_min))
    hawkes_i = hawkes_seasonal(t, c, hawkes_win, 2.0)
    calm = hawkes_i < (12.0 * hawkes_win / 48.0)

    pat = ordinal_triplets(c)
    step_amp = np.zeros(n, dtype=np.float64)
    step_amp[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    v_rel = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = step_amp * v_rel + 1e-6

    d25 = weighted_renyi_decomposition(pat, w_flow, 25)
    d50 = weighted_renyi_decomposition(pat, w_flow, 50)

    ema24 = ema_1d(c, 24)
    z_ema24 = (c - ema24) / np.maximum(atr, point)
    clv = ((c - l) - (h - c)) / np.maximum(h - l, point)

    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 7) & (hours < 17))
    base_ok = (np.arange(n) >= 300) & sess_ok & (atr > point) & (sp_atr <= 0.30)
    years = t.dt.year.to_numpy(np.int32)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    # 1. Pure forward drift of Flow-Weighted Signed Renyi (+CONT) inside Low-Entropy + Calm
    gate_ineff = (d25["h05"] <= h_cut) & (norm_var >= 0.47) & calm
    sig_sr_cont = np.where(gate_ineff & (np.abs(d25["sr05"]) >= 0.12), np.sign(d25["sr05"]), 0).astype(np.int8)
    sig_st_base = np.where(gate_ineff & (st_flip != 0), st_flip, 0).astype(np.int8)

    # Pullback inside Low-Entropy Trend: SR05_50 strong, current bar pulls back against SR05_50 or turns back
    slow_sr = d50["sr05"]
    sig_sr50_pull = np.where(
        calm & (d50["h05"] <= min(0.95, h_cut + 0.03)) & (np.abs(slow_sr) >= 0.12)
        & (slow_sr * z_ema24 <= 0.6) & (slow_sr * z_ema24 >= -1.2)
        & (slow_sr * clv >= 0.25),
        np.sign(slow_sr),
        0,
    ).astype(np.int8)

    # High-Entropy Stretch Fade
    rej_dn = (z_ema24 >= 1.8) & ((pat == 4) | (pat == 1)) & (clv <= -0.25)
    rej_up = (z_ema24 <= -1.8) & ((pat == 2) | (pat == 3)) & (clv >= 0.25)
    sig_fade = np.where(
        (d25["h05"] >= 0.91) & rej_up, 1,
        np.where((d25["h05"] >= 0.91) & rej_dn, -1, 0),
    ).astype(np.int8)

    drifts = {}
    for h_step in (4, 12, 24):
        drifts[f"SR05_CONT_h{h_step}"] = {
            "train": non_overlap_drift(sig_sr_cont, tr_m, c, atr, sp_price, h_step),
            "test": non_overlap_drift(sig_sr_cont, te_m, c, atr, sp_price, h_step),
        }
        drifts[f"SR50_Pullback_h{h_step}"] = {
            "train": non_overlap_drift(sig_sr50_pull, tr_m, c, atr, sp_price, h_step),
            "test": non_overlap_drift(sig_sr50_pull, te_m, c, atr, sp_price, h_step),
        }
        drifts[f"HighH_StretchFade_h{h_step}"] = {
            "train": non_overlap_drift(sig_fade, tr_m, c, atr, sp_price, h_step),
            "test": non_overlap_drift(sig_fade, te_m, c, atr, sp_price, h_step),
        }

    # 2. Wider Trend Barriers (SL=2.0 ATR, TP=4.0 ATR, max_hold=48) & Mean-Rev Barriers (SL=1.2, TP=2.0, max=24)
    bar_wide = simulate_barriers_bidask(h, l, c, atr, sp_price, 4.0, 2.0, 48)
    bar_mr = simulate_barriers_bidask(h, l, c, atr, sp_price, 2.0, 1.2, 24)

    geoms = {
        "ST_Flip_Baseline_Wide4x2": {
            "train": eval_non_overlapping(sig_st_base, tr_m, bar_wide),
            "test": eval_non_overlapping(sig_st_base, te_m, bar_wide),
        },
        "SR05_CONT_Wide4x2": {
            "train": eval_non_overlapping(sig_sr_cont, tr_m, bar_wide),
            "test": eval_non_overlapping(sig_sr_cont, te_m, bar_wide),
        },
        "SR05_CONT_ST_TrailExit": {
            "train": eval_st_trail(sig_sr_cont, tr_m, st_dir, c, atr, sp_price, 96),
            "test": eval_st_trail(sig_sr_cont, te_m, st_dir, c, atr, sp_price, 96),
        },
        "SR50_Pullback_Wide4x2": {
            "train": eval_non_overlapping(sig_sr50_pull, tr_m, bar_wide),
            "test": eval_non_overlapping(sig_sr50_pull, te_m, bar_wide),
        },
        "HighH_StretchFade_MR2x1.2": {
            "train": eval_non_overlapping(sig_fade, tr_m, bar_mr),
            "test": eval_non_overlapping(sig_fade, te_m, bar_mr),
        },
    }

    return {"drifts": drifts, "geoms": geoms}


def main() -> None:
    datasets = [
        ("EURUSD", DATA_DIR / "eurm1.csv", 1e-5, False),
        ("XAUUSD", DATA_DIR / "xaum1.csv", 1e-3, False),
        ("BTCUSD", DATA_DIR / "btcm1.csv", 1e-2, True),
    ]
    res = {}
    for sym, path, pt, is247 in datasets:
        for tf in (5, 15):
            k = f"{sym}_M{tf}"
            print(f"\n================ {k} ================")
            r = analyze(sym, path, pt, tf, is247)
            res[k] = r
            print("  --- Pure Forward Drift (ATR units, net of spread) ---")
            for dk, dv in r["drifts"].items():
                tr, te = dv["train"], dv["test"]
                print(f"    {dk:26s} | TR gross={tr['gross_atr']:+.3f} net={tr['net_atr']:+.3f} (t={tr['t_net']:+.2f}, n={tr['n']:4d}) "
                      f"-> OOS26 gross={te['gross_atr']:+.3f} net={te['net_atr']:+.3f} (hit={te['hit_gross_pct']:4.1f}%, t={te['t_net']:+.2f}, n={te['n']:4d})")
            print("  --- Barrier / Trail Geometries ---")
            for gk, gv in r["geoms"].items():
                tr, te = gv["train"], gv["test"]
                unit = "mean_r" if "mean_r" in te else "mean_atr"
                print(f"    {gk:26s} | TR {unit}={tr[unit]:+.3f} (PF {tr['pf']:.2f}, n={tr['n']:4d}) "
                      f"-> OOS26 {unit}={te[unit]:+.3f} (PF {te['pf']:.2f}, WR {te['win_pct']:4.1f}%, t={te['t_stat']:+.2f}, n={te['n']:4d})")

    OUT_FILE.write_text(json.dumps(res, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nSaved -> {OUT_FILE}")


if __name__ == "__main__":
    main()
