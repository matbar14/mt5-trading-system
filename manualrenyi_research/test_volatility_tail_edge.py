#!/usr/bin/env python3
"""Option #4: Predicting VOLATILITY & TAIL PROBABILITY (NOT direction!) on EURUSD, XAUUSD, BTCUSD H1.

Strict Train <= 2025 -> Blind OOS 2026, ZERO technical indicators:
  - Corsi (2009) HAR-RV lags: log(RV_6h), log(RV_24h), log(RV_120h)
  - Volatility compression ratio: log(RV_6h / RV_120h)
  - Jump ratio: log(range_24 / BV_24)
  - Ordinal Renyi Entropy H_0.5 (W=25) & Variance Ratio VR(4, 48)
  - Pure clock seasonality: sin/cos(2*pi*hour/24)

Measures on BLIND OOS 2026:
  1. Target A: Continuous future 24h realized volatility log(RV_{t->t+24}) -> OOS R^2
  2. Target B: Tail-breakout event P(max|C_{t+j}-C_t| >= k * sigma_24h) -> Brier Skill Score (BSS),
     ROC-AUC, and real calibration bins (does P>=70% actually break out ~70% of the time?!)
  3. Ablation: Does adding H_0.5 + VR(4) beat plain HAR-RV?
"""
from __future__ import annotations

import json
import math
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.optimize import minimize
from sklearn.metrics import roc_auc_score

from run_signed_renyi_multi import DATA_DIR, load_and_agg, ordinal_triplets, weighted_renyi_decomposition
from test_pure_math_edge import bipower_sigma, variance_ratio

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "volatility_tail_edge.json"


def fit_ridge(X: np.ndarray, y: np.ndarray, lam: float = 10.0):
    d = X.shape[1]
    Xb = np.column_stack([X, np.ones(len(X))])
    reg = np.eye(d + 1) * lam
    reg[-1, -1] = 0.0
    beta = np.linalg.solve(Xb.T @ Xb + reg, Xb.T @ y)
    return beta[:-1], float(beta[-1])


def fit_logreg(X: np.ndarray, y: np.ndarray, lam: float = 50.0):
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


