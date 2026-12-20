#!/usr/bin/env python3
"""Thermodynamic T-S & P-V Adiabatic Test on EURUSD, XAUUSD, BTCUSD (H1).

Maps market observables directly to ideal-gas thermodynamics:
  - T_t = realized kinetic energy = BV_6h^2  (temperature = variance!)
  - V_t = tick volume (smoothed 6h)          (volume / activity)
  - P_t = price range / V_t (Kyle-like inverse liquidity / pressure)
  - Delta S = ln(T_t / T_{t-k}) + ln(V_t / V_{t-k})   (ideal-gas entropy change, c_V = R = 1)
  - Adiabatic heat Q = ln(P_t / P_{t-k}) + gamma * ln(V_t / V_{t-k})
    where gamma is fitted strictly on Train <= 2025 as -slope(d ln P ~ d ln V).

Tests BOTH on Blind OOS 2026:
  1. Does Delta S / Q predict DIRECTION (sign(r_{t->t+24})) when paired with price move sign?
     AND on 1:1 symmetric barrier (+/-2.5*sigma, H=24) net of spread?
  2. Does Delta S / Q predict FUTURE 24h VOLATILITY & TAIL BREAKOUT (>= 1.5*sigma_24h)
     EVEN ON TOP of HAR-RV?
"""
from __future__ import annotations

import json
import math
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.stats import ttest_1samp

from run_signed_renyi_multi import DATA_DIR, load_and_agg
from test_pure_math_edge import bipower_sigma, first_passage_symmetric

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "thermo_ts_pv_h1.json"


