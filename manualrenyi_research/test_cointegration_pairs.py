#!/usr/bin/env python3
"""Option #2: Cointegration & Ornstein-Uhlenbeck Mean Reversion Test (XAU/XAG, plus EUR/GJPY control).

Strict Train <= 2025 -> Blind OOS 2026:
  - Estimates log hedge ratio beta strictly on Train <= 2025: s_t = ln(A_t) - beta * ln(B_t)
  - Computes ADF stationarity p-value, OU half-life, and Lo-MacKinlay VR(4) of spread
  - Simulates honest rolling z-score mean reversion (|z| >= 2.0 entry, |z| <= 0.2 exit, |z| >= 3.8 stop)
    subtracting REAL Bid/Ask spread of BOTH legs!
"""
from __future__ import annotations

import json
import math
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.stats import ttest_1samp

from run_signed_renyi_multi import DATA_DIR
from test_pure_math_edge import variance_ratio

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "cointegration_pairs.json"


def load_m15(fn: str, point: float, tf_min: int = 60) -> pd.DataFrame:
    df = pd.read_csv(DATA_DIR / fn, sep=";")
    df.columns = [c.strip().lower().replace("<", "").replace(">", "") for c in df.columns]
    # Support both DATE+TIME and single TIME column formats
    if "date" in df.columns:
        dt = pd.to_datetime(df["date"].astype(str) + " " + df["time"].astype(str), format="mixed")
    else:
        dt = pd.to_datetime(df["time"], format="mixed")
    df = df.assign(dt=dt).sort_values("dt")
    out = pd.DataFrame({
        "time": df["dt"],
        "close": df["close"].astype(np.float64),
        "spread_px": df["spread"].astype(np.float64) * point if "spread" in df.columns else 0.0,
    })
    if tf_min > 15:
        out = out.set_index("time").resample(f"{tf_min}min").agg({
            "close": "last",
            "spread_px": "mean",
        }).dropna().reset_index()
    return out


def adf_stat(x: np.ndarray) -> float:
    """Simple DF t-stat for dx_t = a + gamma * x_{t-1} + e_t (reject unit root if t < -2.86 at 5%)."""
    dx = np.diff(x)
    xl = x[:-1]
    X = np.column_stack([xl, np.ones(len(xl))])
    beta = np.linalg.lstsq(X, dx, rcond=None)[0]
    resid = dx - X @ beta
    s2 = np.sum(resid * resid) / max(len(dx) - 2, 1)
    cov = s2 * np.linalg.inv(X.T @ X)
    se_g = math.sqrt(max(cov[0, 0], 1e-18))
    return float(beta[0] / se_g)


def ou_half_life(x: np.ndarray) -> float:
    """Ornstein-Uhlenbeck half-life in bars: dx = a + theta * x_{t-1} => HL = -ln(2)/ln(1+theta)."""
    dx = np.diff(x)
    xl = x[:-1]
    X = np.column_stack([xl, np.ones(len(xl))])
    theta = float(np.linalg.lstsq(X, dx, rcond=None)[0][0])
    if theta >= -1e-6 or 1.0 + theta <= 1e-6:
        return 9999.0
    return float(-math.log(2.0) / math.log(1.0 + theta))


