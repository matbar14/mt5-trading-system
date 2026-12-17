#!/usr/bin/env bash
# Run RenyiUtilitySAR (indicator-driven SuperTrend SAR) in the Exness tester.
#
# Usage: scripts/run_renyi_sar.sh <report> <symbol> <period> <from> <to> <deposit> [key=value ...]
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPORT="$1"; shift
SYMBOL="$1"; shift
PERIOD="$1"; shift
FROM="$1"; shift
TO="$1"; shift
DEPOSIT="$1"; shift

declare -A P=(
  [InpTimeframe]=PERIOD_M15 [InpATRPeriod]=14 [InpSTMult]=3.5
  [InpPEWindow]=25 [InpAlpha]=0.5 [InpHighUtilRenyi]=0.92 [InpBaseShannon]=0.92 [InpMinNormVar]=0.47
  [InpMinTier]=1 [InpBaseRiskPct]=1.0 [InpTier2Mult]=1.75
  [InpUseSession]=true [InpSessionStartHour]=7 [InpSessionEndHour]=17 [InpSkipRollover]=true
  [InpMaxSpreadATR]=0.35 [InpMaxDailyLossPct]=0.0 [InpMagic]=20261219
)

for kv in "$@"; do
  key="${kv%%=*}"
  P[$key]="${kv#*=}"
done

args=()
for key in "${!P[@]}"; do
  args+=("$key=${P[$key]}")
done

bash "$PROJECT_DIR/scripts/backtest_exn.sh" "$REPORT" RenyiUtilitySAR "$SYMBOL" "$PERIOD" \
  "$FROM" "$TO" "$DEPOSIT" "${args[@]}" >/dev/null 2>&1
