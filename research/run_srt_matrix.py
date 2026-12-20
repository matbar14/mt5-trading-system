#!/usr/bin/env python3
"""Sequential MODEL=4 Real-Tick Ablation Matrix for SignedRenyiTickEA (M5 vs M15).

Runs on Exness 2026 real ticks (2026.01.02 .. 2026.12.11, deposit=10000, risk=0.8%)
across BTCUSD, XAUUSD, and EURUSD.
"""
from __future__ import annotations

import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUN_SH = ROOT / "scripts" / "run_srt.sh"
RESULTS = ROOT / "backtest" / "results"
OUT_JSON = ROOT / "manualrenyi_research" / "reports" / "tables" / "srt_realtick_matrix.json"

sys.path.insert(0, str(ROOT / "research"))
import report as rpt  # noqa: E402

CONFIGS = [
    ("M5_BarOnly_Renyi",   "M5",  ["InpTF=5",  "InpEntryMode=0", "InpRenyiGate=1", "InpExitMode=0", "InpMaxRenyiH=0.90", "InpSTMult=4.5"]),
    ("M5_Tick_NoGate",     "M5",  ["InpTF=5",  "InpEntryMode=2", "InpRenyiGate=0", "InpExitMode=0", "InpMaxRenyiH=0.90", "InpSTMult=4.5"]),
    ("M5_Tick_LiveRenyi",  "M5",  ["InpTF=5",  "InpEntryMode=2", "InpRenyiGate=2", "InpExitMode=0", "InpMaxRenyiH=0.90", "InpSTMult=4.5"]),
    ("M15_BarOnly_Renyi",  "M15", ["InpTF=15", "InpEntryMode=0", "InpRenyiGate=1", "InpExitMode=0", "InpMaxRenyiH=0.92", "InpSTMult=3.5"]),
    ("M15_Tick_NoGate",    "M15", ["InpTF=15", "InpEntryMode=2", "InpRenyiGate=0", "InpExitMode=0", "InpMaxRenyiH=0.92", "InpSTMult=3.5"]),
    ("M15_Tick_LiveRenyi", "M15", ["InpTF=15", "InpEntryMode=2", "InpRenyiGate=2", "InpExitMode=0", "InpMaxRenyiH=0.92", "InpSTMult=3.5"]),
    ("M15_Tick_Fix50ST",   "M15", ["InpTF=15", "InpEntryMode=2", "InpRenyiGate=2", "InpExitMode=1", "InpMaxRenyiH=0.92", "InpSTMult=3.5"]),
]

SYMBOLS = sys.argv[1:] if len(sys.argv) > 1 else ["BTCUSD", "XAUUSD", "EURUSD"]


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
        "ticks": pairs.get("Ticks", ""),
    }


def main() -> None:
    all_rows = {}
    if OUT_JSON.exists():
        try:
            all_rows = json.loads(OUT_JSON.read_text(encoding="utf-8"))
        except Exception:
            all_rows = {}

    for sym in SYMBOLS:
        print(f"\n==================== {sym} (2026 REAL TICKS MODEL=4) ====================", flush=True)
        sym_res = all_rows.get(sym, {})
        for cfg_name, period, kv_list in CONFIGS:
            tag = f"srt_{sym.lower()}_{cfg_name.lower()}"
            t0 = time.time()
            cmd = [
                "bash", str(RUN_SH),
                tag, sym, period, "2026.01.02", "2026.12.11", "10000",
                *kv_list,
            ]
            subprocess.run(cmd, check=False)
            dt = time.time() - t0
            m = parse_htm(RESULTS / f"{tag}.htm")
            m["elapsed_s"] = round(dt, 1)
            sym_res[cfg_name] = m
            all_rows[sym] = sym_res
            OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
            OUT_JSON.write_text(json.dumps(all_rows, indent=2, ensure_ascii=False), encoding="utf-8")

            if "error" in m:
                print(f"  {cfg_name:20s} | ERROR: {m['error']} ({dt:.1f}s)", flush=True)
            else:
                print(
                    f"  {cfg_name:20s} | Net={m['net']:+9.2f} | PF={m['pf']:5.2f} | "
                    f"Sharpe={m['sharpe']:5.2f} | EqDD={m['eq_dd_pct']:5.2f}% | "
                    f"Trades={m['trades']:4d} | Win={m['win_raw']} ({dt:.0f}s)",
                    flush=True,
                )


if __name__ == "__main__":
    main()
