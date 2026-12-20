#!/usr/bin/env python3
"""JOINT Test: Renyi Entropy Signal (H_0.5 <= 0.92, |D_0.5| >= 0.14) x REAL Binance Order Flow!

Directly answers the user's exact critique:
  Do NOT test delta independently across noisy random-walk bars —
  FIRST gate on Renyi non-equilibrium (H_0.5 <= 0.92, |D_0.5| >= 0.14),
  THEN check whether REAL Binance volume, Futures delta, Spot delta,
  whale trade size, and thermodynamic dS improve OOS 2026!

Runs on:
  1. BTCUSDT H1 (2023-2026, Futures + Spot, 34,783 bars)
  2. BTCUSDT M15 (2025-2026, Futures, 68,956 bars)
Evaluates BOTH:
  - 1:1 symmetric barrier (+/-2.5*sigma) WR% & forward E[r / sigma_H]
  - Asymmetric SuperTrend 3.5 ride (honest PF, E[R], sumR, non-overlapping)
"""
from __future__ import annotations

import json
import math
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.stats import ttest_1samp

from run_signed_renyi_multi import ema_1d, wilder_atr, ordinal_triplets, weighted_renyi_decomposition
from test_pure_math_edge import bipower_sigma, first_passage_symmetric
from test_supertrend_grid_h1 import compute_st, sim_with_streak

DATA_DIR = Path(__file__).resolve().parent / "data"
OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "binance_entropy_x_delta.json"


def fresh(arr: np.ndarray) -> np.ndarray:
    out = np.zeros_like(arr)
    prev = 0
    for i in range(len(arr)):
        if arr[i] != 0 and arr[i] != prev:
            out[i] = arr[i]
        prev = arr[i]
    return out


