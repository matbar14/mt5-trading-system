#!/usr/bin/env python3
"""Blind OOS 2026 Test of REAL Binance Order-Flow Data (Futures + Spot BTCUSDT).

Uses TRUE global volume, REAL aggressor buy/sell delta (taker_buy_vol - taker_sell_vol),
REAL trade count, REAL average trade size (whale proxy), and Spot vs Futures divergence!
ZERO broker tick-volume proxies. ZERO technical indicators.
"""
from __future__ import annotations

import json
import math
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.stats import ttest_1samp
from scipy.optimize import minimize

from test_pure_math_edge import bipower_sigma, first_passage_symmetric

DATA_DIR = Path(__file__).resolve().parent / "data"
OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "binance_real_orderflow.json"


def fit_logreg(X: np.ndarray, y: np.ndarray, lam: float = 100.0):
    n, d = X.shape
    def lg(params):
        w, b = params[:d], params[d]
        z = np.clip(X @ w + b, -25.0, 25.0)
        p = 1.0 / (1.0 + np.exp(-z))
        loss = -np.mean(y * np.log(p + 1e-12) + (1.0 - y) * np.log(1.0 - p + 1e-12)) + 0.5 * (lam / n) * np.dot(w, w)
        diff = (p - y) / n
        return loss, np.append(X.T @ diff + (lam / n) * w, np.sum(diff))
    res = minimize(lg, np.zeros(d + 1), jac=True, method="L-BFGS-B")
    return res.x[:d], float(res.x[d])


def eval_signal(name: str, sig: np.ndarray, tr: np.ndarray, te: np.ndarray,
                fwd_z: np.ndarray, y_up: np.ndarray, horizon: int = 24) -> dict:
    """Evaluate a directional signal (+1 / -1 / 0) with non-overlapping t-stats and 1:1 barrier WR."""
    def stats(m):
        mm = m & (sig != 0)
        vals = (fwd_z * sig)[mm][::horizon]
        my = mm & (y_up >= 0)
        wr = float(np.mean(((sig[my] > 0) & (y_up[my] == 1)) | ((sig[my] < 0) & (y_up[my] == 0))) * 100.0) if my.any() else 50.0
        if len(vals) < 10:
            return {"n": len(vals), "mu": 0.0, "t": 0.0, "p": 1.0, "wr": round(wr, 1)}
        t_s, p_v = ttest_1samp(vals, 0.0)
        return {"n": int(len(vals)), "mu": round(float(vals.mean()), 4), "t": round(float(t_s), 2), "p": round(float(p_v), 4), "wr": round(wr, 1)}
    st_tr = stats(tr)
    st_te = stats(te)
    flag = "  <-- REAL!" if (st_tr["mu"] * st_te["mu"] > 0 and abs(st_tr["t"]) >= 1.8 and abs(st_te["t"]) >= 1.8) else ""
    print(f"  {name:<36} | TR mu={st_tr['mu']:+.3f}σ (t={st_tr['t']:+.2f}, WR={st_tr['wr']:4.1f}%, n={st_tr['n']:3d}) -> "
          f"OOS mu={st_te['mu']:+.3f}σ (t={st_te['t']:+.2f}, p={st_te['p']:.3f}, WR={st_te['wr']:4.1f}%, n={st_te['n']:3d}){flag}")
    return {"tr": st_tr, "oos": st_te}


