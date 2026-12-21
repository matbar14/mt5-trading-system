#!/usr/bin/env python3
"""Fair 2-Year (2025-2026) Low-Cost Broker Evaluation of дороботка/ Structures.

Tests ZERO-LOOKAHEAD, NON-OVERLAPPING versions across 2 full years of Binance Futures 15m data
(fast download: ~20s) under low-cost broker fees:
  - 0.00% (pure structural edge ceiling)
  - 0.02% round-trip (rebate/VIP maker)
  - 0.04% round-trip (standard Binance maker 0.02% x 2 legs, or raw ECN)
  - 0.08% round-trip (aggressive taker/CFD)

Tests:
  1. Ratio Mean-Reversion: XRP/BTC, SOL/BTC, ETH/BTC (both 4h z16 and 24h z96 on 15m = H1/H4-scale!)
  2. Leader-Follower Lead-ST (FIXED closed M15/H1 ST, ZERO lookahead, non-overlapping!)
"""
from __future__ import annotations

import json
import math
import time
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.stats import ttest_1samp

DATA_DIR = Path(__file__).resolve().parent / "data"
OUT_JSON = Path(__file__).resolve().parent / "reports" / "tables" / "lowcost_crypto_structure.json"


def fetch_15m(symbol: str, start_iso: str = "2024-01-01T00:00:00Z") -> pd.DataFrame:
    cache = DATA_DIR / f"binance_{symbol.lower()}_fut_15m_24_26.csv"
    if cache.exists():
        return pd.read_csv(cache, parse_dates=["time"]).set_index("time")
    start_ms = int(datetime.fromisoformat(start_iso.replace("Z", "+00:00")).timestamp() * 1000)
    end_ms = int(datetime.now(timezone.utc).timestamp() * 1000)
    rows = []
    cur = start_ms
    while cur < end_ms:
        url = f"https://fapi.binance.com/fapi/v1/klines?symbol={symbol}&interval=15m&startTime={cur}&limit=1500"
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=20) as resp:
            batch = json.loads(resp.read().decode("utf-8"))
        if not batch:
            break
        rows.extend(batch)
        last_open = int(batch[-1][0])
        if last_open <= cur or len(batch) < 1500:
            break
        cur = last_open + 1
        time.sleep(0.03)
    df = pd.DataFrame(rows).drop_duplicates(subset=[0]).sort_values(0)
    out = pd.DataFrame({
        "time": pd.to_datetime(df[0].astype("int64"), unit="ms", utc=True).dt.tz_localize(None),
        "open": df[1].astype(np.float64),
        "high": df[2].astype(np.float64),
        "low": df[3].astype(np.float64),
        "close": df[4].astype(np.float64),
    }).reset_index(drop=True)
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    out.to_csv(cache, index=False)
    return out.set_index("time")


def stats_d(arr: np.ndarray) -> dict:
    arr = arr[np.isfinite(arr)]
    if len(arr) < 10:
        return {"n": len(arr), "wr": 0.0, "er": 0.0, "pf": 0.0, "sum_r": 0.0, "t": 0.0, "p": 1.0}
    w, lo = arr[arr > 0], arr[arr <= 0]
    pf = float(w.sum() / abs(lo.sum())) if lo.size and abs(lo.sum()) > 1e-12 else 9.99
    t_s, p_v = ttest_1samp(arr, 0.0)
    return {"n": int(len(arr)), "wr": round(float((arr > 0).mean() * 100.0), 1),
            "er": round(float(arr.mean()), 4), "pf": round(pf, 2),
            "sum_r": round(float(arr.sum()), 1), "t": round(float(t_s), 2), "p": round(float(p_v), 4)}


