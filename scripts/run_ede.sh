#!/usr/bin/env bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPORT="$1"; shift
SYMBOL="$1"; shift
PERIOD="$1"; shift
FROM="$1"; shift
TO="$1"; shift
DEPOSIT="$1"; shift
declare -A P=(
  [InpTF]=15 [InpWindow]=25 [InpAlpha]=0.5 [InpK]=4 [InpH]=6
  [InpDispCut]=1.0 [InpDispCut2]=2.0 [InpHDiv]=3 [InpDecay]=0.998 [InpMinSamples]=60
  [InpTMin]=2.0 [InpCostMult]=2.0 [InpMinMu]=0.05
  [InpBaseRiskPct]=1.0 [InpMuRef]=0.30 [InpMaxRiskMult]=2.0
  [InpSL_ATR]=1.5 [InpTP_ATR]=3.0
  [InpUseSession]=true [InpSessionStart]=7 [InpSessionEnd]=17
  [InpMaxDailyLossPct]=3.0 [InpMaxTradesDay]=0
  [InpDebug]=false [InpMagic]=20261222 [InpSlippage]=15
)
for kv in "$@"; do key="${kv%%=*}"; P[$key]="${kv#*=}"; done
args=()
for key in "${!P[@]}"; do args+=("$key=${P[$key]}"); done
bash "$PROJECT_DIR/scripts/backtest_exn.sh" "$REPORT" EntropyDisplacementEA "$SYMBOL" "$PERIOD" "$FROM" "$TO" "$DEPOSIT" "${args[@]}" >/dev/null 2>&1
