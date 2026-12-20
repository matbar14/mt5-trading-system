#!/usr/bin/env python3
"""H1 & H4 MODEL=4 Real-Tick Sweep (2026.01.02–2026.12.11) on EURUSD, XAUUSD, BTCUSD.

Tests SignedRenyiTickEA on H1 (InpTF=60) and H4 (InpTF=240) with:
  - AntiExhaust_PureST (Gate=4, Exit=2, SuperTrend ride, no early BE)
  - AntiExhaust_Stage  (Gate=4, Exit=0, staged 50% @ +1.8 ATR + trail)
  - On H4, disables intraday session flatten (InpUseSession=false, InpCloseOutSession=false)
    because a single H4 bar spans 4 hours and trades live multi-day swings!
"""
from __future__ import annotations

import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUN_SRT = ROOT / "scripts" / "run_srt.sh"
RESULTS = ROOT / "backtest" / "results"
OUT_JSON = ROOT / "manualrenyi_research" / "reports" / "tables" / "h1_h4_realtick.json"

sys.path.insert(0, str(ROOT / "research"))
import report as rpt  # noqa: E402


def parse_htm(htm_path: Path) -> dict:
    if not htm_path.exists():
        return {"error": "missing_report"}
    pairs = rpt.parse_pairs(rpt.read_report(htm_path))
    if not pairs:
        return {"error": "empty_report"}
    return {
        "net": rpt.num(pairs.get("Total Net Profit", "0")),
        "pf": rpt.num(pairs.get("Profit Factor", "0")),
        "sharpe": rpt.num(pairs.get("Sharpe Ratio", "0")),
        "eq_dd_pct": rpt.dd_pct(pairs.get("Equity Drawdown Maximal", pairs.get("Balance Drawdown Maximal", "0"))),
        "trades": int(rpt.num(pairs.get("Total Trades", "0")) or 0),
        "win_raw": pairs.get("Profit Trades (% of total)", ""),
    }


def main() -> None:
    out = {}
    configs = [
        ("H1", 16385, "H1_AntiExhaust_PureST", [
            "InpTF=16385", "InpEntryMode=2", "InpRenyiGate=4", "InpExitMode=2",
            "InpMaxRenyiH=0.92", "InpMinSignedD=0.12", "InpSTMult=3.5",
            "InpMaxHawkesI=12", "InpUseSession=true", "InpCloseOutSession=false",
        ]),
        ("H1", 16385, "H1_AntiExhaust_Stage", [
            "InpTF=16385", "InpEntryMode=2", "InpRenyiGate=4", "InpExitMode=0",
            "InpMaxRenyiH=0.92", "InpMinSignedD=0.12", "InpSTMult=3.5",
            "InpMaxHawkesI=12", "InpUseSession=true", "InpCloseOutSession=false",
        ]),
        ("H4", 16388, "H4_AntiExhaust_PureST", [
            "InpTF=16388", "InpEntryMode=2", "InpRenyiGate=4", "InpExitMode=2",
            "InpMaxRenyiH=0.92", "InpMinSignedD=0.12", "InpSTMult=3.0",
            "InpMaxHawkesI=0", "InpUseSession=false", "InpCloseOutSession=false",
        ]),
        ("H4", 16388, "H4_AntiExhaust_Stage", [
            "InpTF=16388", "InpEntryMode=2", "InpRenyiGate=4", "InpExitMode=0",
            "InpMaxRenyiH=0.92", "InpMinSignedD=0.12", "InpSTMult=3.0",
            "InpMaxHawkesI=0", "InpUseSession=false", "InpCloseOutSession=false",
        ]),
    ]

    for sym in ("EURUSD", "XAUUSD", "BTCUSD"):
        print(f"\n==================== {sym} H1/H4 REAL-TICK (MODEL=4) ====================", flush=True)
        sym_res = {}
        for period, _tf, name, kvs in configs:
            tag = f"htf_{sym.lower()}_{name.lower()}"
            t0 = time.time()
            subprocess.run(
                ["env", "MODEL=4", "bash", str(RUN_SRT), tag, sym, period, "2026.01.02", "2026.12.11", "10000", *kvs],
                check=False,
            )
            dt = time.time() - t0
            m = parse_htm(RESULTS / f"{tag}.htm")
            m["elapsed_s"] = round(dt, 1)
            sym_res[name] = m
            out[sym] = sym_res
            OUT_JSON.write_text(json.dumps(out, indent=2, ensure_ascii=False), encoding="utf-8")
            print(
                f"  {name:24s} | Net={m.get('net', 0):+9.2f} | PF={m.get('pf', 0):5.2f} | "
                f"Sharpe={m.get('sharpe', 0):5.2f} | EqDD={m.get('eq_dd_pct', 0):5.2f}% | "
                f"Trades={m.get('trades', 0):4d} | Win={m.get('win_raw', '')} ({dt:.0f}s)",
                flush=True,
            )


if __name__ == "__main__":
    main()