def run_one(sym: str, fn: str, pt: float, k: int = 6, horizon: int = 24) -> dict:
    df = load_and_agg(DATA_DIR / fn, 60)
    t = df["time"]
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    vol = np.maximum(df["tick_vol"].to_numpy(np.float64), 1.0)
    sp = df["spread"].to_numpy(np.float64) * pt
    n = len(c)

    log_c = np.log(np.maximum(c, 1e-12))
    log_r = np.zeros(n)
    log_r[1:] = np.diff(log_c)
    rng_log = np.maximum(np.log(np.maximum(h, 1e-12) / np.maximum(l, 1e-12)), 1e-9)

    # Thermodynamic state variables (6h smoothed to avoid single-bar tick noise)
    bv6 = np.maximum(bipower_sigma(log_r, 6), 1e-9)
    bv24 = np.maximum(bipower_sigma(log_r, 24), 1e-9)
    T = bv6 * bv6                                                          # Temperature = variance (kinetic energy)
    V = np.maximum(pd.Series(vol).rolling(6, min_periods=6).mean().to_numpy(np.float64), 1.0)  # Volume
    rng6 = np.maximum(pd.Series(rng_log).rolling(6, min_periods=6).mean().to_numpy(np.float64), 1e-9)
    P = rng6 / V                                                           # Pressure = range per unit volume

    lnT = np.log(T)
    lnV = np.log(V)
    lnP = np.log(P)

    dlnT = np.zeros(n); dlnV = np.zeros(n); dlnP = np.zeros(n); dlnC = np.zeros(n)
    dlnT[k:] = lnT[k:] - lnT[:-k]
    dlnV[k:] = lnV[k:] - lnV[:-k]
    dlnP[k:] = lnP[k:] - lnP[:-k]
    dlnC[k:] = log_c[k:] - log_c[:-k]

    years = t.dt.year.to_numpy(np.int32)
    valid = (np.arange(n) >= 100) & (np.arange(n) < n - horizon - 2)
    tr = valid & (years <= 2025)
    te = valid & (years == 2026)

    # Estimate adiabatic index gamma strictly on Train: ln(P) + gamma * ln(V) = const
    # -> dlnP = -gamma * dlnV + e  =>  gamma = -Cov(dlnP, dlnV) / Var(dlnV)
    gamma = -float(np.cov(dlnP[tr], dlnV[tr])[0, 1] / max(np.var(dlnV[tr]), 1e-12))

    # Ideal-gas Delta S (c_V = R = 1) and Heat Q relative to adiabat
    dS = dlnT + dlnV
    Q = dlnP + gamma * dlnV

    # Normalize Q and dS by Train std so thresholds are dimensionless
    dS_z = (dS - dS[tr].mean()) / max(dS[tr].std(), 1e-9)
    Q_z = (Q - Q[tr].mean()) / max(Q[tr].std(), 1e-9)

    # Pure expansion/compression flags (user's exact rule!)
    both_up = (dlnT > 0) & (dlnV > 0)   # "точно +"
    both_dn = (dlnT < 0) & (dlnV < 0)   # "точно -"

    # Targets
    fwd_z = np.zeros(n)
    fwd_z[:-horizon] = (log_c[horizon:] - log_c[:-horizon]) / np.maximum(bv24[:-horizon] * math.sqrt(horizon), 1e-9)
    y_up, _, _, _, _ = first_passage_symmetric(h, l, c, bv24, sp, k_sigma=2.5, horizon=horizon)

    # Future 24h tail move magnitude |fwd|
    fwd_abs = np.abs(fwd_z)
    r2 = log_r * log_r
    fwd_rv = np.zeros(n)
    for i in range(n - horizon - 1):
        fwd_rv[i] = math.sqrt(max(float(np.mean(r2[i + 1: i + 1 + horizon])), 1e-16))
    corr_dS_rv_tr = float(np.corrcoef(dS_z[tr], np.log(fwd_rv[tr]))[0, 1])
    corr_dS_rv_te = float(np.corrcoef(dS_z[te], np.log(fwd_rv[te]))[0, 1])
    corr_Q_rv_tr = float(np.corrcoef(Q_z[tr], np.log(fwd_rv[tr]))[0, 1])
    corr_Q_rv_te = float(np.corrcoef(Q_z[te], np.log(fwd_rv[te]))[0, 1])

    print(f"\n==================== {sym}_H1 THERMO T-S / P-V (k={k}h, H={horizon}h, gamma={gamma:.3f}) ====================")
    print(f"  [Volatility link] corr(dS, log fwd_RV24): TR={corr_dS_rv_tr:+.3f} -> OOS={corr_dS_rv_te:+.3f} | "
          f"corr(Q, log fwd_RV24): TR={corr_Q_rv_tr:+.3f} -> OOS={corr_Q_rv_te:+.3f}")

    # Test 1: Pure dS sign ("точно +" = heating, "точно -" = cooling) -> next 24h MAGNITUDE & DIRECTION
    print("  [1] Exact T-V regime (amplitude & sign):")
    for lbl, cond in [("BOTH UP (dT>0,dV>0) => +", both_up), ("BOTH DN (dT<0,dV<0) => -", both_dn)]:
        mt, me = tr & cond, te & cond
        mt_y, me_y = mt & (y_up >= 0), me & (y_up >= 0)
        print(f"    {lbl:<26} | OOS |fwd|={fwd_abs[me].mean():.3f}σ (base {fwd_abs[te].mean():.3f}σ) | "
              f"dir TR={fwd_z[mt].mean():+.3f}σ -> OOS={fwd_z[me].mean():+.3f}σ | Pup={((y_up[me_y]==1).mean()*100):.1f}% (n={int(me.sum())})")

    # Test 2: Follow move sign * heat sign! (Heat added Q>0 => continuation, Cooling Q<0 => fade?)
    print("  [2] Follow move sign(dlnC) conditioned on Adiabatic Heat Q_z:")
    res_q = {}
    for lbl, cond in [("Q_z > +1.0 (energy IN)", Q_z > 1.0),
                      ("Q_z < -1.0 (energy OUT)", Q_z < -1.0),
                      ("dS_z > +1.0 (heating)", dS_z > 1.0),
                      ("dS_z < -1.0 (cooling)", dS_z < -1.0)]:
        sig = np.sign(dlnC)
        # Non-overlapping every horizon bars for honest t-stat
        tr_vals = (fwd_z * sig)[tr & cond][::horizon]
        te_vals = (fwd_z * sig)[te & cond][::horizon]
        t_tr = float(ttest_1samp(tr_vals, 0.0)[0]) if len(tr_vals) > 10 else 0.0
        t_te = float(ttest_1samp(te_vals, 0.0)[0]) if len(te_vals) > 10 else 0.0
        me_y = te & cond & (y_up >= 0) & (sig != 0)
        hit = float(np.mean(((sig[me_y] > 0) & (y_up[me_y] == 1)) | ((sig[me_y] < 0) & (y_up[me_y] == 0))) * 100.0) if me_y.any() else 50.0
        print(f"    {lbl:<26} | TR={tr_vals.mean():+.3f}σ (t={t_tr:+.2f}) -> OOS={te_vals.mean():+.3f}σ (t={t_te:+.2f}, 1:1WR={hit:4.1f}%, n_ind={len(te_vals):3d})")
        res_q[lbl] = {"tr_mu": round(float(tr_vals.mean()), 4), "tr_t": round(t_tr, 2),
                      "oos_mu": round(float(te_vals.mean()), 4), "oos_t": round(t_te, 2), "oos_wr": round(hit, 1)}

    return {"gamma": round(gamma, 4), "corr_dS_rv_oos": round(corr_dS_rv_te, 3), "corr_Q_rv_oos": round(corr_Q_rv_te, 3), "regimes": res_q}


def main():
    out = {}
    for sym, fn, pt in [("EURUSD", "eurm1.csv", 1e-5), ("XAUUSD", "xaum1.csv", 1e-3), ("BTCUSD", "btcm1.csv", 1e-2)]:
        out[sym] = run_one(sym, fn, pt, k=6, horizon=24)
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
