#!/usr/bin/env python3
"""100% Pure-Mathematics, ZERO-Indicator Test on EURUSD, XAUUSD, BTCUSD (M15 & H1).

NO EMA, NO SMA, NO SuperTrend, NO Box, NO CLV, NO VWAP, NO ATR.
ONLY log-returns r_t = ln(C_t / C_{t-1}) and pure statistical primitives:
  1. Bipower continuous volatility sigma_t (jump-resistant std of log-returns)
  2. Ordinal Renyi Entropy H_0.5 (W=25) & Signed Hellinger vector D_0.5
  3. Lo-MacKinlay Variance Ratio VR(q=4, W=48) & lag-1 autocorrelation rho_1
  4. Standardized multi-horizon log-return z-scores: z_1, z_4, z_12
  5. Symmetric First-Passage Barrier (+a*sigma_H vs -a*sigma_H, horizon H=24)
     with exact Bid/Ask spread cost included!

Fits STRICTLY on Train <= 2025, evaluates BLIND on OOS 2026:
  - Brier Skill Score (BSS > 0 beats coin-flip 0.2500!)
  - Realized Calibration (predicted P >= thr vs actual win rate in 2026!)
  - Net-of-spread E[R], PF, WR%, t-stat, p-value, non-overlapping trades.
"""
from __future__ import annotations

import json
import math
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.stats import ttest_1samp
from scipy.optimize import minimize

from run_signed_renyi_multi import DATA_DIR, load_and_agg, ordinal_triplets, weighted_renyi_decomposition

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "pure_math_edge.json"


def bipower_sigma(log_r: np.ndarray, win: int = 24) -> np.ndarray:
    """Jump-resistant continuous per-bar log-return volatility sigma_t."""
    n = len(log_r)
    ar = np.abs(log_r)
    bp = np.zeros(n, dtype=np.float64)
    bp[2:] = (math.pi / 2.0) * ar[2:] * ar[1:-1]
    m = pd.Series(bp).rolling(win, min_periods=win).mean().to_numpy(np.float64)
    return np.nan_to_num(np.sqrt(np.maximum(m, 1e-18)), nan=1e-6)


def variance_ratio(log_r: np.ndarray, q: int = 4, win: int = 48) -> np.ndarray:
    """Lo-MacKinlay Variance Ratio VR(q) = Var(r^(q)) / (q * Var(r))."""
    s1 = pd.Series(log_r)
    v1 = s1.rolling(win, min_periods=win).var(ddof=0).to_numpy(np.float64)
    rq = s1.rolling(q, min_periods=q).sum()
    vq = rq.rolling(win, min_periods=win).var(ddof=0).to_numpy(np.float64)
    vr = vq / np.maximum(q * v1, 1e-18)
    return np.nan_to_num(vr, nan=1.0)


def rolling_autocorr1(log_r: np.ndarray, win: int = 48) -> np.ndarray:
    """Lag-1 autocorrelation of log-returns over rolling window."""
    s = pd.Series(log_r)
    s_lag = s.shift(1)
    cov = (s * s_lag).rolling(win, min_periods=win).mean() - (
        s.rolling(win, min_periods=win).mean() * s_lag.rolling(win, min_periods=win).mean()
    )
    var = s.rolling(win, min_periods=win).var(ddof=0)
    ac = (cov / np.maximum(var, 1e-18)).to_numpy(np.float64)
    return np.clip(np.nan_to_num(ac, nan=0.0), -0.95, 0.95)


