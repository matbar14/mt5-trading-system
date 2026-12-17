#!/usr/bin/env bash
# Headless Strategy Tester run in an isolated MT5 instance.
#
# Usage: scripts/backtest.sh <report-name> [key=value ...]
#   scripts/backtest.sh eurusd_h1_2024 EURUSD H1 2024.01.02 2026.12.01 10000 InpRiskPercent=1.0
set -euo pipefail

INSTALL="/home/asm/.mt5dev/drive_c/Program Files/MetaTrader 5"
PREFIX="/home/asm/.mt5dev"
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPORT="$1"; shift || true
SYMBOL="${1:-EURUSD}"; shift || true
PERIOD="${1:-H1}"; shift || true
FROM="${1:-2024.01.02}"; shift || true
TO="${1:-2026.12.01}"; shift || true
DEPOSIT="${1:-10000}"; shift || true

INI_DIR="/home/asm/.mt5dev/drive_c/bt"
INI="$INI_DIR/backtest.ini"
EXPERT_NAME="${EXPERT:-TradingSystem\\TrendPulse}"
EXPERT_STEM="${EXPERT_NAME##*\\}"
rm -f "$INSTALL/MQL5/Profiles/Tester/$EXPERT_STEM.set"
mkdir -p "$INI_DIR/reports"
{
  echo "[Tester]"
  echo "Expert=$EXPERT_NAME"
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
  echo "Leverage=1:100"
  echo "ProfitInPips=0"
  echo "Report=$REPORT"
  echo ""
  echo "[Common]"
  [[ -n "${MT5_LOGIN:-}" ]] && { echo "Login=$MT5_LOGIN"; echo "Server=${MT5_SERVER:-}"; [[ -n "${MT5_PASSWORD:-}" ]] && echo "Password=$MT5_PASSWORD"; }
  echo "ReplaceReport=1"
  echo "ShutdownTerminal=1"
  echo "Visual=0"
  echo ""
  echo "[TesterInputs]"
  for kv in "$@"; do echo "$kv"; done
} > "$INI"

rm -f "$INSTALL/$REPORT.htm" "$INSTALL/$REPORT.xml"

export WINEPREFIX="$PREFIX" WINEDEBUG=-all DISPLAY="${DISPLAY:-:0}"
echo "== running tester: $SYMBOL $PERIOD $FROM..$TO -> $REPORT"
timeout "${TESTER_TIMEOUT:-1200}" wine "$INSTALL/terminal64.exe" /portable "/config:C:\\bt\\backtest.ini" >/dev/null 2>&1 || true

for ext in htm xml; do
  [[ -f "$INSTALL/$REPORT.$ext" ]] && cp "$INSTALL/$REPORT.$ext" "$PROJECT_DIR/backtest/results/"
done
rm -f "$INSTALL/$REPORT.htm" "$INSTALL/$REPORT.xml"
ls -la "$PROJECT_DIR/backtest/results/" | tail -3
