#!/usr/bin/env bash
# Run SignedRenyiTickEA in the Exness tester with all inputs explicitly specified.
# Usage: MODEL=4 scripts/run_srt.sh <report> <symbol> <period> <from> <to> <deposit> [key=value ...]
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPORT="$1"; shift
SYMBOL="$1"; shift
PERIOD="$1"; shift
FROM="$1"; shift
TO="$1"; shift
DEPOSIT="$1"; shift

declare -A P=(
  [InpTF]=15 [InpEntryMode]=2 [InpRenyiGate]=2 [InpExitMode]=0
  [InpBreakoutBars]=10 [InpTickWindowMs]=1000 [InpTickMoveM5ATR]=0.85 [InpTickMinTicks]=3
  [InpVolLookback]=40 [InpMinImpulseVolZ]=1.50
  [InpATRPeriod]=14 [InpPEWindow]=25 [InpAlpha]=0.50
  [InpMaxRenyiH]=0.92 [InpMinSignedD]=0.12 [InpMinNormVar]=0.35
  [InpMaxHawkesI]=12 [InpHawkesWindow]=48 [InpHawkesSig]=2.0
  [InpRiskPercent]=0.80 [InpTrailATR]=1.60 [InpPartialTP_ATR]=1.80 [InpPartialPct]=50.0
  [InpAccelProfitATR]=1.50 [InpTightTrailATR]=0.65 [InpBigProfitATR]=2.60 [InpSuperTightATR]=0.40
  [InpSTMult]=3.50 [InpMaxSpreadATR]=0.30 [InpMaxDailyLossPct]=3.0 [InpCooldownMinutes]=10
  [InpAutoCrypto247]=true [InpUseSession]=true [InpSessionStartMsk]=12 [InpSessionEndMsk]=20
  [InpServerGmtWinter]=2 [InpServerGmtSummer]=3 [InpCloseOutSession]=true
  [InpMagic]=20261225 [InpSlippagePoints]=20
)

for kv in "$@"; do
  key="${kv%%=*}"
  P[$key]="${kv#*=}"
done

args=()
for key in "${!P[@]}"; do
  args+=("$key=${P[$key]}")
done

MODEL="${MODEL:-4}" bash "$PROJECT_DIR/scripts/backtest_exn.sh" "$REPORT" SignedRenyiTickEA "$SYMBOL" "$PERIOD" \
  "$FROM" "$TO" "$DEPOSIT" "${args[@]}" >/dev/null 2>&1