def sim_pair_zscore(s: np.ndarray, cost_log: np.ndarray, mask: np.ndarray,
                    z_win: int = 120, z_ent: float = 2.0, z_exit: float = 0.25, z_stop: float = 3.8,
                    max_bars: int = 120) -> dict:
    mu = pd.Series(s).rolling(z_win, min_periods=z_win).mean().to_numpy(np.float64)
    sd = np.maximum(pd.Series(s).rolling(z_win, min_periods=z_win).std(ddof=0).to_numpy(np.float64), 1e-12)
    z = (s - mu) / sd
    n = len(s)
    rs = []
    i = z_win + 1
    while i < n - 2:
        if mask[i] and abs(z[i]) >= z_ent and abs(z[i]) < z_stop:
            side = -1 if z[i] > 0 else 1  # short spread if z>0, long spread if z<0
            s0 = s[i]
            r_unit = max((z_stop - z_ent) * sd[i], 1e-9)
            cost = cost_log[i]  # round-trip Bid/Ask spread cost of BOTH legs
            j_end = min(n - 1, i + max_bars)
            pnl_s = None
            for j in range(i + 1, j_end + 1):
                if (side > 0 and z[j] >= -z_exit) or (side < 0 and z[j] <= z_exit):
                    pnl_s = side * (s[j] - s0) - cost
                    i = j
                    break
                if (side > 0 and z[j] <= -z_stop) or (side < 0 and z[j] >= z_stop):
                    pnl_s = side * (s[j] - s0) - cost
                    i = j
                    break
            if pnl_s is None:
                pnl_s = side * (s[j_end] - s0) - cost
                i = j_end
            rs.append(float(pnl_s / r_unit))
        i += 1
    if len(rs) < 5:
        return {"n": len(rs), "wr": 0.0, "er": 0.0, "pf": 0.0, "sum_r": 0.0, "t": 0.0, "p": 1.0}
    arr = np.asarray(rs, dtype=np.float64)
    wins, losses = arr[arr > 0], arr[arr <= 0]
    pf = float(wins.sum() / abs(losses.sum())) if losses.size and abs(losses.sum()) > 1e-12 else 9.99
    t_s, p_v = ttest_1samp(arr, 0.0)
    return {
        "n": int(len(arr)),
        "wr": round(float((arr > 0).mean() * 100.0), 1),
        "er": round(float(arr.mean()), 4),
        "pf": round(pf, 2),
        "sum_r": round(float(arr.sum()), 1),
        "t": round(float(t_s), 2),
        "p": round(float(p_v), 4),
    }


