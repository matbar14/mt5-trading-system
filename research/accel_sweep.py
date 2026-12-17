#!/usr/bin/env python3
"""Deposit-acceleration ladder for ImpulseStopFlip on the Exness data feed.

Runs the same signal set at increasing risk per trade so the compounding curve
can be compared: how far a small deposit travels before volatility breaks it.

Usage: research/accel_sweep.py <from> <to> [--symbol XAUUSD] [--deposit 500]
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESULTS = ROOT / "backtest" / "results"

BASE = {
    "InpMode": "1",
    "InpTimeframe": "5",
    "InpMinImpulseATR": "1.3",
    "InpMinImpulseVolZ": "0.8",
    "InpTrailATR": "1.6",
    "InpTightTrailATR": "0.65",
    "InpAccelProfitATR": "1.5",
    "InpSuperTightATR": "0.4",
    "InpBigProfitATR": "2.6",
    "InpPartialTP_ATR": "1.8",
    "InpPartialPct": "50",
    "InpMaxEntryATR": "9.0",
    "InpMaxFlipsInBurst": "1",
    "InpUseSession": "true",
    "InpSessionStartHour": "12",
    "InpSessionEndHour": "17",
    "InpCloseOutOfSession": "true",
    "InpMaxDailyLossPct": "100",
}

LADDER = ["0.8", "2.0", "3.0", "5.0", "8.0", "12.0", "15.0"]


def parse_pairs(path: Path) -> dict[str, str]:
    data = path.read_bytes()
    raw = data.decode("utf-16", errors="ignore") if data[:2] in (b"\xff\xfe", b"\xfe\xff") else data.decode("utf-8", errors="ignore")
    cells = [re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", c)).strip() for c in re.findall(r"<td[^>]*>(.*?)</td>", raw, re.S)]
    pairs: dict[str, str] = {}
    for i, cell in enumerate(cells[:-1]):
        if cell.endswith(":") and len(cell) < 60 and cells[i + 1]:
            pairs.setdefault(cell.rstrip(":"), cells[i + 1])
    return pairs


def num(value: str | None) -> float:
    if not value:
        return float("nan")
    cleaned = re.sub(r"[^0-9.,\-]", "", value).replace(" ", "").replace(",", "")
    try:
        return float(cleaned)
    except ValueError:
        return float("nan")


def run(risk: str, args: argparse.Namespace) -> dict[str, str] | None:
    name = f"acc_{args.symbol.lower()}_r{risk.replace('.', '')}"
    params = dict(BASE, InpRiskPercent=risk, InpJournalTag=name)
    argv = [
        "bash", str(ROOT / "scripts" / "backtest_exn.sh"),
        name, "ImpulseStopFlip", args.symbol, args.period, args.start, args.end, str(args.deposit),
        *[f"{k}={v}" for k, v in params.items()],
    ]
    env = dict(os.environ)
    env["MODEL"] = str(args.model)
    print(f"-> risk {risk}%  deposit {args.deposit}", flush=True)
    subprocess.run(argv, cwd=ROOT, env=env, capture_output=True, text=True)
    report = RESULTS / f"{name}.htm"
    if not report.exists():
        print(f"   no report for {name}")
        return None
    pairs = parse_pairs(report)
    net = num(pairs.get("Total Net Profit"))
    return {
        "risk": risk + "%",
        "net": f"{net:,.0f}",
        "final": f"{args.deposit + net:,.0f}",
        "x": f"{(args.deposit + net) / args.deposit:.2f}x" if args.deposit else "",
        "pf": pairs.get("Profit Factor", ""),
        "trades": pairs.get("Total Trades", ""),
        "dd": pairs.get("Balance Drawdown Maximal", ""),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("start")
    ap.add_argument("end")
    ap.add_argument("--symbol", default="XAUUSD")
    ap.add_argument("--deposit", type=int, default=500)
    ap.add_argument("--model", default=1)
    ap.add_argument("--period", default="M5")
    args = ap.parse_args()

    rows = [r for r in (run(risk, args) for risk in LADDER) if r]
    if not rows:
        print("no results")
        return 1

    header = ["risk", "net", "final", "x", "pf", "trades", "dd"]
    widths = [max(len(h), max(len(str(r.get(h, ""))) for r in rows)) for h in header]
    print()
    print("  ".join(h.ljust(w) for h, w in zip(header, widths)))
    for r in rows:
        print("  ".join(str(r.get(h, "")).ljust(w) for h, w in zip(header, widths)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
