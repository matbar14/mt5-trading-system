#!/usr/bin/env python3
"""Live FREE Binance Multi-Crypto (BTC/ETH/SOL/XRP) -> MT5 Order-Flow Bridge (no API key required).

Writes MQL5/Files/binance_multi_flow.csv atomically every --interval seconds (default 15s)
for all detected Wine MT5 terminals.
Columns:
  sym,whale_h1,delta12_h1,spot6_h1,heat_h1,whale_live,delta_live,updated_utc
"""
from __future__ import annotations

import argparse
import json
import math
import os
import sys
import time
import urllib.request
from pathlib import Path

COINS = [("BTC", "BTCUSDT"), ("ETH", "ETHUSDT"), ("SOL", "SOLUSDT"), ("XRP", "XRPUSDT")]

TERMINAL_ROOTS = [
    Path("/home/asm/.mt5/drive_c/Program Files/MetaTrader 5/MQL5/Files"),
    Path("/home/asm/.mt5exn/drive_c/Program Files/MetaTrader 5/MQL5/Files"),
    Path("/home/asm/.mt5dev/drive_c/Program Files/MetaTrader 5/MQL5/Files"),
]


def get_json(url: str) -> list:
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=12) as resp:
        return json.loads(resp.read().decode("utf-8"))


def ema_last(vals: list[float], period: int) -> float:
    a = 2.0 / (period + 1.0)
    e = vals[0]
    for v in vals[1:]:
        e = e * (1.0 - a) + v * a
    return e


def fetch_coin(short: str, pair: str) -> str:
    fut = get_json(f"https://fapi.binance.com/fapi/v1/klines?symbol={pair}&interval=1h&limit=251")
    spt = get_json(f"https://api.binance.com/api/v3/klines?symbol={pair}&interval=1h&limit=25")
    fut_c, fut_lv = fut[:-1], fut[-1]
    spt_c = spt[:-1]

    closes = [float(b[4]) for b in fut_c]
    vols = [max(float(b[5]), 1e-9) for b in fut_c]
    trades = [max(int(b[8]), 1) for b in fut_c]
    tbuy = [float(b[9]) for b in fut_c]
    dr_f = [(2.0 * tb - v) / v for tb, v in zip(tbuy, vols)]
    ats = [v / tr for v, tr in zip(vols, trades)]

    s_vols = [max(float(b[5]), 1e-9) for b in spt_c]
    s_tbuy = [float(b[9]) for b in spt_c]
    dr_s = [(2.0 * tb - v) / v for tb, v in zip(s_tbuy, s_vols)]

    whale_ema = max(ema_last(ats, 100), 1e-12)
    whale_h1 = ats[-1] / whale_ema
    d12_h1 = sum(dr_f[-12:]) / 12.0
    s6_h1 = sum(dr_s[-6:]) / 6.0

    log_r = [abs(math.log(max(closes[i], 1e-12) / max(closes[i - 1], 1e-12))) for i in range(1, len(closes))]
    t_now, t_prev = sum(log_r[-6:]) / 6.0, max(sum(log_r[-12:-6]) / 6.0, 1e-12)
    v_now, v_prev = sum(vols[-6:]) / 6.0, max(sum(vols[-12:-6]) / 6.0, 1e-12)
    heat = 1 if (t_now > t_prev and v_now > v_prev) else 0

    lv_vol = max(float(fut_lv[5]), 1e-9)
    lv_tr = max(int(fut_lv[8]), 1)
    lv_tb = float(fut_lv[9])
    lv_whale = (lv_vol / lv_tr) / whale_ema
    lv_delta = (2.0 * lv_tb - lv_vol) / lv_vol

    return f"{short},{whale_h1:.4f},{d12_h1:+.5f},{s6_h1:+.5f},{heat},{lv_whale:.4f},{lv_delta:+.5f},{int(time.time())}"


def write_all(lines: list[str]) -> int:
    payload = "sym,whale_h1,delta12_h1,spot6_h1,heat_h1,whale_live,delta_live,updated_utc\n" + "\n".join(lines) + "\n"
    n = 0
    for root in TERMINAL_ROOTS:
        if not root.parent.exists():
            continue
        root.mkdir(parents=True, exist_ok=True)
        dst = root / "binance_multi_flow.csv"
        tmp = root / "binance_multi_flow.csv.tmp"
        tmp.write_text(payload, encoding="ascii")
        os.replace(tmp, dst)
        n += 1
    return n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--interval", type=int, default=15)
    args = ap.parse_args()

    while True:
        try:
            lines = [fetch_coin(sh, pair) for sh, pair in COINS]
            n_w = write_all(lines)
            ts = time.strftime("%H:%M:%S")
            summary = " | ".join(
                f"{ln.split(',')[0]}:x{float(ln.split(',')[1]):.2f}(lv x{float(ln.split(',')[5]):.2f},{float(ln.split(',')[6]):+.2f})"
                for ln in lines
            )
            print(f"[{ts}] {summary} -> {n_w}t", flush=True)
        except Exception as exc:
            print(f"[ERR] {exc}", file=sys.stderr, flush=True)
        if args.once:
            break
        time.sleep(max(10, args.interval))


if __name__ == "__main__":
    main()
