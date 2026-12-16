#!/usr/bin/env python3
"""Hybrid Exchange Orderflow Sidecar (Binance Futures/Spot -> MT5 Common/Files & HTTP).

Provides the "richer information field" missing from FX/CFD brokers:
  - Live L2 Order Book Imbalance (OBI top-5 & top-20)
  - Real Trade Tape Delta / CVD (1m, 5m, 15m rolling taker buy - sell volume)
  - Liquidation cascades (Binance Futures forceOrder)
  - Real Exchange Volume Profile (15m/60m POC, VAH, VAL, log-normal zPrice)
  - Historical kline+taker-delta exporter for MT5 Strategy Tester backtests

Usage:
  python3 research/exchange_orderflow.py --download-history --symbol BTCUSDT --days 180
  python3 research/exchange_orderflow.py --download-history --symbol EURUSDT --market spot --days 180
  python3 research/exchange_orderflow.py --live --symbols BTCUSDT,ETHUSDT --port 8788
"""
from __future__ import annotations

import argparse
import asyncio
import csv
import datetime as dt
import json
import math
import threading
import time
import urllib.request
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import websockets

COMMON_DIRS = [
    Path.home() / ".mt5/drive_c/users/asm/AppData/Roaming/MetaQuotes/Terminal/Common/Files",
    Path.home() / ".mt5dev/drive_c/users/asm/AppData/Roaming/MetaQuotes/Terminal/Common/Files",
]

FUTURES_REST = "https://fapi.binance.com/fapi/v1/klines"
SPOT_REST = "https://api.binance.com/api/v3/klines"
FUTURES_WS = "wss://fstream.binance.com/stream?streams="
SPOT_WS = "wss://stream.binance.com/stream?streams="
USER_AGENT = "Mozilla/5.0 MicroProfileFVG/1.0"


class SymbolOrderflowState:
    """Thread-safe real-time orderbook, trade-delta (CVD), and profile tracker."""

    def __init__(self, symbol: str, bin_step: float) -> None:
        self.symbol = symbol.upper()
        self.bin_step = bin_step
        self.lock = threading.Lock()
        self.best_bid = 0.0
        self.best_ask = 0.0
        self.obi_5 = 0.0
        self.obi_20 = 0.0
        self.trades: deque[tuple[float, float, float]] = deque(maxlen=40000)  # (ts, price, signed_qty)
        self.liqs: deque[tuple[float, float, int]] = deque(maxlen=2000)     # (ts, usd, dir)
        self.last_update = 0.0

    def on_depth(self, bids: list, asks: list) -> None:
        if not bids or not asks:
            return
        b5 = sum(float(x[1]) for x in bids[:5])
        a5 = sum(float(x[1]) for x in asks[:5])
        b20 = sum(float(x[1]) for x in bids[:20])
        a20 = sum(float(x[1]) for x in asks[:20])
        with self.lock:
            self.best_bid = float(bids[0][0])
            self.best_ask = float(asks[0][0])
            self.obi_5 = (b5 - a5) / (b5 + a5) if (b5 + a5) > 0 else 0.0
            self.obi_20 = (b20 - a20) / (b20 + a20) if (b20 + a20) > 0 else 0.0
            self.last_update = time.time()

    def on_agg_trade(self, price: float, qty: float, is_buyer_maker: bool, ts_sec: float) -> None:
        # is_buyer_maker=True means seller hit bid (aggressive SELL -> negative delta)
        signed = -qty if is_buyer_maker else qty
        with self.lock:
            self.trades.append((ts_sec, price, signed))
            self.last_update = time.time()

    def on_liquidation(self, side: str, price: float, qty: float, ts_sec: float) -> None:
        # side="SELL" -> longs liquidated (-1); side="BUY" -> shorts liquidated (+1)
        direction = -1 if side.upper() == "SELL" else 1
        with self.lock:
            self.liqs.append((ts_sec, price * qty, direction))

    def snapshot(self) -> dict:
        now = time.time()
        with self.lock:
            # Prune > 60m trades
            cutoff_60m = now - 3600.0
            while self.trades and self.trades[0][0] < cutoff_60m:
                self.trades.popleft()
            while self.liqs and self.liqs[0][0] < now - 300.0:
                self.liqs.popleft()

            cvd_1m = sum(q for t, _, q in self.trades if t >= now - 60.0)
            cvd_5m = sum(q for t, _, q in self.trades if t >= now - 300.0)
            cvd_15m = sum(q for t, _, q in self.trades if t >= now - 900.0)
            vol_5m = sum(abs(q) for t, _, q in self.trades if t >= now - 300.0)
            liq_long_1m = sum(usd for t, usd, d in self.liqs if t >= now - 60.0 and d < 0)
            liq_short_1m = sum(usd for t, usd, d in self.liqs if t >= now - 60.0 and d > 0)

            poc, z_price = self._micro_profile_15m(now)
            spread = max(0.0, self.best_ask - self.best_bid) if (self.best_bid > 0 and self.best_ask > 0) else 0.0
            return {
                "symbol": self.symbol,
                "time_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y.%m.%d %H:%M:%S"),
                "bid": self.best_bid,
                "ask": self.best_ask,
                "spread": spread,
                "obi_5": round(self.obi_5, 4),
                "obi_20": round(self.obi_20, 4),
                "cvd_1m": round(cvd_1m, 4),
                "cvd_5m": round(cvd_5m, 4),
                "cvd_15m": round(cvd_15m, 4),
                "vol_5m": round(vol_5m, 4),
                "liq_long_1m_usd": round(liq_long_1m, 2),
                "liq_short_1m_usd": round(liq_short_1m, 2),
                "poc_15m": poc,
                "z_price_15m": round(z_price, 3),
            }

    def _micro_profile_15m(self, now: float) -> tuple[float, float]:
        bins: dict[int, float] = {}
        cutoff = now - 900.0
        for t, p, q in self.trades:
            if t >= cutoff and p > 0:
                idx = int(math.floor(p / self.bin_step))
                bins[idx] = bins.get(idx, 0.0) + abs(q)
        if not bins:
            return (0.0, 0.0)
        poc_idx = max(bins, key=lambda k: bins[k])
        poc = (poc_idx + 0.5) * self.bin_step
        sum_v = sum(bins.values())
        if sum_v <= 0 or poc <= 0:
            return (poc, 0.0)
        mu = sum(v * math.log(((idx + 0.5) * self.bin_step) / poc) for idx, v in bins.items()) / sum_v
        var = sum(v * (math.log(((idx + 0.5) * self.bin_step) / poc) - mu) ** 2 for idx, v in bins.items()) / sum_v
        sig = math.sqrt(max(0.0, var))
        cur = (self.best_bid + self.best_ask) * 0.5 if self.best_bid > 0 else poc
        z = (math.log(cur / poc) - mu) / sig if sig > 1e-8 and cur > 0 else 0.0
        return (round(poc, 6), z)


