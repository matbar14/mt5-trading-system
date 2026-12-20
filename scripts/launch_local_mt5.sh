#!/usr/bin/env bash
set -euo pipefail

export WINEPREFIX="/home/asm/.mt5"
export WINEDEBUG="-all"
export DISPLAY="${DISPLAY:-:0}"

BRIDGE_SCRIPT="/home/asm/.mt5/trading-system/scripts/binance_live_btc.py"
BRIDGE_LOG="/home/asm/.mt5/binance_live_btc.log"
BRIDGE_PID=""

if [ -f "$BRIDGE_SCRIPT" ] && ! pgrep -f "[b]inance_live_btc.py" >/dev/null 2>&1; then
  nohup python3 "$BRIDGE_SCRIPT" --interval 5 >>"$BRIDGE_LOG" 2>&1 &
  BRIDGE_PID=$!
fi

cleanup() {
  if [ -n "$BRIDGE_PID" ] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
    kill "$BRIDGE_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

cd "/home/asm/.mt5/drive_c/Program Files/MetaTrader 5"
/usr/bin/wine "C:\\Program Files\\MetaTrader 5\\terminal64.exe" /portable /skipupdate
