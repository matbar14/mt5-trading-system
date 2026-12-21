#!/usr/bin/env python3
"""Independent Lookahead & Cost Audit of дороботка/ Correlation Research v1.

Directly tests the exact bug found in test_leader_gates.py lines 119-127:
  BUGGY: st_min = np.r_[st_min[0], st_min[:-1]]   # shifts by 1 MINUTE, NOT 1 M15 bar -> 1..14 min LOOKAHEAD!
  FIXED: pos15_min = get_indexer(...) - 1          # shifts by 1 FULL CLOSED M15 bar (matches EA shift=1!)

Also audits:
  - Overlapping vs NON-OVERLAPPING (cooldown=60m) trades
  - 0% fee (report assumption) vs realistic 0.06% / 0.12% round-trip cost
  - XRP/BTC z240 ratio reversion with 0% vs 0.08% / 0.16% round-trip cost (2 legs!)
Downloads ~60 days of fresh 1m Binance Futures data (BTCUSDT, ETHUSDT, XRPUSDT) into /tmp.
"""
from __future__ import annotations

import json
import math
import time
import urllib.request
from datetime import datetime, timezone, timedelta
from pathlib import Path
import numpy as np
import pandas as pd
from scipy.stats import ttest_1samp


def fetch_1m(symbol: str, days: int = 45) -> pd.DataFrame:
    end_ms = int(datetime.now(timezone.utc).timestamp() * 1000)
    start_ms = int((datetime.now(timezone.utc) - timedelta(days=days)).timestamp() * 1000)
    rows = []
    cur = start_ms
    while cur < end_ms:
        url = f"https://fapi.binance.com/fapi/v1/klines?symbol={symbol}&interval=1m&startTime={cur}&limit=1500"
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
    }).set_index("time")
    return out


def wilder_atr(h, l, c, period=14):
    n = len(c)
    tr = np.zeros(n)
    tr[0] = h[0] - l[0]
    pc = c[:-1]
    tr[1:] = np.maximum.reduce([h[1:] - l[1:], np.abs(h[1:] - pc), np.abs(l[1:] - pc)])
    atr = np.zeros(n)
    s = 0.0
    for i in range(n):
        if i < period:
            s += tr[i]
            atr[i] = s / (i + 1)
        else:
            atr[i] = (atr[i - 1] * (period - 1) + tr[i]) / period
    return atr


def supertrend_dir(h, l, c, atr, mult=4.5, period=14):
    n = len(c)
    hl = 0.5 * (h + l)
    ru, rl = hl + mult * atr, hl - mult * atr
    st_dir = np.ones(n, dtype=np.int8)
    u, lo, d = ru[0], rl[0], 1
    for i in range(n):
        if i < period:
            u, lo, d = ru[i], rl[i], (1 if c[i] >= hl[i] else -1)
        else:
            pu, pl, pd_ = u, lo, d
            u = min(ru[i], pu) if c[i - 1] <= pu else ru[i]
            lo = max(rl[i], pl) if c[i - 1] >= pl else rl[i]
            if pd_ == 1 and c[i] < lo:
                d = -1
            elif pd_ == -1 and c[i] > u:
                d = 1
        st_dir[i] = d
    return st_dir


def stats(arr: np.ndarray) -> str:
    arr = arr[np.isfinite(arr)]
    if len(arr) < 5:
        return f"n={len(arr):4d} (too few)"
    wins, losses = arr[arr > 0], arr[arr <= 0]
    pf = float(wins.sum() / abs(losses.sum())) if losses.size and abs(losses.sum()) > 1e-12 else 9.99
    t_s, p_v = ttest_1samp(arr, 0.0)
    return f"n={len(arr):4d} | WR={((arr>0).mean()*100):4.1f}% | E[R]={arr.mean():+.3f} | PF={pf:.2f} | sum={arr.sum():+6.1f}R | t={t_s:+.2f} (p={p_v:.3f})"


def non_overlapping(mask: np.ndarray, vals: np.ndarray, hold: int) -> np.ndarray:
    out = []
    i = 0
    n = len(mask)
    while i < n:
        if mask[i] and np.isfinite(vals[i]):
            out.append(float(vals[i]))
            i += hold
        else:
            i += 1
    return np.asarray(out, dtype=np.float64)