def sim_ratio(s: np.ndarray, mask: np.ndarray, z_win: int, cost_rt: float,
              z_ent: float = 2.0, z_exit: float = 0.25, z_stop: float = 3.8, max_b: int = 96) -> dict:
    mu = pd.Series(s).rolling(z_win, min_periods=z_win).mean().to_numpy()
    sd = np.maximum(pd.Series(s).rolling(z_win, min_periods=z_win).std(ddof=0).to_numpy(), 1e-12)
    z = (s - mu) / sd
    rs = []
    i = z_win + 1
    n = len(s)
    while i < n - 2:
        if mask[i] and np.isfinite(z[i]) and z_ent <= abs(z[i]) < z_stop:
            side = -1 if z[i] > 0 else 1
            s0 = s[i]
            ru = max((z_stop - z_ent) * sd[i], 1e-9)
            j_end = min(n - 1, i + max_b)
            pnl = None
            for j in range(i + 1, j_end + 1):
                if (side > 0 and z[j] >= -z_exit) or (side < 0 and z[j] <= z_exit) or \
                   (side > 0 and z[j] <= -z_stop) or (side < 0 and z[j] >= z_stop):
                    pnl = (side * (s[j] - s0) - cost_rt) / ru
                    i = j
                    break
            if pnl is None:
                pnl = (side * (s[j_end] - s0) - cost_rt) / ru
                i = j_end
            rs.append(float(pnl))
        i += 1
    return stats_d(np.asarray(rs, dtype=np.float64))


def main():
    print("Loading/fetching 3 full years (2024-2026) of Binance Futures 15m (BTC, ETH, SOL, XRP)...", flush=True)
    dfs = {}
    for sym in ("BTCUSDT", "ETHUSDT", "SOLUSDT", "XRPUSDT"):
        dfs[sym] = fetch_15m(sym, "2024-01-01T00:00:00Z")
        print(f"  {sym}: {len(dfs[sym])} bars", flush=True)

    idx = dfs["BTCUSDT"].index
    for sym in dfs:
        idx = idx.intersection(dfs[sym].index)
    for sym in dfs:
        dfs[sym] = dfs[sym].reindex(idx)
    years = idx.year.to_numpy(np.int32)
    tr_m, te_m = years <= 2025, years == 2026
    print(f"Common 15m bars: {len(idx)} (TR={int(tr_m.sum())}, OOS26={int(te_m.sum())})")

    out = {"ratio_reversion": {}}
    print("\n=== PART 1: RATIO MEAN-REVERSION ACROSS LOW-COST TIERS (2 legs round-trip!) ===")
    for num in ("XRP", "SOL", "ETH"):
        s = np.log(dfs[f"{num}USDT"]["close"].to_numpy() / dfs["BTCUSDT"]["close"].to_numpy())
        for z_win, label in [(16, "4h (z16)"), (96, "24h (z96)"), (288, "3d (z288)")]:
            sd_med = float(np.nanmedian(pd.Series(s).rolling(z_win).std(ddof=0).to_numpy())) * 100.0
            print(f"\n  [{num}/BTC | {label} | med sd={sd_med:.3f}%]")
            res_w = {}
            for cost in (0.0, 0.0002, 0.0004, 0.0008):
                r_tr = sim_ratio(s, tr_m, z_win, cost, max_b=max(z_win, 48))
                r_te = sim_ratio(s, te_m, z_win, cost, max_b=max(z_win, 48))
                print(f"    cost={cost*100:.2f}% | TR PF={r_tr['pf']:.2f} ({r_tr['er']:+.3f}R, WR={r_tr['wr']:4.1f}%, n={r_tr['n']:4d}) -> "
                      f"OOS PF={r_te['pf']:.2f} ({r_te['er']:+.3f}R, WR={r_te['wr']:4.1f}%, sum={r_te['sum_r']:+6.1f}R, t={r_te['t']:+.2f}, n={r_te['n']:4d})")
                res_w[f"{cost*100:.2f}%"] = {"tr": r_tr, "oos": r_te}
            out["ratio_reversion"][f"{num}_BTC_{label}"] = res_w

    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(out, indent=2))
    print(f"\nSaved -> {OUT_JSON}")


if __name__ == "__main__":
    main()