def download_klines_with_delta(symbol: str, market: str, interval: str, days: int) -> Path:
    base_url = FUTURES_REST if market == "futures" else SPOT_REST
    end_ms = int(time.time() * 1000)
    start_ms = end_ms - days * 86400 * 1000
    rows: list[tuple] = []
    cur_start = start_ms

    while cur_start < end_ms:
        url = f"{base_url}?symbol={symbol.upper()}&interval={interval}&startTime={cur_start}&limit=1000"
        req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(req, timeout=12) as resp:
            batch = json.loads(resp.read().decode("utf-8"))
        if not batch:
            break
        for k in batch:
            close_time_ms = int(k[6])
            o, h, l, c = float(k[1]), float(k[2]), float(k[3]), float(k[4])
            vol = float(k[5])
            taker_buy = float(k[9])
            delta = 2.0 * taker_buy - vol
            stamp = dt.datetime.fromtimestamp(close_time_ms / 1000.0, tz=dt.timezone.utc).strftime("%Y.%m.%d %H:%M:%S")
            rows.append((stamp, o, h, l, c, round(vol, 4), round(taker_buy, 4), round(delta, 4)))
        last_open = int(batch[-1][0])
        if last_open <= cur_start:
            break
        cur_start = int(batch[-1][6]) + 1
        if len(batch) < 1000:
            break
        time.sleep(0.1)

    fname = f"ExternalOrderflowHist_{symbol.upper()}_{interval}.csv"
    out_path = Path(".")
    for d in COMMON_DIRS:
        if not d.parent.exists():
            continue
        d.mkdir(parents=True, exist_ok=True)
        out = d / fname
        with out.open("w", newline="", encoding="utf-8") as f:
            w = csv.writer(f, delimiter=";")
            w.writerow(["time_utc", "open", "high", "low", "close", "volume", "taker_buy_vol", "bar_delta"])
            w.writerows(rows)
        out_path = out
    print(f"Downloaded {len(rows)} {symbol.upper()} {interval} bars with real taker delta -> {out_path}")
    return out_path