def main():
    print("Downloading 14 days of fresh 1m Binance Futures (BTCUSDT, ETHUSDT, XRPUSDT)...", flush=True)
    btc = fetch_1m("BTCUSDT", 14)
    print(f"  BTC: {len(btc)} bars", flush=True)
    eth = fetch_1m("ETHUSDT", 14)
    print(f"  ETH: {len(eth)} bars", flush=True)
    xrp = fetch_1m("XRPUSDT", 14)
    print(f"  XRP: {len(xrp)} bars", flush=True)
    idx = btc.index.intersection(eth.index).intersection(xrp.index)
    btc, eth, xrp = btc.reindex(idx), eth.reindex(idx), xrp.reindex(idx)
    print(f"Common 1m bars: {len(idx)} ({idx[0]} .. {idx[-1]})")

    # Leader 5m impulse z-score (rolling 24h = 1440m, shifted 1 bar — causal)
    c_b = btc["close"].to_numpy(np.float64)
    r5 = np.full(len(idx), np.nan)
    r5[5:] = np.log(c_b[5:] / c_b[:-5])
    sig5 = pd.Series(r5).rolling(1440, min_periods=240).std(ddof=0).shift(1).to_numpy(np.float64)
    z_l = r5 / np.maximum(sig5, 1e-12)
    sig = np.abs(z_l) >= 3.0
    side = np.sign(z_l)

    for fname, fdf in [("ETH", eth), ("XRP", xrp)]:
        o_f = fdf["open"].to_numpy(np.float64)
        h_f = fdf["high"].to_numpy(np.float64)
        l_f = fdf["low"].to_numpy(np.float64)
        c_f = fdf["close"].to_numpy(np.float64)
        atr1 = wilder_atr(h_f, l_f, c_f, 14)

        hold = 60
        n = len(idx)
        entry = np.full(n, np.nan); entry[:-1] = o_f[1:]
        exit_ = np.full(n, np.nan); exit_[: n - hold] = c_f[hold:]
        pnl_0 = side * (exit_ - entry) / np.maximum(atr1, 1e-12)
        # Cost in 1m-ATR units (0.06% cheap taker / 0.12% standard CFD/taker)
        pnl_06 = pnl_0 - (0.0006 * entry) / np.maximum(atr1, 1e-12)
        pnl_12 = pnl_0 - (0.0012 * entry) / np.maximum(atr1, 1e-12)

        # M15 SuperTrend(14, 4.5)
        d15 = fdf.resample("15min").agg({"open": "first", "high": "max", "low": "min", "close": "last"}).dropna()
        atr15 = wilder_atr(d15["high"].to_numpy(), d15["low"].to_numpy(), d15["close"].to_numpy(), 14)
        st15 = supertrend_dir(d15["high"].to_numpy(), d15["low"].to_numpy(), d15["close"].to_numpy(), atr15, 4.5, 14)

        pos15 = d15.index.get_indexer(idx.floor("15min"), method="ffill")
        # 1) EXACT BUGGY VERSION from дороботка/test_leader_gates.py (shifts 1 minute = STILL INTRAPERIOD LOOKAHEAD!)
        st_buggy = st15[pos15]
        st_buggy = np.r_[st_buggy[0], st_buggy[:-1]]
        # 2) FIXED CAUSAL VERSION (shifts 1 FULL M15 bar = matches ManualCorrelationAdvisor.mq5 shift=1!)
        pos15_closed = np.maximum(pos15 - 1, 0)
        st_fixed = st15[pos15_closed]

        print(f"\n==================== AUDIT: BTC -> {fname} (X=3.0, H=60m, ST M15x4.5) ====================")
        print(f"  [Base, NO ST, 0% fee, overlapping]      : {stats(pnl_0[sig])}")
        print(f"  [A. BUGGY ST (14m lookahead!), 0% fee]  : {stats(pnl_0[sig & (st_buggy == side)])}")
        print(f"  [B. FIXED ST (0 lookahead), 0% fee]     : {stats(pnl_0[sig & (st_fixed == side)])}")
        print(f"  [C. FIXED ST, NON-OVERLAP 60m, 0% fee]  : {stats(non_overlapping(sig & (st_fixed == side), pnl_0, 60))}")
        print(f"  [D. FIXED ST, NON-OVERLAP, 0.06% fee]   : {stats(non_overlapping(sig & (st_fixed == side), pnl_06, 60))}")
        print(f"  [E. FIXED ST, NON-OVERLAP, 0.12% fee]   : {stats(non_overlapping(sig & (st_fixed == side), pnl_12, 60))}")

    # --- Audit Phase D: XRP/BTC z240 ratio reversion WITH real round-trip costs (2 legs!) ---
    s = np.log(xrp["close"].to_numpy(np.float64) / btc["close"].to_numpy(np.float64))
    z_win, z_ent, z_exit, z_stop, max_b = 240, 2.0, 0.25, 3.8, 240
    mu = pd.Series(s).rolling(z_win, min_periods=z_win).mean().to_numpy()
    sd = np.maximum(pd.Series(s).rolling(z_win, min_periods=z_win).std(ddof=0).to_numpy(), 1e-12)
    z = (s - mu) / sd
    print(f"\n==================== AUDIT: XRP/BTC z240 Ratio Reversion (med sd={np.nanmedian(sd)*100:.3f}%) ====================")
    for cost_rt in (0.0, 0.0008, 0.0016):
        rs = []
        i = z_win + 1
        n = len(s)
        while i < n - 2:
            if np.isfinite(z[i]) and z_ent <= abs(z[i]) < z_stop:
                sd_side = -1 if z[i] > 0 else 1
                s0 = s[i]
                ru = max((z_stop - z_ent) * sd[i], 1e-9)
                j_end = min(n - 1, i + max_b)
                pnl = None
                for j in range(i + 1, j_end + 1):
                    if (sd_side > 0 and z[j] >= -z_exit) or (sd_side < 0 and z[j] <= z_exit) or \
                       (sd_side > 0 and z[j] <= -z_stop) or (sd_side < 0 and z[j] >= z_stop):
                        pnl = (sd_side * (s[j] - s0) - cost_rt) / ru
                        i = j
                        break
                if pnl is None:
                    pnl = (sd_side * (s[j_end] - s0) - cost_rt) / ru
                    i = j_end
                rs.append(float(pnl))
            i += 1
        print(f"  [cost_rt={cost_rt*100:.2f}% (2 legs)] : {stats(np.asarray(rs))}")


if __name__ == "__main__":
    main()