def run_dataset(label: str, fut_fn: str, spot_fn: str | None, horizon: int, max_hold: int) -> dict:
    df = pd.read_csv(DATA_DIR / fut_fn, parse_dates=["time"]).sort_values("time").reset_index(drop=True)
    if spot_fn is not None:
        ds = pd.read_csv(DATA_DIR / spot_fn, parse_dates=["time"]).sort_values("time").reset_index(drop=True)
        df = df.merge(ds[["time", "volume", "delta", "delta_ratio"]], on="time", how="inner", suffixes=("", "_spot"))
    t = df["time"]
    o = df["open"].to_numpy(np.float64)
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    vol = np.maximum(df["volume"].to_numpy(np.float64), 1e-9)
    dr_f = df["delta_ratio"].to_numpy(np.float64)
    ats = np.maximum(df["avg_trade_sz"].to_numpy(np.float64), 1e-12)
    n = len(c)

    atr = wilder_atr(h, l, c, 14)
    st_dir, st_val = compute_st(h, l, c, atr, 3.5)
    log_c = np.log(np.maximum(c, 1e-12))
    log_r = np.zeros(n); log_r[1:] = np.diff(log_c)
    sigma = np.maximum(bipower_sigma(log_r, 24), 1e-9)

    # REAL-VOLUME Weighted Renyi Entropy H_0.5 & Signed Vector D_0.5 (TRUE Binance BTC volume!)
    pat = ordinal_triplets(c)
    sa = np.zeros(n)
    sa[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], 1e-9)
    v_rel = np.clip(vol / np.maximum(ema_1d(vol, 50), 1e-9), 0.2, 5.0)
    w_real = sa * v_rel + 1e-6
    d25 = weighted_renyi_decomposition(pat, w_real, 25)
    h05 = d25["h05"]
    d05 = d25["sr05"]

    # Real order-flow confirmations (causal rolling means & z-scores)
    dr_f6 = pd.Series(dr_f).rolling(6, min_periods=6).mean().fillna(0.0).to_numpy(np.float64)
    dr_f12 = pd.Series(dr_f).rolling(12, min_periods=12).mean().fillna(0.0).to_numpy(np.float64)
    if "delta_ratio_spot" in df.columns:
        dr_s6 = pd.Series(df["delta_ratio_spot"].to_numpy(np.float64)).rolling(6, min_periods=6).mean().fillna(0.0).to_numpy(np.float64)
    else:
        dr_s6 = None

    ats_ema = np.maximum(ema_1d(ats, 100), 1e-12)
    whale_hi = (ats / ats_ema) >= 1.25
    vol_surge = v_rel >= 1.25

    # Real thermodynamic heating dS > 0 (6h)
    bv6 = np.maximum(bipower_sigma(log_r, 6), 1e-9)
    V6 = np.maximum(pd.Series(vol).rolling(6, min_periods=6).mean().to_numpy(np.float64), 1e-9)
    dlnT = np.zeros(n); dlnV = np.zeros(n)
    dlnT[6:] = np.log(bv6[6:] ** 2) - np.log(bv6[:-6] ** 2)
    dlnV[6:] = np.log(V6[6:]) - np.log(V6[:-6])
    thermo_heat = (dlnT > 0) & (dlnV > 0)
    thermo_cool = (dlnT < 0) & (dlnV < 0)

    # Outcomes
    sp_est = c * 0.0006  # realistic Binance perp taker fee+spread ~0.06% round-trip
    fwd_z = np.zeros(n)
    fwd_z[:-horizon] = (log_c[horizon:] - log_c[:-horizon]) / np.maximum(sigma[:-horizon] * math.sqrt(horizon), 1e-9)
    y_up, _, _, _, _ = first_passage_symmetric(h, l, c, sigma, sp_est, k_sigma=2.5, horizon=horizon)

    years = t.dt.year.to_numpy(np.int32)
    valid = (np.arange(n) >= 120) & (np.arange(n) < n - horizon - 2) & (atr > 1e-9)
    tr = valid & (years <= 2025)
    te = valid & (years == 2026)

    # BASE ENTROPY SIGNAL: non-equilibrium H_0.5 <= 0.92 & |D_0.5| >= 0.14
    base_dir = np.where((h05 <= 0.92) & (np.abs(d05) >= 0.14), np.where(d05 > 0, 1, -1), 0).astype(np.int8)

    combos = [
        ("0. Entropy ONLY (base)", base_dir),
        ("1. + REAL Fut Delta6 AGREES", np.where(base_dir * dr_f6 > 0, base_dir, 0).astype(np.int8)),
        ("2. + REAL Fut Delta6 OPPOSES", np.where(base_dir * dr_f6 < 0, base_dir, 0).astype(np.int8)),
        ("3. + REAL Fut Delta12 AGREES", np.where(base_dir * dr_f12 > 0, base_dir, 0).astype(np.int8)),
        ("4. + REAL Fut Delta12 > 0.03", np.where(base_dir * dr_f12 >= 0.03, base_dir, 0).astype(np.int8)),
        ("5. + REAL Volume Surge (>=1.25x)", np.where((base_dir != 0) & vol_surge, base_dir, 0).astype(np.int8)),
        ("6. + REAL Low Volume (<1.0x)", np.where((base_dir != 0) & (v_rel < 1.0), base_dir, 0).astype(np.int8)),
        ("7. + REAL Whale Size (>=1.25x)", np.where((base_dir != 0) & whale_hi, base_dir, 0).astype(np.int8)),
        ("8. + REAL Thermo HEAT (dT,dV>0)", np.where((base_dir != 0) & thermo_heat, base_dir, 0).astype(np.int8)),
        ("9. + REAL Thermo COOL (dT,dV<0)", np.where((base_dir != 0) & thermo_cool, base_dir, 0).astype(np.int8)),
    ]
    if dr_s6 is not None:
        combos.append(("10. + REAL SPOT Delta6 AGREES", np.where(base_dir * dr_s6 > 0, base_dir, 0).astype(np.int8)))
        combos.append(("11. + REAL SPOT Delta6 OPPOSES", np.where(base_dir * dr_s6 < 0, base_dir, 0).astype(np.int8)))

    print(f"\n==================== {label} (n_TR={int(tr.sum())}, n_OOS={int(te.sum())}, H={horizon}) ====================")
    print("  [A] Fresh Entropy Signal x REAL Binance Order Flow (SuperTrend 3.5 ride + 1:1 barrier WR):")
    out = {}
    for name, raw_sig in combos:
        sig_f = fresh(raw_sig)
        # ST 3.5 ride (exact honest bid/ask sim)
        r_tr = sim_with_streak(sig_f, tr, o, h, l, c, atr, sp_est, st_dir, st_val, max_hold)
        r_te = sim_with_streak(sig_f, te, o, h, l, c, atr, sp_est, st_dir, st_val, max_hold)
        # 1:1 symmetric barrier WR on OOS signal bars
        my = te & (raw_sig != 0) & (y_up >= 0)
        wr11 = float(np.mean(((raw_sig[my] > 0) & (y_up[my] == 1)) | ((raw_sig[my] < 0) & (y_up[my] == 0))) * 100.0) if my.any() else 50.0
        print(f"    {name:<33} | 1:1WR={wr11:4.1f}% | "
              f"TR PF={r_tr['pf']:.2f} ({r_tr['er']:+.3f}R, n={r_tr['n']:3d}) -> "
              f"OOS PF={r_te['pf']:.2f} ({r_te['er']:+.3f}R, sum={r_te['sum_r']:+5.1f}R, WR={r_te['wr']:4.1f}%, n={r_te['n']:3d})")
        out[name] = {"oos_wr11": round(wr11, 1), "tr": r_tr, "oos": r_te}
    return out


def main():
    out = {
        "BTCUSDT_H1": run_dataset("BTCUSDT H1 (Futures+Spot)", "binance_btc_fut_1h.csv", "binance_btc_spot_1h.csv", horizon=24, max_hold=72),
        "BTCUSDT_M15": run_dataset("BTCUSDT M15 (Futures)", "binance_btc_fut_15m.csv", None, horizon=24, max_hold=72),
    }
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