def first_passage_symmetric(h: np.ndarray, l: np.ndarray, c: np.ndarray,
                            sigma: np.ndarray, sp_price: np.ndarray,
                            k_sigma: float = 2.0, horizon: int = 24):
    """For each bar i, simulate symmetric 1:1 barrier (+d vs -d from Bid close).
    Returns:
      y_up: 1 if upper barrier hit first, 0 if lower hit first, -1 if neither (unresolved/timeout)
      r_long: honest net-of-spread R for buying (Ask entry -> Bid exit)
      r_short: honest net-of-spread R for selling (Bid entry -> Ask exit)
      exit_long: exit bar index for long
      exit_short: exit bar index for short
    """
    n = len(c)
    y_up = np.full(n, -1, dtype=np.int8)
    r_long = np.zeros(n, dtype=np.float64)
    r_short = np.zeros(n, dtype=np.float64)
    exit_long = np.arange(n, dtype=np.int32)
    exit_short = np.arange(n, dtype=np.int32)

    d_arr = c * sigma * math.sqrt(horizon) * (k_sigma / math.sqrt(horizon))  # = c * sigma * k_sigma
    for i in range(n - horizon - 1):
        d = d_arr[i]
        if d <= 1e-12:
            continue
        sp = sp_price[i]
        # Mid-reference label for pure probability calibration (no spread bias in P(up))
        up_mid = c[i] + d
        dn_mid = c[i] - d
        hit_u = -1
        for j in range(i + 1, i + horizon + 1):
            hu = h[j] >= up_mid
            hd = l[j] <= dn_mid
            if hu and hd:
                hit_u = -1  # ambiguous inside bar -> skip from pure label
                break
            if hu:
                hit_u = 1
                break
            if hd:
                hit_u = 0
                break
        y_up[i] = hit_u

        # Honest LONG (Buy Ask = c[i]+sp, exit Bid)
        ent_l = c[i] + sp
        tp_l = ent_l + d
        sl_l = ent_l - d
        rl = None
        ex_l = i + horizon
        for j in range(i + 1, i + horizon + 1):
            if l[j] <= sl_l:
                rl = -1.0
                ex_l = j
                break
            if h[j] >= tp_l:
                rl = 1.0
                ex_l = j
                break
        if rl is None:
            rl = (c[i + horizon] - ent_l) / d
        r_long[i] = rl
        exit_long[i] = ex_l

        # Honest SHORT (Sell Bid = c[i], exit Ask)
        ent_s = c[i]
        tp_s = ent_s - d
        sl_s = ent_s + d
        rs = None
        ex_s = i + horizon
        for j in range(i + 1, i + horizon + 1):
            spj = sp_price[j]
            if h[j] + spj >= sl_s:
                rs = -1.0
                ex_s = j
                break
            if l[j] + spj <= tp_s:
                rs = 1.0
                ex_s = j
                break
        if rs is None:
            rs = (ent_s - (c[i + horizon] + sp_price[i + horizon])) / d
        r_short[i] = rs
        exit_short[i] = ex_s

    return y_up, r_long, r_short, exit_long, exit_short


def fit_l2_logreg(X: np.ndarray, y: np.ndarray, lam: float = 50.0):
    """Pure L2-regularized logistic regression (returns weights w, bias b)."""
    n, d = X.shape
    def loss_grad(params):
        w = params[:d]
        b = params[d]
        z = np.clip(X @ w + b, -25.0, 25.0)
        p = 1.0 / (1.0 + np.exp(-z))
        loss = -np.mean(y * np.log(p + 1e-12) + (1.0 - y) * np.log(1.0 - p + 1e-12)) + 0.5 * (lam / n) * np.dot(w, w)
        diff = (p - y) / n
        gw = X.T @ diff + (lam / n) * w
        gb = np.sum(diff)
        return loss, np.append(gw, gb)
    res = minimize(loss_grad, np.zeros(d + 1), jac=True, method="L-BFGS-B")
    return res.x[:d], float(res.x[d])


def eval_trades(mask: np.ndarray, side: np.ndarray, r_long: np.ndarray, r_short: np.ndarray,
                exit_l: np.ndarray, exit_s: np.ndarray) -> dict:
    """Strict non-overlapping trade evaluation."""
    n = len(mask)
    rs = []
    i = 0
    while i < n:
        if mask[i] and side[i] != 0:
            if side[i] > 0:
                rs.append(float(r_long[i]))
                i = int(exit_l[i]) + 1
            else:
                rs.append(float(r_short[i]))
                i = int(exit_s[i]) + 1
        else:
            i += 1
    if len(rs) < 5:
        return {"n": len(rs), "wr": 0.0, "er": 0.0, "pf": 0.0, "sum_r": 0.0, "t": 0.0, "p": 1.0}
    arr = np.asarray(rs, dtype=np.float64)
    wins = arr[arr > 0]
    losses = arr[arr <= 0]
    pf = float(wins.sum() / abs(losses.sum())) if losses.size and abs(losses.sum()) > 1e-12 else 9.99
    t_stat, p_val = ttest_1samp(arr, 0.0)
    return {
        "n": int(len(arr)),
        "wr": round(float((arr > 0).mean() * 100.0), 1),
        "er": round(float(arr.mean()), 4),
        "pf": round(pf, 2),
        "sum_r": round(float(arr.sum()), 1),
        "t": round(float(t_stat), 2),
        "p": round(float(p_val), 4),
    }


