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
  [InpTF]=5 [InpAtrPeriod]=14 [InpRangeBars]=24 [InpExpRatioMin]=1.00
  [InpWindow]=25 [InpAlpha]=0.5 [InpTercileMode]=1
  [InpEntryMode]=0 [InpLimitOffset]=0.10 [InpLimitBars]=3 [InpMaxSpreadPts]=400 [InpMaxCostAtr]=0.0
  [InpTP_ATR]=2.50 [InpSL_ATR]=0.80 [InpMaxBars]=72 [InpTriggerMode]=0 [InpFalseBars]=6 [InpFadeBreakout]=false [InpRegimeFilter]=false [InpRegimeBars]=96 [InpRegimeCut]=0.30
  [InpRiskPct]=0.50 [InpUseSession]=true [InpSessionStart]=12 [InpSessionEnd]=20
  [InpSessionMsk]=true [InpServerGmtWinter]=2 [InpServerGmtSummer]=3
  [InpD1TrendFilter]=true [InpBlockMonday]=true [InpBlockHours]=13
  [InpMaxDailyLossPct]=3.0 [InpDebug]=false [InpMagic]=20261223 [InpSlippage]=30
)
for kv in "$@"; do key="${kv%%=*}"; P[$key]="${kv#*=}"; done
args=()
for key in "${!P[@]}"; do args+=("$key=${P[$key]}"); done
bash "$PROJECT_DIR/scripts/backtest_exn.sh" "$REPORT" CompressionLimitScalp "$SYMBOL" "$PERIOD" "$FROM" "$TO" "$DEPOSIT" "${args[@]}" >/dev/null 2>&1
