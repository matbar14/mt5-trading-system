#!/usr/bin/env bash
# Headless Strategy Tester against the Exness data from the live terminal.
#
# The live terminal (475106397, Exness-MT5Trial15) cannot host a tester run, so
# this uses a cloned prefix (~/.mt5exn) built from its config and history.
#
# Usage: scripts/backtest_exn.sh <report> <expert> <symbol> <period> <from> <to> <deposit> [key=value ...]
#   scripts/backtest_exn.sh accel_risk5 ImpulseStopFlip XAUUSD M1 2026.01.05 2026.12.15 500 InpRiskPercent=5.0
set -euo pipefail

PREFIX="${EXN_PREFIX:-/home/asm/.mt5exn}"
INSTALL="$PREFIX/drive_c/Program Files/MetaTrader 5"
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

REPORT="$1"; shift
EXPERT="$1"; shift
SYMBOL="$1"; shift
PERIOD="$1"; shift
FROM="$1"; shift
TO="$1"; shift
DEPOSIT="$1"; shift

INI_DIR="$PREFIX/drive_c/bt"
INI="$INI_DIR/backtest.ini"
mkdir -p "$INI_DIR"

{
  if [[ -n "${MT5_LOGIN:-}" ]]; then
    echo "[Common]"
    echo "Login=$MT5_LOGIN"
    echo "Password=${MT5_PASSWORD:-}"
    echo "Server=${MT5_SERVER:-}"
    echo "AutoConfiguration=false"
    echo ""
  fi
  echo "[Tester]"
  echo "Expert=TradingSystem\\$EXPERT"
  echo "Symbol=$SYMBOL"
  echo "Period=$PERIOD"
  echo "Model=${MODEL:-1}"
  echo "ExecutionMode=0"
  echo "Optimization=0"
  echo "FromDate=$FROM"
  echo "ToDate=$TO"
  echo "ForwardMode=0"
  echo "Deposit=$DEPOSIT"
  echo "Currency=USD"
  echo "Leverage=1:${LEVERAGE:-1000}"
  echo "Report=$REPORT"
  echo "ReplaceReport=1"
  echo "ShutdownTerminal=1"
  echo "Visual=0"
  echo ""
  echo "[TesterInputs]"
  for kv in "$@"; do echo "$kv"; done
} > "$INI"

rm -f "$INSTALL/$REPORT.htm" "$INSTALL/$REPORT.xml"

export WINEPREFIX="$PREFIX" WINEDEBUG=-all DISPLAY="${DISPLAY:-:0}"
echo "== $EXPERT  $SYMBOL $PERIOD $FROM..$TO  deposit=$DEPOSIT  ${*:-defaults}"
timeout "${TESTER_TIMEOUT:-1800}" xvfb-run -a wine "$INSTALL/terminal64.exe" /portable "/config:C:\\bt\\backtest.ini" >/dev/null 2>&1 || true

for ext in htm xml; do
  [[ -f "$INSTALL/$REPORT.$ext" ]] && cp "$INSTALL/$REPORT.$ext" "$PROJECT_DIR/backtest/results/"
done
rm -f "$INSTALL/$REPORT.htm" "$INSTALL/$REPORT.xml"