def run_pair(name: str, fa: str, pa: float, fb: str, pb: float, tf_min: int, z_win: int = 120) -> dict:
    da = load_m15(fa, pa, tf_min).rename(columns={"close": "ca", "spread_px": "spa"})
    db = load_m15(fb, pb, tf_min).rename(columns={"close": "cb", "spread_px": "spb"})
    df = da.merge(db, on="time", how="inner").sort_values("time").reset_index(drop=True)
    years = df["time"].dt.year.to_numpy(np.int32)
    la = np.log(np.maximum(df["ca"].to_numpy(np.float64), 1e-12))
    lb = np.log(np.maximum(df["cb"].to_numpy(np.float64), 1e-12))
    tr_m = years <= 2025
    te_m = years == 2026

    # Check common overlap
    n_tr, n_te = int(tr_m.sum()), int(te_m.sum())
    if n_tr < 300 or n_te < 100:
        print(f"Skipping {name} (tf={tf_min}): insufficient overlap TR={n_tr}, OOS={n_te}")
        return {}

    # Fit hedge ratio beta STRICTLY on Train <= 2025
    X_tr = np.column_stack([lb[tr_m], np.ones(n_tr)])
    beta, alpha = np.linalg.lstsq(X_tr, la[tr_m], rcond=None)[0]
    s = la - (beta * lb + alpha)
    ds = np.diff(s)

    # Return correlation
    corr_tr = float(np.corrcoef(np.diff(la[tr_m]), np.diff(lb[tr_m]))[0, 1])
    corr_te = float(np.corrcoef(np.diff(la[te_m]), np.diff(lb[te_m]))[0, 1])

    # Diagnostics
    adf_tr = adf_stat(s[tr_m])
    adf_te = adf_stat(s[te_m])
    hl_tr = ou_half_life(s[tr_m])
    vr4_tr = float(np.median(variance_ratio(np.diff(s[tr_m]), 4, 96)[120:]))
    vr4_te = float(np.median(variance_ratio(np.diff(s[te_m]), 4, 96)[120:])) if n_te > 150 else 1.0

    # Round-trip spread cost of BOTH legs in log-spread units
    cost_log = (df["spa"].to_numpy(np.float64) / df["ca"].to_numpy(np.float64)) + (
        abs(beta) * df["spb"].to_numpy(np.float64) / df["cb"].to_numpy(np.float64)
    )

    tf_tag = f"M{tf_min}" if tf_min < 60 else f"H{tf_min // 60}"
    print(f"\n=== {name} {tf_tag} | TR n={n_tr}, OOS n={n_te} | beta={beta:.3f} ===")
    print(f"  Return corr: TR={corr_tr:+.3f}, OOS={corr_te:+.3f}")
    print(f"  ADF t-stat (5% crit -2.86): TR={adf_tr:+.2f}, OOS={adf_te:+.2f} | OU half-life={hl_tr:.1f} bars | VR(4): TR={vr4_tr:.3f}, OOS={vr4_te:.3f}")

    # Test BOTH OLS spread AND simple raw ratio (beta=1.0)
    res_z = sim_pair_zscore(s, cost_log, tr_m, z_win=z_win, z_ent=2.0, z_exit=0.25, z_stop=3.8, max_bars=z_win)
    res_z_te = sim_pair_zscore(s, cost_log, te_m, z_win=z_win, z_ent=2.0, z_exit=0.25, z_stop=3.8, max_bars=z_win)
    print(f"  OLS Z-score (win={z_win}, ent=2.0, ex=0.25, st=3.8):")
    print(f"    TR : WR={res_z['wr']:4.1f}% E[R]={res_z['er']:+.3f} (PF {res_z['pf']:.2f}, sum={res_z['sum_r']:+5.1f}R, t={res_z['t']:+.2f}, n={res_z['n']:3d})")
    print(f"    OOS: WR={res_z_te['wr']:4.1f}% E[R]={res_z_te['er']:+.3f} (PF {res_z_te['pf']:.2f}, sum={res_z_te['sum_r']:+5.1f}R, t={res_z_te['t']:+.2f}, p={res_z_te['p']:.3f}, n={res_z_te['n']:3d})")

    # Also test tighter z_win=48 for faster intraday reversion
    s_ratio = la - lb
    cost_r = (df["spa"].to_numpy(np.float64) / df["ca"].to_numpy(np.float64)) + (
        df["spb"].to_numpy(np.float64) / df["cb"].to_numpy(np.float64)
    )
    rr_tr = sim_pair_zscore(s_ratio, cost_r, tr_m, z_win=72, z_ent=2.0, z_exit=0.25, z_stop=3.8, max_bars=72)
    rr_te = sim_pair_zscore(s_ratio, cost_r, te_m, z_win=72, z_ent=2.0, z_exit=0.25, z_stop=3.8, max_bars=72)
    print(f"  Ratio ln(A/B) (win=72, ent=2.0, ex=0.25, st=3.8):")
    print(f"    TR : WR={rr_tr['wr']:4.1f}% E[R]={rr_tr['er']:+.3f} (PF {rr_tr['pf']:.2f}, sum={rr_tr['sum_r']:+5.1f}R, t={rr_tr['t']:+.2f}, n={rr_tr['n']:3d})")
    print(f"    OOS: WR={rr_te['wr']:4.1f}% E[R]={rr_te['er']:+.3f} (PF {rr_te['pf']:.2f}, sum={rr_te['sum_r']:+5.1f}R, t={rr_te['t']:+.2f}, p={rr_te['p']:.3f}, n={rr_te['n']:3d})")

    return {
        "beta": round(float(beta), 4),
        "corr_tr": round(corr_tr, 3),
        "corr_oos": round(corr_te, 3),
        "adf_tr": round(adf_tr, 2),
        "adf_oos": round(adf_te, 2),
        "half_life_bars": round(hl_tr, 1),
        "vr4_tr": round(vr4_tr, 3),
        "vr4_oos": round(vr4_te, 3),
        "ols_tr": res_z,
        "ols_oos": res_z_te,
        "ratio_tr": rr_tr,
        "ratio_oos": rr_te,
    }


def main():
    out = {}
    out["XAU_XAG_H1"] = run_pair("XAU/XAG", "xau15.csv", 1e-3, "xag15.csv", 1e-3, 60, z_win=120)
    out["XAU_XAG_M15"] = run_pair("XAU/XAG", "xau15.csv", 1e-3, "xag15.csv", 1e-3, 15, z_win=120)
    out["EUR_GJPY_H1"] = run_pair("EUR/GBPJPY", "eurusd_m15.csv", 1e-5, "gjp15.csv", 1e-3, 60, z_win=120)
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