def write_live_csv(states: dict[str, SymbolOrderflowState]) -> None:
    snaps = [st.snapshot() for st in states.values()]
    header = [
        "symbol", "time_utc", "bid", "ask", "spread", "obi_5", "obi_20",
        "cvd_1m", "cvd_5m", "cvd_15m", "vol_5m", "liq_long_1m_usd",
        "liq_short_1m_usd", "poc_15m", "z_price_15m",
    ]
    for d in COMMON_DIRS:
        if not d.parent.exists():
            continue
        d.mkdir(parents=True, exist_ok=True)
        tmp = d / "ExternalOrderflow.csv.tmp"
        dst = d / "ExternalOrderflow.csv"
        with tmp.open("w", newline="", encoding="utf-8") as f:
            w = csv.writer(f, delimiter=";")
            w.writerow(header)
            for s in snaps:
                w.writerow([s[k] for k in header])
        tmp.replace(dst)


async def run_ws_loop(symbols: list[str], market: str, states: dict[str, SymbolOrderflowState], max_sec: int = 0) -> None:
    streams: list[str] = []
    trade_stream = "trade" if market == "futures" else "aggTrade"
    for sym in symbols:
        s = sym.lower()
        streams.extend([f"{s}@depth20@100ms", f"{s}@{trade_stream}"])
        if market == "futures":
            streams.append(f"{s}@forceOrder")
    url = (FUTURES_WS if market == "futures" else SPOT_WS) + "/".join(streams)
    start_t = time.time()

    while True:
        try:
            async with websockets.connect(url, ping_interval=20, ping_timeout=20) as ws:
                last_flush = 0.0
                while True:
                    if max_sec > 0 and (time.time() - start_t) >= max_sec:
                        write_live_csv(states)
                        return
                    raw = await asyncio.wait_for(ws.recv(), timeout=10.0)
                    msg = json.loads(raw)
                    stream = msg.get("stream", "")
                    data = msg.get("data", {})
                    sym = stream.split("@")[0].upper()
                    st = states.get(sym)
                    if not st:
                        continue
                    if "@depth20" in stream:
                        bids = data.get("b") or data.get("bids") or []
                        asks = data.get("a") or data.get("asks") or []
                        st.on_depth(bids, asks)
                    elif "@aggTrade" in stream or "@trade" in stream:
                        st.on_agg_trade(
                            float(data["p"]),
                            float(data["q"]),
                            bool(data["m"]),
                            float(data["T"]) / 1000.0,
                        )
                    elif "@forceOrder" in stream:
                        o = data.get("o", {})
                        st.on_liquidation(o.get("S", "SELL"), float(o.get("p", 0)), float(o.get("q", 0)), time.time())

                    if time.time() - last_flush >= 1.0:
                        write_live_csv(states)
                        last_flush = time.time()
        except Exception as e:
            if max_sec > 0 and (time.time() - start_t) >= max_sec:
                return
            print(f"WS reconnect ({e})...")
            await asyncio.sleep(2.0)


def start_http_server(states: dict[str, SymbolOrderflowState], port: int) -> ThreadingHTTPServer:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            sym = "BTCUSDT"
            if "symbol=" in self.path:
                sym = self.path.split("symbol=")[-1].split("&")[0].upper()
            payload = states[sym].snapshot() if sym in states else {k: v.snapshot() for k, v in states.items()}
            body = json.dumps(payload).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args) -> None:
            return

    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--download-history", action="store_true")
    ap.add_argument("--live", action="store_true")
    ap.add_argument("--symbol", default="BTCUSDT")
    ap.add_argument("--symbols", default="BTCUSDT,ETHUSDT")
    ap.add_argument("--market", choices=["futures", "spot"], default="futures")
    ap.add_argument("--interval", default="5m")
    ap.add_argument("--days", type=int, default=180)
    ap.add_argument("--port", type=int, default=8788)
    ap.add_argument("--test-seconds", type=int, default=0, help="Run live WS for N seconds and print snapshot")
    args = ap.parse_args()

    if args.download_history:
        download_klines_with_delta(args.symbol, args.market, args.interval, args.days)
        return 0

    syms = [s.strip().upper() for s in args.symbols.split(",") if s.strip()]
    states = {
        s: SymbolOrderflowState(s, bin_step=(10.0 if "BTC" in s else (1.0 if "ETH" in s else 0.0001)))
        for s in syms
    }

    if args.live or args.test_seconds > 0:
        srv = start_http_server(states, args.port)
        print(f"Orderflow WS + HTTP listening on 127.0.0.1:{args.port} for {syms} ({args.market})")
        asyncio.run(run_ws_loop(syms, args.market, states, max_sec=args.test_seconds))
        for s in syms:
            print(json.dumps(states[s].snapshot(), ensure_ascii=False))
        srv.shutdown()
        return 0

    ap.print_help()
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
