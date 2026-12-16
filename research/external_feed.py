#!/usr/bin/env python3
"""External data collector & CSV bridge for MicroProfileFVG (live + Strategy Tester).

Writes semicolon-delimited CSVs into MetaQuotes Terminal Common/Files for both
live (~/.mt5) and Strategy Tester (~/.mt5dev):
  - ExternalMacroEvents.csv: time_utc;currency;impact;title
  - ExternalMacroBias.csv:   time_utc;bias;regime;comment

Data sources (stdlib only, no paid API keys):
  - Economic calendar: ForexFactory weekly JSON feed + optional local CSV import
  - Macro regime & bias: DXY (DX-Y.NYB), US 10Y Yield (^TNX), VIX (^VIX)
"""
from __future__ import annotations

import argparse
import csv
import datetime as dt
import json
import math
import time
import urllib.error
import urllib.request
from pathlib import Path

COMMON_DIRS = [
    Path.home() / ".mt5/drive_c/users/asm/AppData/Roaming/MetaQuotes/Terminal/Common/Files",
    Path.home() / ".mt5dev/drive_c/users/asm/AppData/Roaming/MetaQuotes/Terminal/Common/Files",
]

FF_WEEK_URL = "https://nfs.faireconomy.media/ff_calendar_thisweek.json"
YAHOO_CHART_URL = "https://query1.finance.yahoo.com/v8/finance/chart/{symbol}?interval={interval}&range={range_}"
USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64) MicroProfileFVG/1.0"


def fetch_json(url: str, timeout: int = 12) -> dict | list:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))


def to_mt5_time(ts: dt.datetime) -> str:
    return ts.astimezone(dt.timezone.utc).strftime("%Y.%m.%d %H:%M:%S")


def fetch_ff_calendar() -> list[tuple[str, str, int, str]]:
    data = fetch_json(FF_WEEK_URL)
    rows: list[tuple[str, str, int, str]] = []
    impact_map = {"Low": 1, "Medium": 2, "High": 3, "Holiday": 2}
    for ev in data:
        imp = impact_map.get(str(ev.get("impact", "")), 1)
        cur = str(ev.get("country", "")).upper()
        if cur not in ("USD", "EUR", "ALL") or imp < 2:
            continue
        raw_date = str(ev.get("date", ""))
        try:
            parsed = dt.datetime.fromisoformat(raw_date)
        except ValueError:
            continue
        title = str(ev.get("title", "")).replace(";", ",")
        rows.append((to_mt5_time(parsed), cur, imp, title))
    rows.sort()
    return rows


def import_calendar_csv(path: Path) -> list[tuple[str, str, int, str]]:
    rows: list[tuple[str, str, int, str]] = []
    with path.open(newline="", encoding="utf-8", errors="replace") as f:
        sample = f.readline()
        delim = ";" if ";" in sample else ","
        f.seek(0)
        for row in csv.DictReader(f, delimiter=delim):
            t_raw = (row.get("time_utc") or row.get("date") or row.get("DateTime") or "").strip()
            cur = (row.get("currency") or row.get("Currency") or "USD").strip().upper()
            imp_raw = str(row.get("impact") or row.get("Impact") or "3").strip()
            imp = 3 if imp_raw.lower() in ("3", "high", "red") else (2 if imp_raw.lower() in ("2", "medium", "orange") else 1)
            title = (row.get("title") or row.get("Event") or "Event").replace(";", ",")
            if t_raw:
                rows.append((t_raw.replace("-", "."), cur, imp, title))
    rows.sort()
    return rows


def fetch_yahoo_series(symbol: str, interval: str = "1h", range_: str = "1mo") -> dict[int, float]:
    url = YAHOO_CHART_URL.format(symbol=urllib.request.quote(symbol), interval=interval, range_=range_)
    payload = fetch_json(url)
    res = payload["chart"]["result"][0]
    ts_list = res.get("timestamp") or []
    closes = res["indicators"]["quote"][0].get("close") or []
    out: dict[int, float] = {}
    for ts, c in zip(ts_list, closes):
        if c is not None and not math.isnan(float(c)):
            out[int(ts)] = float(c)
    return out


