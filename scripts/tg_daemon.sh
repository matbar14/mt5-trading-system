#!/usr/bin/env bash
# Start Telegram trade notifier daemon watching live MT5 journals.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INTERVAL="${1:-5}"
PY="$PROJECT_DIR/.venv/bin/python3"
[[ -x "$PY" ]] || PY="python3"

exec "$PY" "$PROJECT_DIR/research/tg_notifier.py" --daemon "$INTERVAL" --summary-hour 18
