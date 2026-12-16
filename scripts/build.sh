#!/usr/bin/env bash
# Compile MQL5 sources out-of-tree with MetaEditor under Wine.
#
# MetaEditor refuses to write into the live terminal's MQL5 folder while the
# terminal is running, so sources are built in C:\mqbuild against a copy of
# the terminal's Include tree (C:\mqlroot) and the resulting .ex5 files are
# published into MQL5\Experts\TradingSystem.
set -euo pipefail

MT5_DIR="/home/asm/.mt5/drive_c/Program Files/MetaTrader 5"
MT5DEV_DIR="/home/asm/.mt5dev/drive_c/Program Files/MetaTrader 5"
PREFIX="/home/asm/.mt5"
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="/home/asm/.mt5/drive_c/mqbuild"
INC_ROOT="/home/asm/.mt5/drive_c/mqlroot"
TARGET_DIR="$MT5_DIR/MQL5/Experts/TradingSystem"
TARGET_DEV_DIR="$MT5DEV_DIR/MQL5/Experts/TradingSystem"

export WINEPREFIX="$PREFIX" WINEDEBUG=-all

mkdir -p "$BUILD_DIR" "$INC_ROOT/Include" "$TARGET_DIR" "$TARGET_DEV_DIR"
rsync -a "$MT5_DIR/MQL5/Include/" "$INC_ROOT/Include/"

status=0
compile_dir() {
  local src_dir="$1"
  local rel_target="$2"
  local copy_src="${3:-0}"
  local out_dir="$MT5_DIR/MQL5/$rel_target"
  local out_dev="$MT5DEV_DIR/MQL5/$rel_target"
  mkdir -p "$out_dir" "$out_dev"

  shopt -s nullglob
  for src in "$src_dir"/*.mq5; do
    local name stem
    name="$(basename "$src")"
    stem="${name%.mq5}"
    cp "$src" "$BUILD_DIR/$name"
    rm -f "$BUILD_DIR/$stem.ex5" "$BUILD_DIR/$stem.log"

    wine "$MT5_DIR/MetaEditor64.exe" \
        "/compile:C:\\mqbuild\\$name" \
        "/inc:C:\\mqlroot" \
        "/log:C:\\mqbuild\\$stem.log" >/dev/null 2>&1 || true

    if [[ -f "$BUILD_DIR/$stem.ex5" ]]; then
      cp "$BUILD_DIR/$stem.ex5" "$out_dir/$stem.ex5" 2>/dev/null || true
      cp "$BUILD_DIR/$stem.ex5" "$out_dev/$stem.ex5" 2>/dev/null || true
      if [[ "$copy_src" == "1" ]]; then
        cp "$src" "$out_dir/$name" 2>/dev/null || true
        cp "$src" "$out_dev/$name" 2>/dev/null || true
      fi
      echo "OK   $rel_target/$name"
      iconv -f UTF-16LE -t UTF-8 "$BUILD_DIR/$stem.log" 2>/dev/null \
        | tr -d '\r' | grep -E "warning|error" | sed 's/^/     /' || true
    else
      echo "FAIL $rel_target/$name"
      iconv -f UTF-16LE -t UTF-8 "$BUILD_DIR/$stem.log" 2>/dev/null \
        | tr -d '\r' | grep -vE "generating code|information: including" | sed 's/^/     /' || true
      status=1
    fi
  done
  shopt -u nullglob
}

compile_dir "$PROJECT_DIR/mq5" "Experts/TradingSystem" 0
compile_dir "$PROJECT_DIR/mq5/Indicators" "Indicators/TradingSystem" 1

exit $status
