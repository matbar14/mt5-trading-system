#!/usr/bin/env bash
# Run OrdinalTransitionEA with the full input list always spelled out.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPORT="$1"; shift
SYMBOL="$1"; shift
PERIOD="$1"; shift
FROM="$1"; shift
TO="$1"; shift
DEPOSIT="$1"; shift
declare -A P=(
  [InpTF]=15 [InpBarDecay]=0.9985 [InpAlpha]=0.5 [InpMinEffN]=150
  [InpTMin]=2.0 [InpUMin]=0.10 [InpMinEdgeSpread]=3.0
  [InpBaseRiskPct]=1.0 [InpURef]=0.20 [InpMaxRiskMult]=2.0
  [InpSL_ATR]=1.5 [InpTP_ATR]=3.0 [InpExitBars]=3
  [InpUseSession]=true [InpSessionStart]=7 [InpSessionEnd]=17
  [InpMaxDailyLossPct]=3.0 [InpMaxTradesDay]=0
  [InpDebug]=false [InpMagic]=20261221 [InpSlippage]=15
)
for kv in "$@"; do key="${kv%%=*}"; P[$key]="${kv#*=}"; done
args=()
for key in "${!P[@]}"; do args+=("$key=${P[$key]}"); done
bash "$PROJECT_DIR/scripts/backtest_exn.sh" "$REPORT" OrdinalTransitionEA "$SYMBOL" "$PERIOD" "$FROM" "$TO" "$DEPOSIT" "${args[@]}" >/dev/null 2>&1
