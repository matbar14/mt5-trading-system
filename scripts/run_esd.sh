#!/usr/bin/env bash
# Run EntropyDriftEA with the full input list always spelled out.
# Usage: scripts/run_esd.sh <report> <symbol> <period> <from> <to> <deposit> [key=value ...]
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPORT="$1"; shift
SYMBOL="$1"; shift
PERIOD="$1"; shift
FROM="$1"; shift
TO="$1"; shift
DEPOSIT="$1"; shift

declare -A P=(
  [InpTimeframe]=15 [InpWindow]=25 [InpAlpha]=0.5 [InpATRPeriod]=14 [InpSmaPeriod]=50
  [InpHitCut1]=0.90 [InpHitCut2]=0.95 [InpVarCut1]=0.35 [InpVarCut2]=0.55
  [InpHorizon]=4 [InpDecay]=0.995 [InpMinSamples]=40
  [InpTMin]=2.0 [InpMuMin]=0.2 [InpInvert]=false
  [InpBaseRiskPct]=1.0 [InpMuRef]=1.0 [InpMaxRiskMult]=2.0
  [InpSL_ATR]=1.5 [InpTP_ATR]=3.0 [InpExitBars]=8
  [InpUseSession]=true [InpSessionStart]=7 [InpSessionEnd]=17
  [InpMaxSpreadPts]=40 [InpMaxDailyLossPct]=3.0
  [InpMagic]=20261220 [InpSlippage]=15
)

for kv in "$@"; do
  key="${kv%%=*}"
  P[$key]="${kv#*=}"
done

args=()
for key in "${!P[@]}"; do
  args+=("$key=${P[$key]}")
done

bash "$PROJECT_DIR/scripts/backtest_exn.sh" "$REPORT" EntropyDriftEA "$SYMBOL" "$PERIOD" \
  "$FROM" "$TO" "$DEPOSIT" "${args[@]}" >/dev/null 2>&1