def run_h1_full():
    df_f = pd.read_csv(DATA_DIR / "binance_btc_fut_1h.csv", parse_dates=["time"])
    df_s = pd.read_csv(DATA_DIR / "binance_btc_spot_1h.csv", parse_dates=["time"])
    df = df_f.merge(df_s[["time", "close", "volume", "delta", "delta_ratio", "avg_trade_sz"]],
                    on="time", how="inner", suffixes=("", "_spot")).sort_values("time").reset_index(drop=True)

    t = df["time"]
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    c_spot = df["close_spot"].to_numpy(np.float64)
    vol = np.maximum(df["volume"].to_numpy(np.float64), 1e-9)
    vol_s = np.maximum(df["volume_spot"].to_numpy(np.float64), 1e-9)
    dr_f = df["delta_ratio"].to_numpy(np.float64)
    dr_s = df["delta_ratio_spot"].to_numpy(np.float64)
    delta_f = df["delta"].to_numpy(np.float64)
    delta_s = df["delta_spot"].to_numpy(np.float64)
    ats_f = np.maximum(df["avg_trade_sz"].to_numpy(np.float64), 1e-12)
    n = len(c)

    # Pure log-returns & bipower volatility
    log_c = np.log(np.maximum(c, 1e-12))
    log_r = np.zeros(n); log_r[1:] = np.diff(log_c)
    sigma = np.maximum(bipower_sigma(log_r, 24), 1e-9)
    horizon = 24
    fwd_z = np.zeros(n)
    fwd_z[:-horizon] = (log_c[horizon:] - log_c[:-horizon]) / np.maximum(sigma[:-horizon] * math.sqrt(horizon), 1e-9)
    # Approximate Binance perp round-trip fee+spread (~0.06% = $28 on $46k)
    sp_est = c * 0.0006
    y_up, _, _, _, _ = first_passage_symmetric(h, l, c, sigma, sp_est, k_sigma=2.5, horizon=horizon)

    years = t.dt.year.to_numpy(np.int32)
    valid = (np.arange(n) >= 120) & (np.arange(n) < n - horizon - 2)
    tr = valid & (years <= 2025)
    te = valid & (years == 2026)

    # Smoothed REAL delta ratios
    def rmean(x, w):
        return pd.Series(x).rolling(w, min_periods=w).mean().fillna(0.0).to_numpy(np.float64)

    def zscore(x, w=168):
        s = pd.Series(x)
        m = s.rolling(w, min_periods=48).mean().to_numpy(np.float64)
        sd = np.maximum(s.rolling(w, min_periods=48).std(ddof=0).to_numpy(np.float64), 1e-9)
        return np.nan_to_num(np.clip((x - m) / sd, -4.0, 4.0), nan=0.0)

    dr_f4, dr_f12, dr_f24 = rmean(dr_f, 4), rmean(dr_f, 12), rmean(dr_f, 24)
    dr_s4, dr_s12, dr_s24 = rmean(dr_s, 4), rmean(dr_s, 12), rmean(dr_s, 24)
    z_dr_f12 = zscore(dr_f12, 168)
    z_dr_s12 = zscore(dr_s12, 168)
    z_basis = zscore((c - c_spot) / c_spot, 168)        # perp premium vs spot!
    z_sf_div = z_dr_s12 - z_dr_f12                      # Spot buying MORE than Futures (healthy accumulation!)
    z_ats = zscore(np.log(ats_f), 168)                  # Whale trade size z-score

    # REAL CVD Divergence (24h window)
    cvd_f = np.cumsum(delta_f)
    cvd_s = np.cumsum(delta_s)
    hi24 = pd.Series(h).shift(1).rolling(24).max().to_numpy(np.float64)
    lo24 = pd.Series(l).shift(1).rolling(24).min().to_numpy(np.float64)
    chi_f = pd.Series(cvd_f).shift(1).rolling(24).max().to_numpy(np.float64)
    clo_f = pd.Series(cvd_f).shift(1).rolling(24).min().to_numpy(np.float64)
    chi_s = pd.Series(cvd_s).shift(1).rolling(24).max().to_numpy(np.float64)
    clo_s = pd.Series(cvd_s).shift(1).rolling(24).min().to_numpy(np.float64)

    div_fut = np.where((h > hi24) & (cvd_f < chi_f), -1, np.where((l < lo24) & (cvd_f > clo_f), 1, 0)).astype(np.int8)
    div_spot = np.where((h > hi24) & (cvd_s < chi_s), -1, np.where((l < lo24) & (cvd_s > clo_s), 1, 0)).astype(np.int8)

    # Real Thermodynamic T-S / P-V on TRUE Binance global volume
    bv6 = np.maximum(bipower_sigma(log_r, 6), 1e-9)
    V6 = np.maximum(rmean(vol, 6), 1e-9)
    dlnT = np.zeros(n); dlnV = np.zeros(n)
    lnT = np.log(bv6 * bv6); lnV = np.log(V6)
    dlnT[6:] = lnT[6:] - lnT[:-6]; dlnV[6:] = lnV[6:] - lnV[:-6]
    dS = dlnT + dlnV
    r2 = log_r * log_r
    fwd_rv = np.zeros(n)
    for i in range(n - horizon - 1):
        fwd_rv[i] = math.sqrt(max(float(np.mean(r2[i + 1: i + 1 + horizon])), 1e-16))

    print(f"\n==================== BINANCE REAL ORDER-FLOW BTCUSDT H1 (n_TR={int(tr.sum())}, n_OOS={int(te.sum())}) ====================")
    print(f"  REAL Vol thermo link corr(dS_real, log fwd_RV24): TR={np.corrcoef(dS[tr], np.log(fwd_rv[tr]))[0,1]:+.3f} -> OOS={np.corrcoef(dS[te], np.log(fwd_rv[te]))[0,1]:+.3f}")

    res = {}
    res["Fut_Delta12_CONT"] = eval_signal("Futures Delta12 > 1.2 (follow)", np.where(z_dr_f12 > 1.2, 1, np.where(z_dr_f12 < -1.2, -1, 0)).astype(np.int8), tr, te, fwd_z, y_up, horizon)
    res["Fut_Delta12_FADE"] = eval_signal("Futures Delta12 > 1.5 (fade trap)", np.where(z_dr_f12 > 1.5, -1, np.where(z_dr_f12 < -1.5, 1, 0)).astype(np.int8), tr, te, fwd_z, y_up, horizon)
    res["Spot_Delta12_CONT"] = eval_signal("SPOT Delta12 > 1.2 (follow)", np.where(z_dr_s12 > 1.2, 1, np.where(z_dr_s12 < -1.2, -1, 0)).astype(np.int8), tr, te, fwd_z, y_up, horizon)
    res["Spot_Delta12_FADE"] = eval_signal("SPOT Delta12 > 1.5 (fade)", np.where(z_dr_s12 > 1.5, -1, np.where(z_dr_s12 < -1.5, 1, 0)).astype(np.int8), tr, te, fwd_z, y_up, horizon)
    res["Spot_vs_Fut_Div"] = eval_signal("Spot-minus-Fut Delta > 1.2", np.where(z_sf_div > 1.2, 1, np.where(z_sf_div < -1.2, -1, 0)).astype(np.int8), tr, te, fwd_z, y_up, horizon)
    res["Perp_Basis_Fade"] = eval_signal("Perp Premium Basis > 1.5 (fade)", np.where(z_basis > 1.5, -1, np.where(z_basis < -1.5, 1, 0)).astype(np.int8), tr, te, fwd_z, y_up, horizon)
    res["Real_CVD_Div_Fut"] = eval_signal("REAL Futures CVD Divergence 24h", div_fut, tr, te, fwd_z, y_up, horizon)
    res["Real_CVD_Div_Spot"] = eval_signal("REAL SPOT CVD Divergence 24h", div_spot, tr, te, fwd_z, y_up, horizon)
    res["Whale_Delta"] = eval_signal("Whale(ATS>1.0) * FutDelta", np.where((z_ats > 1.0) & (z_dr_f12 > 0.8), 1, np.where((z_ats > 1.0) & (z_dr_f12 < -0.8), -1, 0)).astype(np.int8), tr, te, fwd_z, y_up, horizon)

    # Combined L2 logistic regression using ONLY REAL ORDER-FLOW features (no indicators!)
    X_raw = np.column_stack([dr_f4, dr_f12, dr_f24, dr_s4, dr_s12, dr_s24, z_basis, z_sf_div, z_ats, dS])
    tr_l = tr & (y_up >= 0)
    te_l = te & (y_up >= 0)
    mu = X_raw[tr_l].mean(axis=0); sd = np.maximum(X_raw[tr_l].std(axis=0), 1e-9)
    X = np.clip((X_raw - mu) / sd, -4.0, 4.0)
    w, b = fit_logreg(X[tr_l], y_up[tr_l].astype(np.float64), lam=200.0)
    p_up = 1.0 / (1.0 + np.exp(-np.clip(X @ w + b, -20.0, 20.0)))
    bs_m = float(np.mean((p_up[te_l] - y_up[te_l]) ** 2))
    bss = (1.0 - bs_m / 0.25) * 100.0
    print(f"\n  [REAL Order-Flow LogReg 1:1 barrier] OOS Brier={bs_m:.5f} (BSS={bss:+.2f}%)")
    fnames = ["drF4", "drF12", "drF24", "drS4", "drS12", "drS24", "basis", "SF_div", "whaleATS", "dS_real"]
    top = sorted(zip(fnames, w), key=lambda kv: abs(kv[1]), reverse=True)[:5]
    print("  Top REAL order-flow weights:", ", ".join(f"{k}={v:+.3f}" for k, v in top))
    return {"bss_pct": round(bss, 2), "signals": res}


def main():
    out = {"BTCUSDT_H1": run_h1_full()}
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
