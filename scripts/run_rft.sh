#!/usr/bin/env bash
# Run RenyiFreqTrader (advisor-based frequency EA) in the Exness tester.
#
# MT5 reuses the last-used tester inputs for any parameter that is absent from
# the ini, so every value is passed explicitly here to keep runs comparable.
#
# Usage: scripts/run_rft.sh <report> <from> <to> <deposit> [key=value ...]
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPORT="$1"; shift
FROM="$1"; shift
TO="$1"; shift
DEPOSIT="$1"; shift

declare -A P=(
  [InpMagic]=20261219 [InpSlippagePoints]=15 [InpJournal]=true [InpJournalTag]=$REPORT
  [InpATRPeriod]=14 [InpSTMult]=4.5 [InpPEWindow]=25 [InpAlpha]=0.5
  [InpHighRenyi]=0.90 [InpBaseShannon]=0.90 [InpMinNormVar]=0.47
  [InpFlipEnabled]=true [InpFlipMinTier]=1 [InpContEnabled]=true [InpContMinTier]=1
  [InpContRetrATR]=0.8 [InpContTouchBufATR]=0.3 [InpContLookback]=10
  [InpContSLMode]=0 [InpTPRMult]=0.0
  [InpRiskPercent]=0.8 [InpFixedLot]=0.0 [InpSTStopBufATR]=0.5
  [InpMaxSpreadATR]=0.3 [InpMaxDailyLossPct]=3.0 [InpMaxConsecLoss]=3 [InpCooldownMinutes]=15
  [InpUseSession]=true [InpSessionStart]=12 [InpSessionEnd]=20
  [InpSessionMsk]=true [InpServerGmtWinter]=2 [InpServerGmtSummer]=3
  [InpBlockMonday]=false [InpBlockHours]=24 [InpCloseOutOfSession]=true
)

for kv in "$@"; do
  key="${kv%%=*}"
  P[$key]="${kv#*=}"
done

args=()
for key in "${!P[@]}"; do
  args+=("$key=${P[$key]}")
done

bash "$PROJECT_DIR/scripts/backtest_exn.sh" "$REPORT" RenyiFreqTrader XAUUSD M5 \
  "$FROM" "$TO" "$DEPOSIT" "${args[@]}" >/dev/null 2>&1
