#!/usr/bin/env python3
"""Download FREE public Binance Spot & Futures BTCUSDT klines with REAL volume & taker buy/sell delta.

No API key required. Saves to manualrenyi_research/data/ (gitignored).
Columns:
  time, open, high, low, close, volume, quote_vol, num_trades,
  taker_buy_vol, taker_sell_vol, delta, delta_ratio, avg_trade_sz
"""
from __future__ import annotations

import json
import time
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
import pandas as pd

OUT_DIR = Path(__file__).resolve().parent / "data"


def fetch_klines(base_url: str, endpoint: str, symbol: str, interval: str,
                 start_iso: str = "2024-01-01T00:00:00Z", limit: int = 1000) -> pd.DataFrame:
    start_ms = int(datetime.fromisoformat(start_iso.replace("Z", "+00:00")).timestamp() * 1000)
    end_ms = int(datetime.now(timezone.utc).timestamp() * 1000)
    rows = []
    cur = start_ms
    while cur < end_ms:
        url = f"{base_url}{endpoint}?symbol={symbol}&interval={interval}&startTime={cur}&limit={limit}"
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=20) as resp:
            batch = json.loads(resp.read().decode("utf-8"))
        if not batch:
            break
        rows.extend(batch)
        last_open = int(batch[-1][0])
        if last_open <= cur or len(batch) < limit:
            break
        cur = last_open + 1
        time.sleep(0.08)

    cols = ["open_time", "open", "high", "low", "close", "volume", "close_time",
            "quote_vol", "num_trades", "taker_buy_vol", "taker_buy_quote", "ignore"]
    df = pd.DataFrame(rows, columns=cols).drop_duplicates(subset=["open_time"]).sort_values("open_time")
    df["time"] = pd.to_datetime(df["open_time"].astype("int64"), unit="ms", utc=True).dt.tz_localize(None)
    for col in ("open", "high", "low", "close", "volume", "quote_vol", "taker_buy_vol", "taker_buy_quote"):
        df[col] = df[col].astype("float64")
    df["num_trades"] = df["num_trades"].astype("int64")
    df["taker_sell_vol"] = (df["volume"] - df["taker_buy_vol"]).clip(lower=0.0)
    df["delta"] = df["taker_buy_vol"] - df["taker_sell_vol"]
    df["delta_ratio"] = df["delta"] / df["volume"].clip(lower=1e-12)
    df["avg_trade_sz"] = df["volume"] / df["num_trades"].clip(lower=1)
    keep = ["time", "open", "high", "low", "close", "volume", "quote_vol",
            "num_trades", "taker_buy_vol", "taker_sell_vol", "delta", "delta_ratio", "avg_trade_sz"]
    return df[keep].reset_index(drop=True)


def main():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    jobs = [
        ("binance_btc_fut_1h.csv", "https://fapi.binance.com", "/fapi/v1/klines", "BTCUSDT", "1h", "2023-01-01T00:00:00Z", 1500),
        ("binance_btc_spot_1h.csv", "https://api.binance.com", "/api/v3/klines", "BTCUSDT", "1h", "2023-01-01T00:00:00Z", 1000),
        ("binance_btc_fut_15m.csv", "https://fapi.binance.com", "/fapi/v1/klines", "BTCUSDT", "15m", "2025-01-01T00:00:00Z", 1500),
    ]
    for fn, base, ep, sym, iv, start, lim in jobs:
        print(f"Fetching {fn} ({sym} {iv} from {start[:10]})...")
        df = fetch_klines(base, ep, sym, iv, start_iso=start, limit=lim)
        path = OUT_DIR / fn
        df.to_csv(path, index=False)
        print(f"  -> {path} | {len(df)} bars | {df['time'].iloc[0]} .. {df['time'].iloc[-1]}")


if __name__ == "__main__":
    main()
