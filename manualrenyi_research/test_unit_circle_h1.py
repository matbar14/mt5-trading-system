#!/usr/bin/env python3
"""Unit-Circle Phase-Space Geometry Test on EURUSD, XAUUSD, BTCUSD (H1).

Maps standardized log-price dynamics strictly causally onto the unit circle S^1:
  - x_t = (ln C_t - mean_N(ln C)) / std_N(ln C)      (normalized position)
  - v_t = (x_t - x_{t-k}) / std_N(dx)                (normalized velocity)
  - theta_t = atan2(v_t, x_t) in [-pi, +pi]          (angle on unit circle S^1)
  - (cos theta_t, sin theta_t) in S^1
  - Circular concentration (Rayleigh resultant length) R_W in [0, 1]

Evaluates BOTH:
  1. Forward 24-bar standardized return E[r_{t->t+24} / sigma_24] per sector (4 quadrants & 8 octants)
  2. Symmetric 1:1 First-Passage Barrier (+/-2.5*sigma, H=24) net of real Bid/Ask spread
Strictly checks consistency between Train <= 2025 and Blind OOS 2026!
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

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "unit_circle_h1.json"


def unit_circle_phase(log_c: np.ndarray, win: int = 48, vel_lag: int = 3):
    s = pd.Series(log_c)
    mu = s.rolling(win, min_periods=win).mean().to_numpy(np.float64)
    sd = np.maximum(s.rolling(win, min_periods=win).std(ddof=0).to_numpy(np.float64), 1e-12)
    x = np.clip((log_c - mu) / sd, -5.0, 5.0)
    dx = np.zeros_like(x)
    dx[vel_lag:] = x[vel_lag:] - x[:-vel_lag]
    sd_v = np.maximum(pd.Series(dx).rolling(win, min_periods=win).std(ddof=0).to_numpy(np.float64), 1e-12)
    v = np.clip(dx / sd_v, -5.0, 5.0)

    rad = np.sqrt(x * x + v * v)
    cos_t = np.where(rad > 1e-12, x / rad, 0.0)
    sin_t = np.where(rad > 1e-12, v / rad, 0.0)
    theta = np.arctan2(v, x)  # [-pi, +pi]

    # Angular velocity d(theta) (wrapped to [-pi, +pi])
    dtheta = np.zeros_like(theta)
    raw_dt = theta[1:] - theta[:-1]
    dtheta[1:] = (raw_dt + math.pi) % (2.0 * math.pi) - math.pi

    # Rayleigh resultant length R (circular coherence on S^1, 0=random, 1=locked phase)
    cs = pd.Series(cos_t).rolling(16, min_periods=16).mean().to_numpy(np.float64)
    ss = pd.Series(sin_t).rolling(16, min_periods=16).mean().to_numpy(np.float64)
    rayleigh_r = np.nan_to_num(np.sqrt(cs * cs + ss * ss), nan=0.0)
    return theta, cos_t, sin_t, rad, dtheta, rayleigh_r


def run_one(sym: str, fn: str, pt: float, win: int = 48, vel_lag: int = 3, horizon: int = 24) -> dict:
    df = load_and_agg(DATA_DIR / fn, 60)
    t = df["time"]
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    sp = df["spread"].to_numpy(np.float64) * pt
    n = len(c)

    log_c = np.log(np.maximum(c, 1e-12))
    log_r = np.zeros(n, dtype=np.float64)
    log_r[1:] = np.diff(log_c)
    sigma = bipower_sigma(log_r, 24)

    theta, cos_t, sin_t, rad, dtheta, ray_r = unit_circle_phase(log_c, win=win, vel_lag=vel_lag)

    # Forward 24-bar standardized return (in units of sigma_24 = sigma * sqrt(H))
    fwd = np.zeros(n, dtype=np.float64)
    fwd[:-horizon] = (log_c[horizon:] - log_c[:-horizon]) / np.maximum(sigma[:-horizon] * math.sqrt(horizon), 1e-9)

    # First-passage symmetric 1:1 barrier (+/-2.5*sigma)
    y_up, _, _, _, _ = first_passage_symmetric(h, l, c, sigma, sp, k_sigma=2.5, horizon=horizon)

    years = t.dt.year.to_numpy(np.int32)
    valid = (np.arange(n) >= win + 30) & (np.arange(n) < n - horizon - 2) & (sigma > 1e-9)
    tr_m = valid & (years <= 2025)
    te_m = valid & (years == 2026)

    # 8 sectors of 45 deg on unit circle S^1: [0,45), [45,90), ..., [315,360)
    deg = (np.degrees(theta) + 360.0) % 360.0
    octant = np.clip((deg // 45.0).astype(np.int32), 0, 7)

    # 4 quadrants: Q1 (0..90: x>0,v>0), Q2 (90..180: x<0,v>0), Q3 (180..270: x<0,v<0), Q4 (270..360: x>0,v<0)
    quad = np.clip((deg // 90.0).astype(np.int32), 0, 3)

    print(f"\n==================== {sym}_H1 UNIT CIRCLE S^1 (win={win}, lag={vel_lag}, H={horizon}) ====================")
    print("  -- 4 Quadrants: E[fwd24 / sigma_24] & P(up 1:1) --")
    q_names = ["Q1 (  0- 90°: +x,+v)", "Q2 ( 90-180°: -x,+v)", "Q3 (180-270°: -x,-v)", "Q4 (270-360°: +x,-v)"]
    q_res = {}
    for q in range(4):
        m_tr = tr_m & (quad == q)
        m_te = te_m & (quad == q)
        m_tr_y = m_tr & (y_up >= 0)
        m_te_y = m_te & (y_up >= 0)
        tr_mu = float(fwd[m_tr].mean()) if m_tr.any() else 0.0
        te_mu = float(fwd[m_te].mean()) if m_te.any() else 0.0
        tr_pu = float((y_up[m_tr_y] == 1).mean() * 100.0) if m_tr_y.any() else 50.0
        te_pu = float((y_up[m_te_y] == 1).mean() * 100.0) if m_te_y.any() else 50.0
        # Non-overlapping sample every H bars for honest t-stat
        f_tr = fwd[m_tr][::horizon]
        f_te = fwd[m_te][::horizon]
        t_tr = float(ttest_1samp(f_tr, 0.0)[0]) if len(f_tr) > 10 else 0.0
        t_te = float(ttest_1samp(f_te, 0.0)[0]) if len(f_te) > 10 else 0.0
        print(f"    {q_names[q]} | TR mu={tr_mu:+.3f}σ (t={t_tr:+.2f}, Pup={tr_pu:4.1f}%) -> "
              f"OOS mu={te_mu:+.3f}σ (t={t_te:+.2f}, Pup={te_pu:4.1f}%, n_ind={len(f_te):3d})")
        q_res[q_names[q]] = {"tr_mu": round(tr_mu, 4), "tr_t": round(t_tr, 2), "tr_pup": round(tr_pu, 1),
                             "oos_mu": round(te_mu, 4), "oos_t": round(t_te, 2), "oos_pup": round(te_pu, 1), "oos_n": int(len(f_te))}

    # Check circular coherence (Rayleigh R > 0.6) & high radius (extreme on circle)
    print("  -- 8 Sectors (45°) with SAME sign in Train & OOS --")
    o_res = {}
    for s_idx in range(8):
        m_tr = tr_m & (octant == s_idx)
        m_te = te_m & (octant == s_idx)
        m_te_y = m_te & (y_up >= 0)
        tr_mu = float(fwd[m_tr].mean()) if m_tr.any() else 0.0
        te_mu = float(fwd[m_te].mean()) if m_te.any() else 0.0
        te_pu = float((y_up[m_te_y] == 1).mean() * 100.0) if m_te_y.any() else 50.0
        f_tr = fwd[m_tr][::horizon]
        f_te = fwd[m_te][::horizon]
        t_tr = float(ttest_1samp(f_tr, 0.0)[0]) if len(f_tr) > 10 else 0.0
        t_te = float(ttest_1samp(f_te, 0.0)[0]) if len(f_te) > 10 else 0.0
        mark = "  <-- SAME SIGN" if (tr_mu * te_mu > 0 and abs(tr_mu) >= 0.05 and abs(te_mu) >= 0.05) else ""
        print(f"    {s_idx*45:3d}-{(s_idx+1)*45:3d}° | TR mu={tr_mu:+.3f}σ (t={t_tr:+.2f}) -> "
              f"OOS mu={te_mu:+.3f}σ (t={t_te:+.2f}, Pup={te_pu:4.1f}%, n_ind={len(f_te):3d}){mark}")
        o_res[f"{s_idx*45}-{(s_idx+1)*45}"] = {"tr_mu": round(tr_mu, 4), "oos_mu": round(te_mu, 4), "oos_t": round(t_te, 2), "oos_pup": round(te_pu, 1)}

    # Check high Rayleigh coherence (phase-locked arc)
    m_tr_coh = tr_m & (ray_r >= 0.65)
    m_te_coh = te_m & (ray_r >= 0.65)
    # Sign of vector mean on circle: follow cos_t > 0 or sin_t > 0
    tr_s = float((fwd[m_tr_coh] * np.sign(sin_t[m_tr_coh])).mean()) if m_tr_coh.any() else 0.0
    te_s = float((fwd[m_te_coh] * np.sign(sin_t[m_te_coh])).mean()) if m_te_coh.any() else 0.0
    print(f"  -- Phase-locked (Rayleigh R >= 0.65), follow sign(sin θ) -- TR {tr_s:+.3f}σ -> OOS {te_s:+.3f}σ (n={int(m_te_coh.sum())})")

    return {"quadrants": q_res, "octants": o_res, "coh_tr": round(tr_s, 4), "coh_oos": round(te_s, 4)}


def main():
    out = {}
    for sym, fn, pt in [("EURUSD", "eurm1.csv", 1e-5), ("XAUUSD", "xaum1.csv", 1e-3), ("BTCUSD", "btcm1.csv", 1e-2)]:
        out[sym] = run_one(sym, fn, pt, win=48, vel_lag=3, horizon=24)
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