def run_one(sym: str, fn: str, pt: float, tf_min: int, k_sigma: float = 2.5, horizon: int = 24) -> dict:
    df = load_and_agg(DATA_DIR / fn, tf_min)
    t = df["time"]
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    sp = df["spread"].to_numpy(np.float64) * pt
    n = len(c)

    # PURE log-returns (zero indicators!)
    log_r = np.zeros(n, dtype=np.float64)
    log_r[1:] = np.log(np.maximum(c[1:], 1e-12) / np.maximum(c[:-1], 1e-12))

    sigma = bipower_sigma(log_r, 24)
    sigma_long = bipower_sigma(log_r, 96)
    vol_ratio = np.clip(sigma / np.maximum(sigma_long, 1e-9), 0.2, 5.0)

    # Lo-MacKinlay Variance Ratio & lag-1 autocorrelation
    vr4 = np.clip(variance_ratio(log_r, 4, 48), 0.1, 4.0)
    vr12 = np.clip(variance_ratio(log_r, 12, 96), 0.1, 4.0)
    ac1 = rolling_autocorr1(log_r, 48)

    # Pure ordinal Renyi entropy H_0.5 & signed D_0.5 (amplitude-weighted ONLY, no tick volume/ATR)
    pat = ordinal_triplets(c)
    amp_w = np.zeros(n, dtype=np.float64)
    amp_w[2:] = (np.abs(log_r[2:]) + np.abs(log_r[1:-1])) / np.maximum(sigma[2:], 1e-9) + 1e-6
    d25 = weighted_renyi_decomposition(pat, amp_w, 25)
    h05 = d25["h05"]
    d05 = d25["sr05"]

    # Pure standardized log-return z-scores
    def z_lag(k: int) -> np.ndarray:
        z = np.zeros(n, dtype=np.float64)
        z[k:] = (np.log(c[k:] / np.maximum(c[:-k], 1e-12))) / (np.maximum(sigma[k:], 1e-9) * math.sqrt(k))
        return np.clip(z, -5.0, 5.0)

    z1, z4, z12 = z_lag(1), z_lag(4), z_lag(12)

    # First-passage symmetric 1:1 barrier
    y_up, r_l, r_s, ex_l, ex_s = first_passage_symmetric(h, l, c, sigma, sp, k_sigma=k_sigma, horizon=horizon)

    years = t.dt.year.to_numpy(np.int32)
    valid = (np.arange(n) >= 200) & (np.arange(n) < n - horizon - 2) & (sigma > 1e-9)
    tr_lbl = valid & (years <= 2025) & (y_up >= 0)
    te_lbl = valid & (years == 2026) & (y_up >= 0)
    tr_all = valid & (years <= 2025)
    te_all = valid & (years == 2026)

    # Feature matrix (100% pure statistical, zero indicators)
    X_raw = np.column_stack([
        h05 - 0.92,
        d05,
        vr4 - 1.0,
        vr12 - 1.0,
        ac1,
        z1,
        z4,
        z12,
        np.log(vol_ratio),
        d05 * (vr4 - 1.0),   # interaction: entropy polarization x persistence!
        z4 * (vr4 - 1.0),    # interaction: momentum x variance ratio!
        z4 * (0.95 - h05),   # interaction: momentum x low entropy!
    ])
    mu = X_raw[tr_lbl].mean(axis=0)
    sd = np.maximum(X_raw[tr_lbl].std(axis=0), 1e-9)
    X = np.clip((X_raw - mu) / sd, -4.0, 4.0)

    w, b = fit_l2_logreg(X[tr_lbl], y_up[tr_lbl].astype(np.float64), lam=200.0)
    p_up = 1.0 / (1.0 + np.exp(-np.clip(X @ w + b, -20.0, 20.0)))

    # Brier Skill Score on blind OOS 2026
    y_te = y_up[te_lbl].astype(np.float64)
    p_te = p_up[te_lbl]
    brier_model = float(np.mean((p_te - y_te) ** 2))
    brier_base = float(np.mean((0.5 - y_te) ** 2))
    bss = 1.0 - (brier_model / brier_base)

    # Spread cost in R units (1R = k_sigma * sigma * c)
    sp_r = float(np.median(sp[te_all] / np.maximum(c[te_all] * sigma[te_all] * k_sigma, 1e-12)))

    tf_name = f"M{tf_min}" if tf_min < 60 else f"H{tf_min // 60}"
    print(f"\n=== {sym} {tf_name} | 1:1 barrier +/-{k_sigma:.1f}σ (H={horizon}) | med spread={sp_r*100:.1f}% of 1R ===")
    print(f"  OOS 2026 Brier={brier_model:.5f} (base 0.25000, BSS={bss*100:+.2f}%) | n_lbl={int(te_lbl.sum())}")

    out_thr = {}
    for thr in (0.52, 0.54, 0.56, 0.58):
        side = np.where(p_up >= thr, 1, np.where(p_up <= 1.0 - thr, -1, 0)).astype(np.int8)
        # Raw calibration accuracy on OOS label bars (does P>=thr really hit >=thr%?)
        act_mask = te_lbl & (side != 0)
        n_act = int(act_mask.sum())
        cal_wr = float(np.mean(((side[act_mask] > 0) & (y_up[act_mask] == 1)) |
                               ((side[act_mask] < 0) & (y_up[act_mask] == 0))) * 100.0) if n_act > 0 else 0.0
        # Honest non-overlapping trading result (net of spread!)
        tr_r = eval_trades(tr_all, side, r_l, r_s, ex_l, ex_s)
        te_r = eval_trades(te_all, side, r_l, r_s, ex_l, ex_s)
        print(f"  P>={thr*100:.0f}% | CalWR={cal_wr:4.1f}% (n={n_act:4d}) | "
              f"TR WR={tr_r['wr']:4.1f}% E[R]={tr_r['er']:+.3f} (PF {tr_r['pf']:.2f}, n={tr_r['n']:3d}) -> "
              f"OOS WR={te_r['wr']:4.1f}% E[R]={te_r['er']:+.3f} (PF {te_r['pf']:.2f}, sum={te_r['sum_r']:+5.1f}R, t={te_r['t']:+.2f}, p={te_r['p']:.3f}, n={te_r['n']:3d})")
        out_thr[f"P>={int(thr*100)}"] = {"cal_wr": round(cal_wr, 1), "cal_n": n_act, "tr": tr_r, "oos": te_r}

    # Top learned standardized weights (shows WHAT pure math actually drives P(up))
    fnames = ["H0.5", "D0.5", "VR4", "VR12", "AC1", "z1", "z4", "z12", "logVR", "D0.5*VR4", "z4*VR4", "z4*(.95-H)"]
    top_w = sorted(zip(fnames, w), key=lambda kv: abs(kv[1]), reverse=True)[:5]
    print("  Top pure-math weights:", ", ".join(f"{k}={v:+.3f}" for k, v in top_w))
    return {"brier": round(brier_model, 5), "bss_pct": round(bss * 100, 2), "med_sp_pct": round(sp_r * 100, 1), "thresholds": out_thr}


def main():
    out = {}
    for tf_min, k_sig, horiz in [(60, 2.5, 24), (15, 2.5, 24)]:
        tf_tag = f"H{tf_min//60}" if tf_min >= 60 else f"M{tf_min}"
        for sym, fn, pt in [("EURUSD", "eurm1.csv", 1e-5), ("XAUUSD", "xaum1.csv", 1e-3), ("BTCUSD", "btcm1.csv", 1e-2)]:
            out[f"{sym}_{tf_tag}"] = run_one(sym, fn, pt, tf_min, k_sigma=k_sig, horizon=horiz)
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
