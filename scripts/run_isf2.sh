#!/usr/bin/env bash
# Run ImpulseStopFlipV2 with the full input list always spelled out.
#
# MT5 reuses the last-used tester inputs for any parameter that is absent from
# the ini, so every value is passed explicitly here to keep runs comparable.
# InpBlockHours uses "24" as "no blocked hour" — an empty value would NOT
# override the cached value from a previous run.
#
# Usage: scripts/run_isf2.sh <report> <symbol> <period> <from> <to> <deposit> [key=value ...]
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPORT="$1"; shift
SYMBOL="$1"; shift
PERIOD="$1"; shift
FROM="$1"; shift
TO="$1"; shift
DEPOSIT="$1"; shift

declare -A P=(
  [InpMode]=1 [InpTimeframe]=5 [InpATRPeriod]=14 [InpBreakoutBars]=10 [InpVolLookback]=40
  [InpMinImpulseATR]=0.0 [InpMinImpulseVolZ]=1.5 [InpMaxSqueezeRatio]=0.0
  [InpTrailATR]=1.6 [InpBreakEvenATR]=0.0 [InpTightTrailATR]=0.65 [InpAccelProfitATR]=1.5
  [InpSuperTightATR]=0.4 [InpBigProfitATR]=2.6 [InpPartialTP_ATR]=1.8 [InpPartialPct]=50.0
  [InpUseSwingStop]=false [InpSwingBars]=3 [InpFixedTrailPrice]=0.0 [InpFixedTightPrice]=0.0
  [InpMinStopPrice]=0.0 [InpMaxEntryATR]=9.0 [InpEntryImpulseMin]=0.0 [InpEntryImpulseMax]=0.0
  [InpPullbackEntry]=false [InpPullbackPct]=40.0 [InpPullbackBars]=3
  [InpTickTrigger]=true [InpTickWindowMs]=1000 [InpTickMoveATR]=0.9 [InpTickMinTicks]=3 [InpTickMode]=0 [InpTrailPPM]=0 [InpTrailPPMMode]=0
  [InpMinTrailSpreadMult]=2.5 [InpTrailStepATR]=0.15 [InpMaxFlipsInBurst]=1 [InpMaxWhipsawLosses]=2
  [InpCooldownMinutes]=10
  [InpUseSession]=true [InpSessionStart]=12 [InpSessionEnd]=20
  [InpSessionMsk]=true [InpServerGmtWinter]=2 [InpServerGmtSummer]=3
  [InpBlockMonday]=false [InpBlockHours]=24 [InpCloseOutOfSession]=true
  [InpD1TrendFilter]=false [InpD1EmaPeriod]=20 [InpD1GateFlips]=true
  [InpRiskPercent]=0.8 [InpFixedLot]=0.0
  [InpHTF]=16385 [InpHTFK]=0.0 [InpFloorMode]=0 [InpCalmGate]=0.0   # 16385 = PERIOD_H1
  [InpMaxSpreadATR]=0.3 [InpMaxDailyLossPct]=3.0 [InpMaxConsecLossDay]=0 [InpMaxTradesDay]=0
  [InpDDCutStartPct]=0.0 [InpDDCutFactor]=0.5
  [InpMagic]=20261218 [InpSlippagePoints]=15 [InpShowPanel]=false [InpJournal]=true
  [InpJournalTag]=$REPORT
)

for kv in "$@"; do
  key="${kv%%=*}"
  P[$key]="${kv#*=}"
done

args=()
for key in "${!P[@]}"; do
  args+=("$key=${P[$key]}")
done

bash "$PROJECT_DIR/scripts/backtest_exn.sh" "$REPORT" ImpulseStopFlipV2 "$SYMBOL" "$PERIOD" \
  "$FROM" "$TO" "$DEPOSIT" "${args[@]}" >/dev/null 2>&1
