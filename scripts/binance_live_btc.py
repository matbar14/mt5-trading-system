#!/usr/bin/env python3
"""Live FREE Binance Futures+Spot -> MT5 Order-Flow Bridge for BTCUSD (no API key required).

Fetches closed 1h klines every --interval seconds (default 30s) and writes key=value metrics
atomically into MQL5/Files/binance_btc_flow.txt for all detected Wine MT5 terminals:
  - whale_ratio   : avg_trade_sz / EMA100(avg_trade_sz)   [>= 1.20 = institutional flow!]
  - delta6        : 6h mean Futures (buy-sell)/vol
  - delta12       : 12h mean Futures (buy-sell)/vol
  - spot_delta6   : 6h mean Spot (buy-sell)/vol
  - vol_rel       : volume / EMA50(volume)
  - thermo_heat   : 1 if dT_6h > 0 and dV_6h > 0 else 0
  - bar_time_utc  : unix timestamp of latest closed 1h bar
  - updated_utc   : unix timestamp when written

Usage:
  python3 scripts/binance_live_btc.py           # daemon loop every 30s
  python3 scripts/binance_live_btc.py --once    # single fetch & write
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


def compute_metrics() -> dict:
    # Fetch 250 bars (+1 currently open bar at end -> slice [:-1] to use STRICTLY closed bars!)
    fut = get_json("https://fapi.binance.com/fapi/v1/klines?symbol=BTCUSDT&interval=1h&limit=251")
    spt = get_json("https://api.binance.com/api/v3/klines?symbol=BTCUSDT&interval=1h&limit=25")
    fut_c = fut[:-1]
    spt_c = spt[:-1]
    fut_live = fut[-1]
    spt_live = spt[-1]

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
    vol_ema = max(ema_last(vols, 50), 1e-9)
    whale_ratio = ats[-1] / whale_ema
    vol_rel = vols[-1] / vol_ema

    delta6 = sum(dr_f[-6:]) / 6.0
    delta12 = sum(dr_f[-12:]) / 12.0
    spot_delta6 = sum(dr_s[-6:]) / 6.0

    # Live intrabar (currently forming 1h candle — ticks like a real tape!)
    lv_price = float(fut_live[4])
    lv_vol = max(float(fut_live[5]), 1e-9)
    lv_tr = max(int(fut_live[8]), 1)
    lv_tb = float(fut_live[9])
    lv_delta = (2.0 * lv_tb - lv_vol) / lv_vol
    lv_whale = (lv_vol / lv_tr) / whale_ema

    ls_vol = max(float(spt_live[5]), 1e-9)
    ls_tb = float(spt_live[9])
    ls_delta = (2.0 * ls_tb - ls_vol) / ls_vol

    # Thermodynamic heating (6h mean |log return| & volume change)
    log_r = [abs(math.log(max(closes[i], 1e-12) / max(closes[i - 1], 1e-12))) for i in range(1, len(closes))]
    t_now = max(sum(log_r[-6:]) / 6.0, 1e-12)
    t_prev = max(sum(log_r[-12:-6]) / 6.0, 1e-12)
    v_now = max(sum(vols[-6:]) / 6.0, 1e-12)
    v_prev = max(sum(vols[-12:-6]) / 6.0, 1e-12)
    thermo_heat = 1 if (t_now > t_prev and v_now > v_prev) else 0

    bar_time_utc = int(fut_c[-1][0]) // 1000
    updated_utc = int(time.time())
    return {
        "whale_ratio": round(whale_ratio, 4),
        "delta6": round(delta6, 5),
        "delta12": round(delta12, 5),
        "spot_delta6": round(spot_delta6, 5),
        "vol_rel": round(vol_rel, 4),
        "thermo_heat": thermo_heat,
        "bar_close": round(closes[-1], 2),
        "live_whale": round(lv_whale, 4),
        "live_delta": round(lv_delta, 5),
        "live_spot_delta": round(ls_delta, 5),
        "live_vol": round(lv_vol, 1),
        "live_trades": lv_tr,
        "live_price": round(lv_price, 2),
        "bar_time_utc": bar_time_utc,
        "updated_utc": updated_utc,
    }


def write_outputs(metrics: dict) -> int:
    payload = "\n".join(f"{k}={v}" for k, v in metrics.items()) + "\n"
    written = 0
    for root in TERMINAL_ROOTS:
        if not root.parent.exists():
            continue
        root.mkdir(parents=True, exist_ok=True)
        dst = root / "binance_btc_flow.txt"
        tmp = root / "binance_btc_flow.txt.tmp"
        tmp.write_text(payload, encoding="ascii")
        os.replace(tmp, dst)
        written += 1
    return written


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--interval", type=int, default=30)
    args = ap.parse_args()

    while True:
        try:
            m = compute_metrics()
            n_w = write_outputs(m)
            ts = time.strftime("%H:%M:%S")
            print(f"[{ts}] H1 w=x{m['whale_ratio']:.2f} d12={m['delta12']:+.3f} s6={m['spot_delta6']:+.3f} h={m['thermo_heat']} | "
                  f"LIVE w=x{m['live_whale']:.2f} d={m['live_delta']:+.3f} sd={m['live_spot_delta']:+.3f} v={m['live_vol']:.0f} -> {n_w}t",
                  flush=True)
        except Exception as exc:
            print(f"[ERR] {exc}", file=sys.stderr, flush=True)
        if args.once:
            break
        time.sleep(max(5, args.interval))


if __name__ == "__main__":
    main()
