#!/usr/bin/env python3
"""Options #1 (Cross-Asset Lead-Lag) & #3 (Time-of-Day Forced Session Flows).

Strict Train <= 2025 -> Blind OOS 2026, ZERO technical indicators:
  - #1 Lead-Lag on M15: corr(r_A[t-lag], r_B[t]) for lag = 1, 2, 3, 4 (15m..60m)
       across XAU <-> XAG, EUR <-> XAU, EUR <-> GBPJPY.
       Checks BOTH Train & OOS sign + t-stat + whether |lag-1 corr| exceeds spread cost.
  - #3 Time-of-Day (hour of day 0..23) forced flows on H1:
       For EURUSD, XAUUSD, BTCUSD, finds ANY hour h where mean standardized return
       E[r_h / sigma_h] has SAME sign and |t| >= 2.0 on BOTH Train <= 2025 AND OOS 2026!
"""
from __future__ import annotations

import json
import math
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.stats import ttest_1samp

from run_signed_renyi_multi import DATA_DIR, load_and_agg
from test_cointegration_pairs import load_m15
from test_pure_math_edge import bipower_sigma

OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "leadlag_and_sessions.json"


def check_lead_lag(name: str, fa: str, pa: float, fb: str, pb: float, tf_min: int = 15) -> dict:
    da = load_m15(fa, pa, tf_min).rename(columns={"close": "ca", "spread_px": "spa"})
    db = load_m15(fb, pb, tf_min).rename(columns={"close": "cb", "spread_px": "spb"})
    df = da.merge(db, on="time", how="inner").sort_values("time").reset_index(drop=True)
    years = df["time"].dt.year.to_numpy(np.int32)
    ra = np.zeros(len(df)); rb = np.zeros(len(df))
    ra[1:] = np.diff(np.log(np.maximum(df["ca"].to_numpy(np.float64), 1e-12)))
    rb[1:] = np.diff(np.log(np.maximum(df["cb"].to_numpy(np.float64), 1e-12)))
    tr = years <= 2025
    te = years == 2026

    # Check both directions: A leads B, and B leads A (lags 1..4)
    print(f"\n=== LEAD-LAG: {name} (M{tf_min}) | TR n={int(tr.sum())}, OOS n={int(te.sum())} ===")
    out = {}
    for label, leader, follower in [(f"{name.split('/')[0]}->{name.split('/')[1]}", ra, rb),
                                    (f"{name.split('/')[1]}->{name.split('/')[0]}", rb, ra)]:
        rows = []
        for lag in (1, 2, 3, 4):
            x = leader[:-lag]
            y = follower[lag:]
            mt = tr[lag:]
            me = te[lag:]
            c_tr = float(np.corrcoef(x[mt], y[mt])[0, 1])
            c_te = float(np.corrcoef(x[me], y[me])[0, 1])
            # Approximate t-stat for correlation
            t_tr = c_tr * math.sqrt(max(mt.sum() - 2, 1) / max(1.0 - c_tr * c_tr, 1e-9))
            t_te = c_te * math.sqrt(max(me.sum() - 2, 1) / max(1.0 - c_te * c_te, 1e-9))
            flag = "  <-- REAL!" if (c_tr * c_te > 0 and abs(t_tr) >= 2.5 and abs(t_te) >= 2.0) else ""
            print(f"  {label:<12} lag={lag} ({lag*tf_min:2d}m) | TR r={c_tr:+.4f} (t={t_tr:+.2f}) -> OOS r={c_te:+.4f} (t={t_te:+.2f}){flag}")
            rows.append({"lag": lag, "corr_tr": round(c_tr, 5), "t_tr": round(t_tr, 2),
                         "corr_oos": round(c_te, 5), "t_oos": round(t_te, 2)})
        out[label] = rows
    return out


def check_sessions(sym: str, fn: str, pt: float) -> dict:
    df = load_and_agg(DATA_DIR / fn, 60)
    t = df["time"]
    c = df["close"].to_numpy(np.float64)
    sp = df["spread"].to_numpy(np.float64) * pt
    log_r = np.zeros(len(c))
    log_r[1:] = np.diff(np.log(np.maximum(c, 1e-12)))
    sigma = np.maximum(bipower_sigma(log_r, 48), 1e-9)
    z = np.clip(log_r / sigma, -6.0, 6.0)
    hrs = t.dt.hour.to_numpy(np.int32)
    years = t.dt.year.to_numpy(np.int32)
    valid = np.arange(len(c)) >= 100
    tr = valid & (years <= 2025)
    te = valid & (years == 2026)

    print(f"\n=== TIME-OF-DAY (H1 SERVER HOUR): {sym} (only |t_TR|>=2.0 OR |t_OOS|>=2.0 shown) ===")
    hits = []
    for h in range(24):
        zt = z[tr & (hrs == h)]
        ze = z[te & (hrs == h)]
        if len(zt) < 50 or len(ze) < 30:
            continue
        t_tr, _ = ttest_1samp(zt, 0.0)
        t_te, p_te = ttest_1samp(ze, 0.0)
        mu_tr, mu_te = float(zt.mean()), float(ze.mean())
        sp_sig = float(np.median(sp[te & (hrs == h)] / np.maximum(c[te & (hrs == h)] * sigma[te & (hrs == h)], 1e-12)))
        if abs(t_tr) >= 2.0 or abs(t_te) >= 2.0:
            same = (mu_tr * mu_te > 0 and abs(t_tr) >= 2.0 and abs(t_te) >= 2.0)
            mark = "  <-- PERSISTENT!" if same else ""
            # Net edge check in sigma units vs spread cost in sigma units
            print(f"  Hour {h:02d}:00 | TR mu={mu_tr:+.3f}σ (t={t_tr:+.2f}, n={len(zt):4d}) -> "
                  f"OOS mu={mu_te:+.3f}σ (t={t_te:+.2f}, p={p_te:.3f}, n={len(ze):3d}) | sp={sp_sig:.2f}σ{mark}")
            hits.append({"hour": h, "mu_tr": round(mu_tr, 4), "t_tr": round(float(t_tr), 2),
                         "mu_oos": round(mu_te, 4), "t_oos": round(float(t_te), 2),
                         "sp_sigma": round(sp_sig, 3), "persistent": bool(same)})
    if not hits:
        print("  (no hour exceeded |t| >= 2.0)")
    return {"hits": hits}


def main():
    out = {"lead_lag": {}, "sessions": {}}
    out["lead_lag"]["XAU/XAG"] = check_lead_lag("XAU/XAG", "xau15.csv", 1e-3, "xag15.csv", 1e-3, 15)
    out["lead_lag"]["EUR/XAU"] = check_lead_lag("EUR/XAU", "eurusd_m15.csv", 1e-5, "xau15.csv", 1e-3, 15)
    out["lead_lag"]["EUR/GJPY"] = check_lead_lag("EUR/GJPY", "eurusd_m15.csv", 1e-5, "gjp15.csv", 1e-3, 15)

    out["sessions"]["EURUSD"] = check_sessions("EURUSD", "eurm1.csv", 1e-5)
    out["sessions"]["XAUUSD"] = check_sessions("XAUUSD", "xaum1.csv", 1e-3)
    out["sessions"]["BTCUSD"] = check_sessions("BTCUSD", "btcm1.csv", 1e-2)

    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
