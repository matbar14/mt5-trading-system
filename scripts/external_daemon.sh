#!/usr/bin/env bash
# Sync external macro & calendar CSVs for MicroProfileFVG live demo (~/.mt5) and tester (~/.mt5dev).
# Usage:
#   scripts/external_daemon.sh         # one-shot sync
#   scripts/external_daemon.sh 300     # daemon loop every 300s
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INTERVAL="${1:-0}"

if [[ "$INTERVAL" -gt 0 ]]; then
  exec python3 "$PROJECT_DIR/research/external_feed.py" --macro-range 1mo --macro-interval 1h --daemon "$INTERVAL"
else
  exec python3 "$PROJECT_DIR/research/external_feed.py" --macro-range 1y --macro-interval 1h
fi