def build_macro_bias(interval: str = "1h", range_: str = "1y") -> list[tuple[str, int, int, str]]:
    dxy = fetch_yahoo_series("DX-Y.NYB", interval=interval, range_=range_)
    tnx = fetch_yahoo_series("^TNX", interval=interval, range_=range_)
    vix = fetch_yahoo_series("^VIX", interval=interval, range_=range_)

    all_ts = sorted(dxy.keys())
    if len(all_ts) < 30:
        return []

    tnx_ts = sorted(tnx.keys())
    vix_ts = sorted(vix.keys())
    tnx_idx, vix_idx = 0, 0
    cur_tnx: float | None = None
    cur_vix: float = 16.0

    aligned: list[tuple[int, float, float | None, float]] = []
    for t_cur in all_ts:
        while tnx_idx < len(tnx_ts) and tnx_ts[tnx_idx] <= t_cur:
            cur_tnx = tnx[tnx_ts[tnx_idx]]
            tnx_idx += 1
        while vix_idx < len(vix_ts) and vix_ts[vix_idx] <= t_cur:
            cur_vix = vix[vix_ts[vix_idx]]
            vix_idx += 1
        aligned.append((t_cur, dxy[t_cur], cur_tnx, cur_vix))

    rows: list[tuple[str, int, int, str]] = []
    lookback = 12 if interval == "1h" else 5

    for i in range(lookback, len(aligned)):
        t_cur, d_cur, tnx_cur, v_cur = aligned[i]
        _, d_prev, tnx_prev, _ = aligned[i - lookback]
        dxy_ret = (d_cur - d_prev) / d_prev * 100.0
        tnx_chg = (tnx_cur - tnx_prev) if (tnx_cur is not None and tnx_prev is not None) else 0.0

        # Strong USD + rising yields => bearish bias for EURUSD (-1); opposite => +1
        bias = 0
        if dxy_ret > 0.25 and tnx_chg >= 0.0:
            bias = -1
        elif dxy_ret < -0.25 and tnx_chg <= 0.0:
            bias = 1

        # Regime: 0=balance, 1=strong EURUSD up trend, -1=strong down trend, 2=shock
        regime = 0
        if v_cur >= 28.0 or abs(dxy_ret) >= 0.90:
            regime = 2
        elif dxy_ret >= 0.55 and tnx_chg > 0.03:
            regime = -1
        elif dxy_ret <= -0.55 and tnx_chg < -0.03:
            regime = 1

        bar_close_ts = t_cur + (3600 if interval == "1h" else 86400)
        stamp = to_mt5_time(dt.datetime.fromtimestamp(bar_close_ts, tz=dt.timezone.utc))
        cmt = f"dxy={dxy_ret:+.2f}% tnx={tnx_chg:+.3f} vix={v_cur:.1f}"
        rows.append((stamp, bias, regime, cmt))
    return rows


def write_csv_to_targets(filename: str, header: list[str], rows: list[tuple]) -> list[Path]:
    written: list[Path] = []
    for d in COMMON_DIRS:
        if not d.parent.exists():
            continue
        d.mkdir(parents=True, exist_ok=True)
        out = d / filename
        with out.open("w", newline="", encoding="utf-8") as f:
            w = csv.writer(f, delimiter=";")
            w.writerow(header)
            w.writerows(rows)
        written.append(out)
    return written


def sync_once(import_cal: Path | None, macro_range: str, macro_interval: str) -> None:
    try:
        events = import_calendar_csv(import_cal) if import_cal else fetch_ff_calendar()
        if events:
            paths = write_csv_to_targets(
                "ExternalMacroEvents.csv",
                ["time_utc", "currency", "impact", "title"],
                events,
            )
            print(f"Calendar: {len(events)} events -> {[str(p) for p in paths]}")
        else:
            print("Calendar: 0 events returned, keeping existing file")
    except (urllib.error.URLError, TimeoutError, KeyError, json.JSONDecodeError) as e:
        print(f"Calendar fetch skipped ({e})")

    try:
        bias_rows = build_macro_bias(interval=macro_interval, range_=macro_range)
        if bias_rows:
            paths = write_csv_to_targets(
                "ExternalMacroBias.csv",
                ["time_utc", "bias", "regime", "comment"],
                bias_rows,
            )
            print(f"MacroBias: {len(bias_rows)} rows -> {[str(p) for p in paths]}")
    except (urllib.error.URLError, TimeoutError, KeyError, json.JSONDecodeError) as e:
        print(f"MacroBias fetch skipped ({e})")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--import-calendar", type=Path, default=None, help="Optional historical calendar CSV")
    ap.add_argument("--macro-range", default="6mo", help="Yahoo Finance range (e.g. 1mo, 6mo, 2y)")
    ap.add_argument("--macro-interval", default="1h", help="Yahoo Finance interval (e.g. 1h, 1d)")
    ap.add_argument("--daemon", type=int, default=0, help="Refresh interval in seconds (0 = run once)")
    args = ap.parse_args()

    if args.daemon > 0:
        while True:
            sync_once(args.import_calendar, args.macro_range, args.macro_interval)
            time.sleep(args.daemon)
    else:
        sync_once(args.import_calendar, args.macro_range, args.macro_interval)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
