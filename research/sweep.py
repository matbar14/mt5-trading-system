#!/usr/bin/env python3
"""Run a batch of Strategy Tester configurations and tabulate the results.

Usage: research/sweep.py <from-date> <to-date> [--symbol EURUSD] [--period H1]
Configs live in research/configs/*.json: {"name": "...", "params": {"InpRiskPercent": "1.0"}}
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESULTS = ROOT / "backtest" / "results"
CONFIGS = ROOT / "research" / "configs"


from report import num as parse_num, parse_pairs


def num(value: str | None) -> float:
    if not value:
        return float("nan")
    return parse_num(value)


def run_one(cfg: dict, args: argparse.Namespace) -> dict[str, str] | None:
    params = dict(cfg.get("params", {}))
    params.setdefault("InpJournalTag", cfg["name"])
    argv = [
        "bash", str(ROOT / "scripts" / "backtest.sh"),
        cfg["name"], args.symbol, args.period, args.start, args.end, str(args.deposit),
        *[f"{k}={v}" for k, v in params.items()],
    ]
    env = dict(os.environ)
    if args.model:
        env["MODEL"] = str(args.model)
    if args.expert:
        env["EXPERT"] = args.expert
    print(f"-> {cfg['name']}: {' '.join(f'{k}={v}' for k, v in params.items() if k != 'InpJournalTag')}", flush=True)
    subprocess.run(argv, cwd=ROOT, env=env, capture_output=True, text=True)
    report = RESULTS / f"{cfg['name']}.htm"
    if not report.exists():
        print(f"   no report for {cfg['name']}")
        return None
    pairs = parse_pairs(report.read_bytes().decode("utf-16", errors="ignore") if report.read_bytes()[:2] in (b"\xff\xfe", b"\xfe\xff") else report.read_bytes().decode("utf-8", errors="ignore"))
    cfg_out = {"name": cfg["name"]}
    for key in ("Total Net Profit", "Profit Factor", "Total Trades",
                "Equity Drawdown Maximal", "Expected Payoff", "Recovery Factor", "Profit Trades (% of total)"):
        cfg_out[key] = pairs.get(key, "")
    return cfg_out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("start")
    ap.add_argument("end")
    ap.add_argument("--symbol", default="EURUSD")
    ap.add_argument("--period", default="H1")
    ap.add_argument("--deposit", type=int, default=10000)
    ap.add_argument("--model", default=None)
    ap.add_argument("--expert", default=None, help="EA path relative to MQL5/Experts, e.g. TradingSystem\\MicroProfileFVG")
    ap.add_argument("--config-dir", default=None, help="Optional config directory (defaults to research/configs)")
    ap.add_argument("--only", default=None, help="comma separated config names")
    args = ap.parse_args()

    cfg_dir = Path(args.config_dir) if args.config_dir else CONFIGS
    if not cfg_dir.is_absolute():
        cfg_dir = ROOT / cfg_dir

    only = set(args.only.split(",")) if args.only else None
    rows = []
    for path in sorted(cfg_dir.glob("*.json")):
        cfg = json.loads(path.read_text())
        if only and cfg["name"] not in only:
            continue
        result = run_one(cfg, args)
        if result:
            rows.append(result)

    if not rows:
        print("no results")
        return 1

    rows.sort(key=lambda r: -num(r.get("Profit Factor")))
    header = ["name", "Total Net Profit", "Profit Factor", "Total Trades", "Profit Trades (% of total)", "Equity Drawdown Maximal", "Expected Payoff", "Recovery Factor"]
    widths = [max(len(h), max(len(str(r.get(h, ""))) for r in rows)) for h in header]
    print()
    print("  ".join(h.ljust(w) for h, w in zip(header, widths)))
    for r in rows:
        print("  ".join(str(r.get(h, "")).ljust(w) for h, w in zip(header, widths)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