def run_one(sym: str, fn: str, horizon: int = 24) -> dict:
    df = load_and_agg(DATA_DIR / fn, 60)
    t = df["time"]
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    n = len(c)

    log_c = np.log(np.maximum(c, 1e-12))
    log_r = np.zeros(n, dtype=np.float64)
    log_r[1:] = np.diff(log_c)
    r2 = log_r * log_r

    # Realized variance HAR horizons (6h, 24h, 120h)
    rv6 = np.sqrt(np.maximum(pd.Series(r2).rolling(6, min_periods=6).mean().to_numpy(np.float64), 1e-16))
    rv24 = np.sqrt(np.maximum(pd.Series(r2).rolling(24, min_periods=24).mean().to_numpy(np.float64), 1e-16))
    rv120 = np.sqrt(np.maximum(pd.Series(r2).rolling(120, min_periods=120).mean().to_numpy(np.float64), 1e-16))
    bv24 = bipower_sigma(log_r, 24)

    # Bar range / BV jumpiness ratio
    rng_log = np.log(np.maximum(h, 1e-12) / np.maximum(l, 1e-12))
    rng24 = np.maximum(pd.Series(rng_log).rolling(24, min_periods=24).mean().to_numpy(np.float64), 1e-12)
    jump_ratio = np.log(np.clip(rng24 / np.maximum(bv24, 1e-9), 0.2, 10.0))

    # Pure ordinal Renyi Entropy H_0.5 & VR(4)
    pat = ordinal_triplets(c)
    amp_w = np.zeros(n, dtype=np.float64)
    amp_w[2:] = (np.abs(log_r[2:]) + np.abs(log_r[1:-1])) / np.maximum(bv24[2:], 1e-9) + 1e-6
    h05 = weighted_renyi_decomposition(pat, amp_w, 25)["h05"]
    vr4 = np.clip(variance_ratio(log_r, 4, 48), 0.1, 4.0)

    # Clock seasonality (hour UTC/server)
    hr = t.dt.hour.to_numpy(np.float64)
    sin_h = np.sin(2.0 * math.pi * hr / 24.0)
    cos_h = np.cos(2.0 * math.pi * hr / 24.0)

    # Targets: future 24h realized volatility & future 24h max excursion (tail breakout!)
    fwd_rv = np.zeros(n, dtype=np.float64)
    fwd_max_exc = np.zeros(n, dtype=np.float64)
    for i in range(n - horizon - 1):
        fwd_rv[i] = math.sqrt(max(float(np.mean(r2[i + 1: i + 1 + horizon])), 1e-16))
        hi_f = float(np.max(h[i + 1: i + 1 + horizon]))
        lo_f = float(np.min(l[i + 1: i + 1 + horizon]))
        fwd_max_exc[i] = max(abs(math.log(hi_f / c[i])), abs(math.log(lo_f / c[i])))

    y_log_rv = np.log(np.maximum(fwd_rv, 1e-12))
    # Normalized tail breakout: does next 24h move >= 1.5x current 24h sigma_day (= 1.5 * rv120 * sqrt(24))?
    base_scale = rv120 * math.sqrt(horizon)
    y_tail = (fwd_max_exc >= 1.5 * base_scale).astype(np.float64)

    years = t.dt.year.to_numpy(np.int32)
    valid = (np.arange(n) >= 160) & (np.arange(n) < n - horizon - 2) & (rv120 > 1e-9)
    tr = valid & (years <= 2025)
    te = valid & (years == 2026)

    # Feature sets: HAR-only vs HAR + Entropy/VR/Clock
    X_har_raw = np.column_stack([np.log(rv6), np.log(rv24), np.log(rv120), np.log(rv6 / rv120), jump_ratio])
    X_full_raw = np.column_stack([X_har_raw, h05, np.log(vr4), sin_h, cos_h])

    def std_split(Xr):
        mu = Xr[tr].mean(axis=0)
        sd = np.maximum(Xr[tr].std(axis=0), 1e-9)
        return np.clip((Xr - mu) / sd, -4.0, 4.0)

    X_har = std_split(X_har_raw)
    X_full = std_split(X_full_raw)

    # 1) Continuous volatility OOS R^2
    w_h, b_h = fit_ridge(X_har[tr], y_log_rv[tr], lam=20.0)
    p_h = X_har[te] @ w_h + b_h
    ss_tot = np.sum((y_log_rv[te] - np.mean(y_log_rv[tr])) ** 2)
    r2_har = 1.0 - float(np.sum((y_log_rv[te] - p_h) ** 2) / ss_tot)

    w_f, b_f = fit_ridge(X_full[tr], y_log_rv[tr], lam=20.0)
    p_f = X_full[te] @ w_f + b_f
    r2_full = 1.0 - float(np.sum((y_log_rv[te] - p_f) ** 2) / ss_tot)

    # 2) Tail-expansion event probability (P(max move >= 1.5*sigma_24h))
    wl_h, bl_h = fit_logreg(X_har[tr], y_tail[tr], lam=50.0)
    pt_h = 1.0 / (1.0 + np.exp(-np.clip(X_har[te] @ wl_h + bl_h, -20.0, 20.0)))

    wl_f, bl_f = fit_logreg(X_full[tr], y_tail[tr], lam=50.0)
    pt_f = 1.0 / (1.0 + np.exp(-np.clip(X_full[te] @ wl_f + bl_f, -20.0, 20.0)))

    base_p = float(np.mean(y_tail[tr]))
    bs_base = float(np.mean((y_tail[te] - base_p) ** 2))
    bs_har = float(np.mean((y_tail[te] - pt_h) ** 2))
    bs_full = float(np.mean((y_tail[te] - pt_f) ** 2))
    bss_har = (1.0 - bs_har / bs_base) * 100.0
    bss_full = (1.0 - bs_full / bs_base) * 100.0
    auc_har = float(roc_auc_score(y_tail[te], pt_h))
    auc_full = float(roc_auc_score(y_tail[te], pt_f))

    print(f"\n==================== {sym}_H1 VOLATILITY & TAIL FORECAST (OOS 2026, H={horizon}h) ====================")
    print(f"  [Target A: Future 24h Volatility log(RV)]  HAR R²={r2_har*100:5.1f}%  |  HAR+H0.5+VR+Clock R²={r2_full*100:5.1f}%  (Δ={(r2_full-r2_har)*100:+.2f}%)")
    print(f"  [Target B: Tail Breakout >= 1.5*σ_24h]     base rate={base_p*100:.1f}% | OOS rate={y_tail[te].mean()*100:.1f}%")
    print(f"    HAR-only:            BSS={bss_har:+5.1f}% | AUC={auc_har:.3f}")
    print(f"    HAR+H0.5+VR+Clock:   BSS={bss_full:+5.1f}% | AUC={auc_full:.3f}")

    # Calibration table (predicted probability vs ACTUAL frequency in blind 2026!)
    bins = [(0.0, 0.25), (0.25, 0.45), (0.45, 0.65), (0.65, 0.80), (0.80, 1.01)]
    cal = []
    print("  -- Honest Calibration on Blind OOS 2026 (predicted P vs ACTUAL hit rate) --")
    for lo, hi in bins:
        m = (pt_f >= lo) & (pt_f < hi)
        if m.sum() >= 20:
            pm = float(pt_f[m].mean() * 100.0)
            am = float(y_tail[te][m].mean() * 100.0)
            print(f"    Pred {int(lo*100):2d}-{int(min(hi,1)*100):3d}% (avg {pm:4.1f}%) -> ACTUAL {am:4.1f}%  (n={int(m.sum()):4d})")
            cal.append({"bin": f"{int(lo*100)}-{int(min(hi,1)*100)}%", "pred": round(pm, 1), "actual": round(am, 1), "n": int(m.sum())})

    return {
        "r2_har_pct": round(r2_har * 100, 2),
        "r2_full_pct": round(r2_full * 100, 2),
        "bss_har_pct": round(bss_har, 2),
        "bss_full_pct": round(bss_full, 2),
        "auc_har": round(auc_har, 3),
        "auc_full": round(auc_full, 3),
        "calibration": cal,
    }


def main():
    out = {}
    for sym, fn in [("EURUSD", "eurm1.csv"), ("XAUUSD", "xaum1.csv"), ("BTCUSD", "btcm1.csv")]:
        out[sym] = run_one(sym, fn, horizon=24)
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
