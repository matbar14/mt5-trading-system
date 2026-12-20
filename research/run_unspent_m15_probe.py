#!/usr/bin/env python3
"""Focused MODEL=4 Real-Tick Probe: Unspent-Entropy Ignition (Gate=3) & M15 Scaled ISF2."""
from __future__ import annotations

import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUN_SRT = ROOT / "scripts" / "run_srt.sh"
RUN_ISF2 = ROOT / "scripts" / "run_isf2.sh"
RESULTS = ROOT / "backtest" / "results"
OUT_JSON = ROOT / "manualrenyi_research" / "reports" / "tables" / "unspent_m15_realtick.json"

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
        print(f"\n==================== {sym} (UNSPENT IGNITION + M15 PROBE, MODEL=4) ====================", flush=True)
        sym_res = {}
        runs = [
            ("M5_Unspent_Stage", RUN_SRT, "M5", [
                "InpTF=5", "InpEntryMode=2", "InpRenyiGate=3", "InpExitMode=0",
                "InpMaxRenyiH=0.90", "InpMinSignedD=0.15", "InpSTMult=4.5",
            ]),
            ("M15_Unspent_Stage", RUN_SRT, "M15", [
                "InpTF=15", "InpEntryMode=2", "InpRenyiGate=3", "InpExitMode=0",
                "InpMaxRenyiH=0.92", "InpMinSignedD=0.15", "InpSTMult=3.5",
            ]),
            ("M15_Unspent_PureST", RUN_SRT, "M15", [
                "InpTF=15", "InpEntryMode=2", "InpRenyiGate=3", "InpExitMode=2",
                "InpTrailATR=2.0", "InpMaxRenyiH=0.92", "InpMinSignedD=0.15", "InpSTMult=3.5",
            ]),
            ("M15_ISF2_ScaledTick_Hawkes", RUN_ISF2, "M15", [
                "InpTimeframe=15", "InpTickTrigger=true", "InpTickWindowMs=1000",
                "InpTickMoveATR=0.52", "InpTickMinTicks=3", "InpMaxEntryATR=0.0",
                "InpMaxHawkesI=12",
                f"InpUseSession={'false' if sym == 'BTCUSD' else 'true'}",
                f"InpCloseOutOfSession={'false' if sym == 'BTCUSD' else 'true'}",
            ]),
        ]
        for name, script, period, kvs in runs:
            tag = f"prb_{sym.lower()}_{name.lower()}"
            t0 = time.time()
            env_cmd = ["env", "MODEL=4", "bash", str(script), tag, sym, period, "2026.01.02", "2026.12.11", "10000", *kvs]
            subprocess.run(env_cmd, check=False)
            dt = time.time() - t0
            m = parse_htm(RESULTS / f"{tag}.htm")
            m["elapsed_s"] = round(dt, 1)
            sym_res[name] = m
            out[sym] = sym_res
            OUT_JSON.write_text(json.dumps(out, indent=2, ensure_ascii=False), encoding="utf-8")
            if "error" in m:
                print(f"  {name:28s} | ERROR: {m['error']} ({dt:.0f}s)", flush=True)
            else:
                print(
                    f"  {name:28s} | Net={m['net']:+9.2f} | PF={m['pf']:5.2f} | "
                    f"Sharpe={m['sharpe']:5.2f} | EqDD={m['eq_dd_pct']:5.2f}% | "
                    f"Trades={m['trades']:4d} | Win={m['win_raw']} ({dt:.0f}s)",
                    flush=True,
                )


if __name__ == "__main__":
    main()
