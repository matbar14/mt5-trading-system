#!/usr/bin/env python3
"""Final M15 MODEL=4 Real-Tick Sweep: Anti-Exhaustion (Gate=4) & Fix40-NoBE SuperTrend (Exit=3)."""
from __future__ import annotations

import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUN_SRT = ROOT / "scripts" / "run_srt.sh"
RESULTS = ROOT / "backtest" / "results"
OUT_JSON = ROOT / "manualrenyi_research" / "reports" / "tables" / "m15_final_realtick.json"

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
    for sym in ("XAUUSD", "EURUSD", "BTCUSD"):
        print(f"\n==================== {sym} M15 FINAL SWEEP (MODEL=4) ====================", flush=True)
        sym_res = {}
        runs = [
            ("M15_AntiExhaust_Stage", [
                "InpTF=15", "InpEntryMode=2", "InpRenyiGate=4", "InpExitMode=0",
                "InpMaxRenyiH=0.92", "InpMinSignedD=0.12", "InpSTMult=3.5",
            ]),
            ("M15_AntiExhaust_PureST", [
                "InpTF=15", "InpEntryMode=2", "InpRenyiGate=4", "InpExitMode=2",
                "InpTrailATR=2.0", "InpMaxRenyiH=0.92", "InpMinSignedD=0.12", "InpSTMult=3.5",
            ]),
            ("M15_Unspent_Fix40NoBE", [
                "InpTF=15", "InpEntryMode=2", "InpRenyiGate=3", "InpExitMode=3",
                "InpTrailATR=2.0", "InpMaxRenyiH=0.92", "InpMinSignedD=0.15", "InpSTMult=3.5",
            ]),
        ]
        for name, kvs in runs:
            tag = f"fin_{sym.lower()}_{name.lower()}"
            t0 = time.time()
            subprocess.run(
                ["env", "MODEL=4", "bash", str(RUN_SRT), tag, sym, "M15", "2026.01.02", "2026.12.11", "10000", *kvs],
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
