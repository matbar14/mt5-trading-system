#!/usr/bin/env bash
set -euo pipefail

export WINEPREFIX="/home/asm/.mt5"
export WINEDEBUG="-all"
export DISPLAY="${DISPLAY:-:0}"

cd "/home/asm/.mt5/drive_c/Program Files/MetaTrader 5"
exec /usr/bin/wine "C:\\Program Files\\MetaTrader 5\\terminal64.exe" /portable /skipupdate
