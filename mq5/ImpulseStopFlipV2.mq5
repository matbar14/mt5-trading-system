//+------------------------------------------------------------------+
//|                                         ImpulseStopFlipV2.mq5    |
//|  Stop-and-reverse impulse scalper, V2.                           |
//|                                                                  |
//|  Core mechanics carried over from ImpulseStopFlip v1:            |
//|    - impulse + breakout entry on the working timeframe           |
//|    - trailing stop-order reverse (stop-and-flip)                 |
//|    - staged trail tightening (accel / super-tight), partial TP   |
//|    - whipsaw cooldown, burst flip limit, risk guards             |
//|                                                                  |
//|  V2 additions (from the CLS setup audit 2024-2026):              |
//|    - session defined in MSK with automatic server offset that    |
//|      follows US DST (verified on Exness Sunday opens)            |
//|    - Monday entries blocked, blocked MSK hours list              |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "2.00"
#property description "Stop-and-reverse impulse scalper with MSK/DST session, D1 trend gate and setup-audit filters"
#property strict

#include <Trade\Trade.mqh>

enum ENUM_FLIP_MODE
  {
   FLIP_ALWAYS        = 0, // Pure Stop-and-Reverse (always trailing reverse stop)
   FLIP_IMPULSE_SMART = 1, // Enter on impulse/compression, up to N flips, cooldown on whipsaw
   TRAIL_NO_FLIP      = 2  // Enter on impulse/compression, trailing SL only (no reverse)
  };

input group           "=== Strategy Mode ==="
input ENUM_FLIP_MODE  InpMode               = FLIP_IMPULSE_SMART;
input ENUM_TIMEFRAMES InpTimeframe          = PERIOD_M5;
input int             InpATRPeriod          = 14;
input int             InpBreakoutBars       = 10;     // Breakout lookback (working TF bars)
input int             InpVolLookback        = 40;     // Bars for log-normal tick vol z-score
input double          InpMinImpulseATR      = 1.30;   // Min bar range / ATR to trigger impulse
input double          InpMinImpulseVolZ     = 0.80;   // Min log-normal zVol to trigger (-99 off)
input double          InpMaxSqueezeRatio    = 0.0;    // >0 requires prior 5-bar ATR / ATR20 <= ratio

input group           "=== Trailing Stop-Order ==="
input double          InpTrailATR           = 1.60;   // Initial trail distance in ATR
input double          InpBreakEvenATR       = 0.0;    // >0 moves stop to BE(+0.05*ATR) after +N*ATR
input double          InpTightTrailATR      = 0.65;   // Accelerated trail after +AccelProfitATR
input double          InpAccelProfitATR     = 1.50;   // Profit in ATR to tighten trail
input double          InpSuperTightATR      = 0.40;   // >0 Stage-3 trail after +BigProfitATR
input double          InpBigProfitATR       = 2.60;   // Profit in ATR to enter Stage-3 super-tight trail
input double          InpPartialTP_ATR      = 1.80;   // >0 closes PartialPct at +N*ATR once per position
input int             InpTrailPPM           = 0;      // >0: trail unit = price*value/10000 (scale-free, replaces ATR)
input int             InpTrailPPMMode       = 0;      // 0 = replace ATR, 1 = min(ATR, price%)
input double          InpPartialPct         = 50.0;   // % of volume to close on PartialTP
input bool            InpUseSwingStop       = false;  // Anchor initial stop at N-bar swing low/high + 0.25*ATR
input int             InpSwingBars          = 3;      // Bars for structural swing stop
input double          InpFixedTrailPrice    = 0.0;    // >0 overrides ATR initial trail with fixed price dist
input double          InpFixedTightPrice    = 0.0;    // >0 overrides ATR tight trail with fixed price dist
input double          InpMinStopPrice       = 0.0;    // Minimum initial stop floor in price units
input double          InpMaxEntryATR        = 0.0;    // >0 skips entries when ATR exceeds this price level
input double          InpEntryImpulseMin    = 0.0;    // >0 requires last closed bar range / ATR >= value
input double          InpEntryImpulseMax    = 0.0;    // >0 skips entries when bar range / ATR exceeds value
input bool            InpPullbackEntry      = false;  // B: impulse entries via retrace limit order instead of market
input double          InpPullbackPct        = 40.0;   // % retrace of the impulse bar to place the limit at
input int             InpPullbackBars       = 3;      // cancel unfilled pullback order after N bars

input group           "=== Tick trigger (TickSniper-style) ==="
input bool            InpTickTrigger        = false;  // Enter on a tick burst through the breakout level
input int             InpTickWindowMs       = 3000;   // Tick burst window, ms
input double          InpTickMoveATR        = 0.15;   // Mode 0: min directional move within window, ATR
input int             InpTickMinTicks       = 6;      // Mode 0: min ticks in window / Mode 1: same-direction streak
input int             InpTickMode           = 0;      // Burst yardstick: 0 = ATR move, 1 = tick streak (scale-free)
input group           "=== Hawkes inefficiency regime ==="
input int             InpMaxHawkesI         = 0;      // >0 skips entries when intensity >= this (0 = off)
input int             InpHawkesWindow       = 48;     // Intensity window, M5 bars (48 = 4h)
input double          InpHawkesSig          = 2.0;    // "Big" return threshold (seasonal sigmas)
input double          InpMinTrailSpreadMult = 2.50;   // Min trail >= spread * mult
input double          InpTrailStepATR       = 0.15;   // Min price advance to modify stop order
input int             InpMaxFlipsInBurst    = 1;      // Smart mode: max flips per burst
input int             InpMaxWhipsawLosses   = 2;      // Stop flipping after N consec losses -> cooldown
input int             InpCooldownMinutes    = 10;     // Cooldown after whipsaw or burst end

input group           "=== Session (MSK, DST-aware) ==="
input bool            InpUseSession         = true;   // Enable session window
input int             InpSessionStart       = 12;     // Hour start (server or MSK, see below)
input int             InpSessionEnd         = 17;     // Hour end (exclusive)
input bool            InpSessionMsk         = false;  // Session hours are MSK, server offset auto
input int             InpServerGmtWinter    = 2;      // Server GMT offset outside US DST
input int             InpServerGmtSummer    = 3;      // Server GMT offset during US DST
input bool            InpBlockMonday        = false;  // No new entries on Monday
input string          InpBlockHours         = "";     // MSK hours with no new entries, comma-separated
input bool            InpCloseOutOfSession  = true;   // Flatten positions outside session window

input group           "=== Regime (optional, off by default) ==="
input bool            InpD1TrendFilter      = false;  // Entries only with the daily trend
input int             InpD1EmaPeriod        = 20;     // Daily EMA period
input bool            InpD1GateFlips        = true;   // Reverse flips must also match the daily trend

input group           "=== Risk ==="
input double          InpRiskPercent        = 0.80;   // Risk per trade (% balance on Initial Trail)
input double          InpFixedLot           = 0.0;    // >0 overrides dynamic lot
input ENUM_TIMEFRAMES InpHTF                = PERIOD_H1; // Higher TF for the ATR floor
input double          InpHTFK               = 0.0;    // K for the ATR floor: max(ATR_ltf, K*ATR_htf); see InpFloorMode
input int             InpFloorMode          = 0;      // 0=off, 1=floor trail, 2=floor lot, 3=both
input double          InpCalmGate           = 0.0;    // >0: no entries while ATR_ltf < K * ATR_htf
input double          InpMaxSpreadATR       = 0.30;   // Max spread / ATR
input double          InpMaxDailyLossPct    = 3.0;    // Daily equity stop (%) - hard, 0 disables
input int             InpMaxConsecLossDay   = 0;      // Stop new entries after N losing trades in a day (0 disables)
input int             InpMaxTradesDay       = 0;      // Max entries per day (0 disables)
input double          InpDDCutStartPct      = 0.0;    // >0: cut risk while equity is this far below peak (%)
input double          InpDDCutFactor        = 0.5;    // risk multiplier while in that drawdown

input group           "=== Execution ==="
input long            InpMagic              = 20261218;
input int             InpSlippagePoints     = 15;
input bool            InpShowPanel          = false;
input bool            InpJournal            = true;
input string          InpJournalTag         = "";
input bool            InpHedgingOnly        = true;    // Refuse to run on netting accounts (flip logic assumes hedging)

CTrade   trade;
int      hD1EMA      = INVALID_HANDLE;
int      journal     = INVALID_HANDLE;

int      gBlockHours[];

datetime lastBarTime      = 0;
datetime dayStamp         = 0;
double   dayStartEquity   = 0.0;
double   gPeakEquity      = 0.0;
bool     dayBlocked       = false;
datetime cooldownUntil    = 0;

int      flipsInBurst     = 0;
int      consecLosses     = 0;
int      dayLossStreak    = 0;
int      dayEntries       = 0;
double   gLastATR         = 0.0;   // raw self-written ATR of the working TF (closed bars)
double   gATReff          = 0.0;   // ATR used for trail geometry (floored if mode 1/3)
double   gATRlot          = 0.0;   // ATR used for the lot denominator (floored if mode 2/3)
double   gATRhtf          = 0.0;   // cached ATR of InpHTF
datetime gHTFBarTime      = 0;
bool     gHTFOk           = false; // true after the HTF warm-up check passed
double   gBestTrailAnchor = 0.0;
double   gStructStopPrice = 0.0;
ulong    gLastPosTicket   = 0;
int      gLastPosDir      = 0;
double   gLastPosEntry    = 0.0;
bool     gPartialTaken    = false;
string   gStatusReason    = "INIT";
double   gLastBarRange    = 0.0;
double   gLastZVol        = 0.0;
double   fATR = 0.0, fZVol = 0.0, fSpread = 0.0, fSpreadATR = 0.0;
double   fATRhtf = 0.0, fRatio = 0.0;
double   fImpRange = 0.0, fDayRangeATR = 0.0, fDayEff = 0.0;
int      fHour = 0, fDow = 0;
double   fVol = 0.0;

//--- Per-position tracking (audit 1.5/3.3/7.2): results and entry features are
//--- aggregated by DEAL_POSITION_ID; counters update only on FULL position close.
#define MAXPOS 128
ulong    pIds[MAXPOS];
datetime pEntryTm[MAXPOS];
int      pPosCount = 0;
double   pVol[MAXPOS], pPrice[MAXPOS], pPnl[MAXPOS], pComm[MAXPOS], pSwap[MAXPOS];
double   pATR[MAXPOS], pZVol[MAXPOS], pSpread[MAXPOS], pSpreadATR[MAXPOS];
double   pImpR[MAXPOS], pDayR[MAXPOS], pDayEff[MAXPOS], pATRhtf[MAXPOS];
double   pRatio[MAXPOS], pATRlot[MAXPOS];
int      pHour[MAXPOS], pDow[MAXPOS];
string   pComment[MAXPOS];
datetime pATRBarTime = 0;   // LTF ATR cache: recompute once per closed bar (audit 6.1)
datetime gPbPlaceBar = 0;   // bar time when the pullback limit was placed (B)


//--- Tick-burst ring buffer (SYMBOL_TIME_MSC based, tester-safe)
#define TICKBUF 512
long     tkM[TICKBUF];
double   tkB[TICKBUF];
int      tkN = 0;
double   gTickHighLvl = 0.0, gTickLowLvl = 0.0;
datetime gTickLvlBar  = 0;
bool     gTickArmUp   = false;   // re-armed after retreat back inside the range
bool     gTickArmDn   = false;

//+------------------------------------------------------------------+
//| Time helpers: MSK clock with US-DST-aware server offset          |
//+------------------------------------------------------------------+
datetime NthSunday(const int year, const int month, const int n)
  {
   MqlDateTime t;
   t.year = year; t.mon = month; t.day = 1;
   t.hour = 0; t.min = 0; t.sec = 0;
   datetime first = StructToTime(t);
   TimeToStruct(first, t);
   int day = 1 + ((7 - t.day_of_week) % 7) + 7 * (n - 1);
   t.day = day;
   return(StructToTime(t));
  }

bool ServerUsDst(const datetime srv)
  {
   MqlDateTime t;
   TimeToStruct(srv, t);
   datetime dstStart = NthSunday(t.year, 3, 2);
   datetime dstEnd   = NthSunday(t.year, 11, 1);
   return(srv >= dstStart && srv < dstEnd);
  }

// MSK wall clock of the current server time.
// Full timestamp is shifted (not just the hour field), so the date and
// day_of_week roll correctly across midnight (audit 4).
// DST is applied by transition Sunday dates: the switch moment is 02:00 NY
// (~09:00 server) — outside the 12..17 trading window, so date-level
// granularity is sufficient for this strategy.
void SessionClock(MqlDateTime &t)
  {
   datetime now = TimeCurrent();
   if(!InpSessionMsk)
     {
      TimeToStruct(now, t);
      return;
     }
   int mskGmt = 3;                                     // MSK has no DST
   int srvGmt = ServerUsDst(now) ? InpServerGmtSummer : InpServerGmtWinter;
   datetime msk = now + (datetime)((mskGmt - srvGmt) * 3600);
   TimeToStruct(msk, t);
  }

//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Unified execution check (audit: единый механизм проверки).        |
//| CTrade bool result alone is not enough: a true return still needs |
//| DONE / DONE_PARTIAL / PLACED retcode.                             |
//+------------------------------------------------------------------+
bool ExecOK(const bool res, const string what)
  {
   uint rc = trade.ResultRetcode();
   if(res && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_DONE_PARTIAL || rc == TRADE_RETCODE_PLACED))
      return(true);
   PrintFormat("ISF2 EXEC FAIL %s: retcode=%u (%s)", what, rc, trade.ResultRetcodeDescription());
   return(false);
  }

//+------------------------------------------------------------------+
//| Volume decimals implied by the broker volume step.               |
//+------------------------------------------------------------------+
int VolDigits()
  {
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0.0) stepLot = 0.01;
   int d = 0;
   while(d < 8 && MathAbs(stepLot * MathPow(10, d) - MathRound(stepLot * MathPow(10, d))) > 1e-9)
      d++;
   return(d);
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   // Audit 1.1: the flip mechanics (two opposite legs, partial closes, position
   // counting) assume HEDGING. On netting an opposite stop order would merge
   // into the existing position and silently corrupt the state machine.
   if(InpHedgingOnly && AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
     {
      Print("ImpulseStopFlipV2 INIT FAILED: NETTING account — stop-and-reverse logic requires HEDGING");
      return(INIT_FAILED);
     }

   // Audit 6.3: validate inputs instead of misbehaving downstream.
   if(InpATRPeriod < 1 || InpBreakoutBars < 1 || InpVolLookback < 5 ||
      InpTrailATR <= 0.0 || InpRiskPercent <= 0.0 ||
      InpPartialPct <= 0.0 || InpPartialPct > 100.0 ||
      (InpFloorMode < 0 || InpFloorMode > 3))
     {
      PrintFormat("ImpulseStopFlipV2 INIT FAILED: invalid inputs (atrP=%d brk=%d volLb=%d trail=%.2f risk=%.2f partPct=%.1f floorMode=%d)",
                  InpATRPeriod, InpBreakoutBars, InpVolLookback, InpTrailATR, InpRiskPercent, InpPartialPct, InpFloorMode);
      return(INIT_PARAMETERS_INCORRECT);
     }

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);

   // Audit: create the D1 EMA handle only when the filter is actually enabled.
   if(InpD1TrendFilter)
     {
      hD1EMA = iMA(_Symbol, PERIOD_D1, InpD1EmaPeriod, 0, MODE_EMA, PRICE_CLOSE);
      if(hD1EMA == INVALID_HANDLE)
         return(INIT_FAILED);
     }

   string parts[];
   int n = StringSplit(InpBlockHours, ',', parts);
   ArrayResize(gBlockHours, 0);
   for(int i = 0; i < n; i++)
     {
      string s = parts[i];
      StringTrimLeft(s); StringTrimRight(s);
      if(StringLen(s) == 0) continue;
      int sz = ArraySize(gBlockHours);
      ArrayResize(gBlockHours, sz + 1);
      gBlockHours[sz] = (int)StringToInteger(s);
     }

   if(InpJournal)
     {
      string tag = (InpJournalTag == "") ? "" : "_" + InpJournalTag;
      string fn  = StringFormat("ImpulseStopFlipV2_%s_%I64d%s.csv", _Symbol, InpMagic, tag);
      // Audit 7.1: append to an existing audit log instead of truncating it.
      if(FileIsExist(fn, FILE_COMMON))
        {
         journal = FileOpen(fn, FILE_READ | FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
         if(journal != INVALID_HANDLE)
            FileSeek(journal, 0, SEEK_END);
        }
      else
        {
         journal = FileOpen(fn, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
         if(journal != INVALID_HANDLE)
           {
            FileWrite(journal, "time", "pos_id", "entry", "type", "vol", "price", "profit", "comm", "comment",
                      "atr", "zvol", "spread", "spread_atr", "imp_range", "day_range_atr", "day_eff", "hour", "dow",
                      "atr_htf", "ratio", "atr_lot");
            FileFlush(journal);
           }
        }
     }
   // Wilder ATR on HTF needs enough closed HTF bars to converge; otherwise the
   // floor would feed on a young RMA and mis-size lots (phantom drift).
   int htfBars = Bars(_Symbol, InpHTF);
   int htfNeed = InpATRPeriod * 20 + 2;   // Wilder warm-up for SelfATR(HTF)
   gHTFOk = (htfBars >= htfNeed);
   if(!gHTFOk)
      PrintFormat("ImpulseStopFlipV2 INIT: HTF warm-up insufficient (%d H1 bars < %d) — ATR floor/gate DISABLED, will retry on new bars",
                  htfBars, htfNeed);

   // Audit 2.3 / 3.4: restore guard state (counters, cooldown, peak equity)
   // from deal history and terminal global variables after a restart.
   RestoreStateFromHistory();

   RebuildDayState();
   PrintFormat("ImpulseStopFlipV2 INIT: sym=%s tf=%s bal=%.2f sess(MSK)=%d..%d msk=%d blockMon=%d blockHrs=%s d1trend=%d d1GateFlips=%d maxATR=%.2f minImpATR=%.2f minZ=%.2f maxSpATR=%.2f",
               _Symbol, EnumToString(InpTimeframe), AccountInfoDouble(ACCOUNT_BALANCE),
               InpSessionStart, InpSessionEnd, InpSessionMsk, InpBlockMonday, InpBlockHours,
               InpD1TrendFilter, InpD1GateFlips,
               InpMaxEntryATR, InpMinImpulseATR, InpMinImpulseVolZ, InpMaxSpreadATR);
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hD1EMA != INVALID_HANDLE) IndicatorRelease(hD1EMA);
   if(journal != INVALID_HANDLE) { FileClose(journal); journal = INVALID_HANDLE; }
   Comment("");
  }

//+------------------------------------------------------------------+
//| Session window (flatten boundary). No Monday / hour blocks here: |
//| positions opened in-session must keep being managed.             |
//+------------------------------------------------------------------+
bool InSession()
  {
   MqlDateTime t;
   SessionClock(t);
   if(t.day_of_week == SATURDAY || t.day_of_week == SUNDAY) return(false);
   if(!InpUseSession) return(true);
   if(InpSessionStart <= InpSessionEnd)
      return(t.hour >= InpSessionStart && t.hour < InpSessionEnd);
   return(t.hour >= InpSessionStart || t.hour < InpSessionEnd);
  }

//+------------------------------------------------------------------+
//| Entry permission: session window + Monday + blocked MSK hours    |
//+------------------------------------------------------------------+
bool CanEnter()
  {
   if(!InSession()) return(false);
   MqlDateTime t;
   SessionClock(t);
   if(InpBlockMonday && t.day_of_week == MONDAY) return(false);
   for(int i = 0; i < ArraySize(gBlockHours); i++)
      if(t.hour == gBlockHours[i]) return(false);
   if(InpMaxHawkesI > 0 && gHawkesI >= InpMaxHawkesI) return(false);
   return(true);
  }

//+------------------------------------------------------------------+
//| Hawkes inefficiency regime (density of >Sig seasonal-sigma M5    |
//| returns in the last InpHawkesWindow bars)                        |
//+------------------------------------------------------------------+
double   gTodMed[24];
datetime gTodBar = 0;
double   gPrevClose5 = 0.0;
double   gHawkesI = 0.0;

void UpdateHawkes()
  {
   datetime b5 = iTime(_Symbol, PERIOD_M5, 1);
   if(b5 == 0 || b5 == gTodBar) return;
   gTodBar = b5;
   double c5 = iClose(_Symbol, PERIOD_M5, 1);
   if(gPrevClose5 > 0.0)
     {
      double r = MathAbs(c5 - gPrevClose5);
      MqlDateTime t5;
      TimeToStruct(b5, t5);
      int h = t5.hour;
      if(gTodMed[h] <= 0.0) gTodMed[h] = r;
      else                  gTodMed[h] = gTodMed[h] * 0.99 + r * 0.01;
      gHawkesI = 0.0;
      for(int k = 1; k <= InpHawkesWindow; k++)
        {
         double ck = iClose(_Symbol, PERIOD_M5, k + 1);
         double pk = iClose(_Symbol, PERIOD_M5, k + 2);
         double rk = MathAbs(ck - pk);
         MqlDateTime tk;
         TimeToStruct(iTime(_Symbol, PERIOD_M5, k + 1), tk);
         double sk = gTodMed[tk.hour];
         if(sk > 0.0 && rk / sk >= InpHawkesSig) gHawkesI += 1.0;
        }
     }
   gPrevClose5 = c5;
  }

//+------------------------------------------------------------------+
//| Tick trigger helpers                                             |
//+------------------------------------------------------------------+
void UpdateTickLevels()
  {
   datetime bt = iTime(_Symbol, InpTimeframe, 0);
   if(bt == gTickLvlBar) return;
   // breakout levels = extremes of the last InpBreakoutBars CLOSED bars
   double hi = iHigh(_Symbol, InpTimeframe, 1);
   double lo = iLow(_Symbol, InpTimeframe, 1);
   for(int i = 2; i <= InpBreakoutBars; i++)
     {
      hi = MathMax(hi, iHigh(_Symbol, InpTimeframe, i));
      lo = MathMin(lo, iLow(_Symbol, InpTimeframe, i));
     }
   gTickHighLvl = hi;
   gTickLowLvl  = lo;
   gTickLvlBar  = bt;
  }

void PushTick()
  {
   long   msc = SymbolInfoInteger(_Symbol, SYMBOL_TIME_MSC);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(tkN < TICKBUF)
     {
      tkM[tkN] = msc; tkB[tkN] = bid; tkN++;
     }
   else
     {
      for(int i = 1; i < TICKBUF; i++) { tkM[i-1] = tkM[i]; tkB[i-1] = tkB[i]; }
      tkM[TICKBUF-1] = msc; tkB[TICKBUF-1] = bid;
     }
  }

// directional move over the burst window: 1 = up burst, -1 = down, 0 = none
int TickBurstDir()
  {
   if(tkN < 2 || gLastATR <= 0.0) return(0);
   long now = tkM[tkN-1];
   long win = (long)InpTickWindowMs;
   int  first = tkN - 1;
   while(first > 0 && now - tkM[first-1] <= win)
      first--;
   if(tkN - first < InpTickMinTicks) return(0);

   // Mode 1 (scale-free, TickSniper original): the newest tick must sit in a
   // run of consecutive same-direction bids inside the window — a COUNT,
   // no volatility yardstick.
   if(InpTickMode == 1)
     {
      int up = 1, dn = 1;
      for(int i = tkN - 1; i > first; i--)
        {
         if(tkB[i] > tkB[i-1]) up++; else break;
        }
      for(int i = tkN - 1; i > first; i--)
        {
         if(tkB[i] < tkB[i-1]) dn++; else break;
        }
      if(up >= InpTickMinTicks)  return(1);
      if(dn >= InpTickMinTicks)  return(-1);
      return(0);
     }

   // Mode 0 (ATR-scaled move)
   double move = tkB[tkN-1] - tkB[first];
   double thr  = gLastATR * InpTickMoveATR;
   if(move >=  thr) return(1);
   if(move <= -thr) return(-1);
   return(0);
  }

//+------------------------------------------------------------------+
//| Daily trend gate: yesterday's close vs yesterday's EMA(D1).      |
//| Uses only closed daily bars - deterministic, no intraday noise.  |
//+------------------------------------------------------------------+
bool TrendOK(const int dir)
  {
   if(!InpD1TrendFilter || hD1EMA == INVALID_HANDLE) return(true);   // filter disabled — no gate
   double emaD1[1];
   if(CopyBuffer(hD1EMA, 0, 1, 1, emaD1) < 1) return(false);
   double prevClose = iClose(_Symbol, PERIOD_D1, 1);
   if(dir > 0) return(prevClose > emaD1[0]);
   if(dir < 0) return(prevClose < emaD1[0]);
   return(false);
  }

//+------------------------------------------------------------------+
//| Self-written Wilder ATR of a TF, shift=1 -> closed bars only.    |
//| Smoothing window 300 bars so the recursive seed decays and the   |
//| value converges to the terminal iATR.                            |
//+------------------------------------------------------------------+
double SelfATR(ENUM_TIMEFRAMES tf, int period, int shift)
  {
   int warm = period * 20;              // ~280 bars: (p-1)/p)^280 < 1e-9
   int need = warm + 2;
   double hi[], lo[], cl[];
   ArraySetAsSeries(hi, true); ArraySetAsSeries(lo, true); ArraySetAsSeries(cl, true);
   if(CopyHigh(_Symbol, tf, shift, need, hi) < need) return(0.0);
   if(CopyLow(_Symbol, tf, shift, need, lo) < need) return(0.0);
   if(CopyClose(_Symbol, tf, shift, need, cl) < need) return(0.0);
   // TR по барам от старых к новым: индексы need-2 (старейший) .. 0 (новейший)
   double a = 0.0, sum = 0.0;
   for(int i = need - 2; i >= need - 1 - period; i--)
     {
      double tr = MathMax(hi[i] - lo[i], MathMax(MathAbs(hi[i] - cl[i + 1]), MathAbs(lo[i] - cl[i + 1])));
      sum += tr;
     }
   a = sum / period;
   for(int i = need - 2 - period; i >= 0; i--)
     {
      double tr = MathMax(hi[i] - lo[i], MathMax(MathAbs(hi[i] - cl[i + 1]), MathAbs(lo[i] - cl[i + 1])));
      a = (a * (period - 1) + tr) / period;
     }
   return(a);
  }

//+------------------------------------------------------------------+
//| ATR floors (InpHTFK): InpFloorMode controls where the floor      |
//| max(ATR_ltf, K*ATR_htf) is applied:                               |
//|   1 = trail geometry only (lot inherits through trailDist),       |
//|   2 = lot denominator only (ComputeLot, trail untouched),         |
//|   3 = both. 0/off = pure LTF ATR everywhere.                      |
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
void OnTick()
  {
   bool showPanel = (InpShowPanel && (!MQLInfoInteger(MQL_TESTER) || MQLInfoInteger(MQL_VISUAL_MODE)));
   if(!MQLInfoInteger(MQL_TRADE_ALLOWED) && !MQLInfoInteger(MQL_TESTER)) { gStatusReason = "EA_TRADE_DISABLED"; if(showPanel) UpdatePanel(); return; }
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) && !MQLInfoInteger(MQL_TESTER)) { gStatusReason = "TERM_ALGO_OFF"; if(showPanel) UpdatePanel(); return; }

   RebuildDayState();
   UpdateHawkes();

   // Audit 6.2: retry the HTF warm-up check as history arrives.
   if(!gHTFOk && Bars(_Symbol, InpHTF) >= InpATRPeriod * 20 + 2)
     {
      gHTFOk = true;
      Print("ImpulseStopFlipV2: HTF history now sufficient — ATR floor/gate re-enabled");
     }

   // Audit 6.1: the LTF ATR depends on closed bars only, so it cannot change
   // inside the current bar — recompute once per closed bar instead of per tick.
   datetime atrBar = iTime(_Symbol, InpTimeframe, 1);
   if(atrBar != pATRBarTime || gLastATR <= 0.0)
     {
      double atrNew = SelfATR(InpTimeframe, InpATRPeriod, 1);
      if(atrNew > 0.0)
         gLastATR = atrNew;
      pATRBarTime = atrBar;
     }
   // HTF ATR cache: recompute only on a new HTF bar
   datetime htfBar = gHTFOk ? iTime(_Symbol, InpHTF, 0) : 0;
   if(gHTFOk && (htfBar != gHTFBarTime || gATRhtf <= 0.0))
     {
      double atrH = SelfATR(InpHTF, InpATRPeriod, 1);
      if(atrH > 0.0) { gATRhtf = atrH; gHTFBarTime = htfBar; }
      else
        {
         static bool warnedHtf = false;   // lazy warn: history too short → floor silently off
         if(!warnedHtf) { Print("WARN: SelfATR(HTF)=0, ATR floor/gate disabled"); warnedHtf = true; }
        }
     }
   gATReff = gLastATR;
   gATRlot = gLastATR;
   if(gHTFOk && InpHTFK > 0.0 && gATRhtf > 0.0)
     {
      double fl = InpHTFK * gATRhtf;
      if((InpFloorMode == 1 || InpFloorMode == 3) && fl > gATReff)
         gATReff = fl;
      if((InpFloorMode == 2 || InpFloorMode == 3) && fl > gATRlot)
         gATRlot = fl;
     }
   if(gLastATR <= 0.0)
     {
      gStatusReason = "WAIT_ATR";
      if(showPanel) UpdatePanel();
      return;
     }

   // Daily stop or end-of-session flatten
   if((dayBlocked && CountMyPositions() > 0) || (InpCloseOutOfSession && !InSession()))
     {
      gStatusReason = dayBlocked ? "DAY_LOSS_STOP" : "OUT_OF_SESSION";
      FlattenAll();
      if(showPanel) UpdatePanel();
      return;
     }

   // Ensure at most 1 active position (if reverse stop filled in hedging, close older leg!)
   ReconcilePositionsAndManageTrail();

   // Tick trigger (TickSniper-style): a directional tick burst crossing the
   // breakout level enters IMMEDIATELY instead of waiting for the bar close —
   // catches the impulse mid-move with a closer stop (bars path still works
   // as fallback). Same guards as the bar path: session (already returned if
   // out), hours, day stop, cooldown, spread, ATR ceiling, trend.
   if(InpTickTrigger && CountMyPositions() == 0 && EntriesAllowedNow() && SpreadOK()
      && (InpMaxEntryATR <= 0.0 || gLastATR <= InpMaxEntryATR))
     {
      UpdateTickLevels();
      PushTick();
      double askT = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      double bidT = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      // re-arm only after the price RETREATS back inside the range — otherwise
      // the crossed level re-triggers every tick after each SL exit
      double armBuf = gLastATR * 0.10;
      if(bidT < gTickHighLvl - armBuf) gTickArmUp = true;
      if(bidT > gTickLowLvl  + armBuf) gTickArmDn = true;
      int tdir = TickBurstDir();
      int dir = 0;
      if(tdir > 0 && gTickArmUp && askT > gTickHighLvl) { dir = 1;  gTickArmUp = false; }
      if(tdir < 0 && gTickArmDn && bidT < gTickLowLvl)  { dir = -1; gTickArmDn = false; }
      if(dir != 0 && TrendOK(dir))
        {
         CancelMyPendingOrders();
         flipsInBurst = 0;
         OpenInitial(dir, "ISF2_TICK");
        }
     }

   datetime barTime = iTime(_Symbol, InpTimeframe, 0);
   if(barTime == lastBarTime)
     {
      if(showPanel)
         UpdatePanel();
      return;
     }
   if(lastBarTime == 0) { lastBarTime = barTime; gStatusReason = "WAIT_FIRST_CLOSE"; if(showPanel) UpdatePanel(); return; }
   lastBarTime = barTime;

   if(!CanEnter()) { gStatusReason = "SESSION_BLOCKED"; if(showPanel) UpdatePanel(); return; }
   if(InpCalmGate > 0.0 && gATRhtf > 0.0 && gLastATR < InpCalmGate * gATRhtf)
     { gStatusReason = "CALM_GATE"; if(showPanel) UpdatePanel(); return; }
   if(DayEntriesBlocked())
     {
      gStatusReason = dayBlocked ? "DAY_LOSS_STOP" : "AFTER_LOSS_STOP";
      if(showPanel) UpdatePanel();
      return;
     }
   if(TimeCurrent() < cooldownUntil) { gStatusReason = "COOLDOWN"; if(showPanel) UpdatePanel(); return; }

   // If already holding a position or pending straddle, nothing new to start on bar
   if(CountMyPositions() > 0)
     {
      gStatusReason = "IN_POSITION";
      if(showPanel) UpdatePanel();
      return;
     }

   // In FLIP_ALWAYS, immediately open if flat inside session
   if(InpMode == FLIP_ALWAYS)
     {
      // Audit 5.1: execution filters apply to ALL modes — no unprotected entries.
      if(!SpreadOK())
        {
         gStatusReason = "WIDE_SPREAD";
         if(showPanel) UpdatePanel();
         return;
        }
      if(InpMaxEntryATR > 0.0 && gLastATR > InpMaxEntryATR)
        {
         gStatusReason = "ATR_GT_MAX";
         if(showPanel) UpdatePanel();
         return;
        }
      // NOTE (audit 5.3): with no position the entry direction is the colour of
      // the last closed bar; with a position the flip direction comes from the
      // trailing reverse stop. Asymmetric by design — not a pure SAR chain.
      CancelMyPendingOrders();
      int dir = (iClose(_Symbol, InpTimeframe, 1) >= iOpen(_Symbol, InpTimeframe, 1)) ? 1 : -1;
      OpenInitial(dir);
      gStatusReason = "FLIP_ALWAYS_OPEN";
      if(showPanel) UpdatePanel();
      return;
     }

   // Impulse / Breakout check on closed bar
   if(!SpreadOK())
     {
      gStatusReason = "WIDE_SPREAD";
      if(showPanel) UpdatePanel();
      return;
     }
   if(InpMaxEntryATR > 0.0 && gLastATR > InpMaxEntryATR)
     {
      gStatusReason = "ATR_GT_MAX";
      if(showPanel) UpdatePanel();
      return;
     }

   int sig = DetectImpulseSignal();
   // B: manage the unfilled pullback limit (timeout / superseded by opposite signal)
   if(InpPullbackEntry)
      ManagePullbackOrder(sig);

   if(sig != 0)
     {
      if(!TrendOK(sig))
        {
         gStatusReason = "D1_TREND_BLOCKED";
         if(showPanel) UpdatePanel();
         return;
        }
      if(InpPullbackEntry)
        {
         // B: park a limit order into the retrace instead of chasing the close.
         ulong ptk = 0; int pdir = 0; double ppx = 0.0;
         FindMyPendingOrder(ptk, pdir, ppx);
         if(ptk == 0)
           {
            flipsInBurst = 0;
            gStatusReason = (sig > 0) ? "SIGNAL_BUY_PB" : "SIGNAL_SELL_PB";
            PlacePullbackOrder(sig);
           }
        }
      else
        {
         CancelMyPendingOrders();
         flipsInBurst = 0;
         gStatusReason = (sig > 0) ? "SIGNAL_BUY" : "SIGNAL_SELL";
         OpenInitial(sig);
        }
     }
   if(showPanel) UpdatePanel();
  }

//+------------------------------------------------------------------+
void ReconcilePositionsAndManageTrail()
  {
   // Gather open positions for this symbol & magic (oldest first / newest first)
   int posCnt = 0;
   ulong  tickets[8];
   int    dirs[8];
   double entries[8];
   double vols[8];
   datetime times[8];

   for(int i = PositionsTotal() - 1; i >= 0 && posCnt < 8; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      tickets[posCnt] = tk;
      dirs[posCnt]    = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
      entries[posCnt] = PositionGetDouble(POSITION_PRICE_OPEN);
      vols[posCnt]    = PositionGetDouble(POSITION_VOLUME);
      times[posCnt]   = (datetime)PositionGetInteger(POSITION_TIME);
      posCnt++;
     }

   // If reverse pending order just triggered while old leg was open -> close the OLD leg!
   if(posCnt >= 2)
     {
      int newestIdx = 0;
      for(int i = 1; i < posCnt; i++)
         if(times[i] > times[newestIdx] || (times[i] == times[newestIdx] && tickets[i] > tickets[newestIdx]))
            newestIdx = i;

      // Audit 2.2: verify the closes actually executed before counting the flip.
      bool allClosed = true;
      for(int i = 0; i < posCnt; i++)
        {
         if(i == newestIdx) continue;
         bool closed = trade.PositionClose(tickets[i], InpSlippagePoints);
         uint rc = trade.ResultRetcode();
         if(!closed || (rc != TRADE_RETCODE_DONE && rc != TRADE_RETCODE_DONE_PARTIAL))
            allClosed = false;
        }
      if(!allClosed)
         return;                     // retry on the next tick, counters untouched

      flipsInBurst++;                // count only a fully applied flip
      gLastPosTicket   = tickets[newestIdx];
      gLastPosDir      = dirs[newestIdx];
      gLastPosEntry    = entries[newestIdx];
      gBestTrailAnchor = gLastPosEntry;
      // Audit 2.1: full per-position state reset on adoption of the new leg.
      gStructStopPrice = ComputeSwingStop(gLastPosDir, gLastPosEntry);
      gPartialTaken    = false;
      return;
     }

   if(posCnt == 0)
     {
      if(gLastPosTicket != 0)
        {
         // Position closed (e.g. SL hit in TRAIL_NO_FLIP or burst limit)
         gLastPosTicket = 0;
         gLastPosDir    = 0;
         CancelMyPendingOrders();
        }
      return;
     }

   // Exactly 1 position open
   ulong  tk    = tickets[0];
   int    dir   = dirs[0];
   double entry = entries[0];
   double vol   = vols[0];

   if(tk != gLastPosTicket)
     {
      // Audit follow-up: if the adopted leg is OPPOSITE to the tracked one, the
      // previous leg died by its protective SL while the reverse stop order
      // fired on the same tick — that IS a flip and must consume the burst
      // limit, otherwise chains leak past InpMaxFlipsInBurst (PF 0.67 tail).
      if(gLastPosDir != 0 && dir == -gLastPosDir)
         flipsInBurst++;
      gLastPosTicket   = tk;
      gLastPosDir      = dir;
      gLastPosEntry    = entry;
      gBestTrailAnchor = entry;
      gStructStopPrice = ComputeSwingStop(dir, entry);
      gPartialTaken    = false;
     }

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double spread = ask - bid;
   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;

   // Update best anchor
   if(dir > 0 && bid > gBestTrailAnchor) gBestTrailAnchor = bid;
   if(dir < 0 && ask < gBestTrailAnchor) gBestTrailAnchor = ask;

   double openMove = (dir > 0) ? (gBestTrailAnchor - entry) : (entry - gBestTrailAnchor);
   double curMove  = (dir > 0) ? (bid - entry) : (entry - ask);

   // Trail yardstick: gATReff (canon) or percent-of-price of the best anchor
   // when InpTrailPPM > 0 — the same stage multipliers, scale-free unit.
   // Mode 1 takes the TIGHTER of the two — the trail tightens on vol spikes.
   double ppmUnit = (gBestTrailAnchor * InpTrailPPM / 10000.0);
   double unit = (InpTrailPPM > 0) ? ((InpTrailPPMMode == 1) ? MathMin(gATReff, ppmUnit) : ppmUnit) : gATReff;

   // Partial Take Profit once when trade reaches +InpPartialTP_ATR
   // Partial TP uses the same effective ATR as the trail machinery so that
   // the partial and the accel trail stay consistently ordered (no partial
   // firing before the trail accel window on floored days).
   if(InpPartialTP_ATR > 0.0 && !gPartialTaken && curMove >= unit * InpPartialTP_ATR)
     {
      double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
      double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
      if(stepLot <= 0.0) stepLot = 0.01;
      double closeVol = MathFloor((vol * (InpPartialPct / 100.0)) / stepLot) * stepLot;
      closeVol = NormalizeDouble(closeVol, VolDigits());
      double remVol   = NormalizeDouble(vol - closeVol, VolDigits());
      if(closeVol >= minLot && remVol >= minLot)
        {
         if(ExecOK(trade.PositionClosePartial(tk, closeVol, InpSlippagePoints), "PARTIAL_TP"))
           {
            gPartialTaken = true;
            vol = remVol;
           }
         // on failure gPartialTaken stays false -> retry on the next tick
        }
      else
         gPartialTaken = true;   // remainder too small to split — partial degenerates
     }

   bool accelerated = (openMove >= unit * InpAccelProfitATR);
   bool superTight  = (InpSuperTightATR > 0.0 && openMove >= unit * InpBigProfitATR);

   // Trail unit: ATR (canon) or percent-of-price (scale-free, InpTrailPPM).
   // Stage multipliers (InpTrailATR/TightTrailATR/...) keep their meaning in
   // either unit — geometry shape is unchanged, only the yardstick changes.
   double baseTrail = (InpFixedTrailPrice > 0.0) ? InpFixedTrailPrice : (unit * InpTrailATR);
   if(InpMinStopPrice > 0.0) baseTrail = MathMax(baseTrail, InpMinStopPrice);
   double tightTrail = (InpFixedTightPrice > 0.0) ? InpFixedTightPrice : (unit * InpTightTrailATR);

   double rawTrail = superTight ? (unit * InpSuperTightATR) : (accelerated ? tightTrail : baseTrail);
   double spreadFloor = spread * (superTight ? 1.5 : (accelerated ? MathMax(1.8, InpMinTrailSpreadMult * 0.7) : InpMinTrailSpreadMult));
   double trailDist = MathMax(rawTrail, MathMax(spreadFloor, minStops + spread + 5.0 * _Point));

   double desiredStop = (dir > 0) ? NormalizeDouble(gBestTrailAnchor - trailDist, _Digits)
                                  : NormalizeDouble(gBestTrailAnchor + trailDist, _Digits);

   // Breakeven lock once openMove reaches +InpBreakEvenATR.
   // NOTE: uses gATReff (ATR with floor), NOT raw gLastATR — when comparing
   // floor modes, BE triggers earlier on floored days by design (keep equal
   // geometry across modes: compare with the same k, not the same absolute px).
   if(InpBreakEvenATR > 0.0 && openMove >= gATReff * InpBreakEvenATR)
     {
      double bePad = MathMax(spread + 5.0 * _Point, gATReff * 0.05);
      double bePx  = (dir > 0) ? NormalizeDouble(entry + bePad, _Digits)
                               : NormalizeDouble(entry - bePad, _Digits);
      if(dir > 0 && bePx < bid - minStops) desiredStop = MathMax(desiredStop, bePx);
      if(dir < 0 && bePx > ask + minStops) desiredStop = MathMin(desiredStop, bePx);
     }

   // Anchor at structural swing low/high until profit accelerates
   if(InpUseSwingStop && !accelerated && gStructStopPrice > 0.0)
     {
      if(dir > 0 && gStructStopPrice < bid - minStops)
         desiredStop = MathMin(desiredStop, gStructStopPrice);
      else if(dir < 0 && gStructStopPrice > ask + minStops)
         desiredStop = MathMax(desiredStop, gStructStopPrice);
     }

   // Decide whether next exit should FLIP (pending reverse stop order) or just CLOSE (position SL).
   // Audit 1.3 / 5.1 / 5.2: a flip OPENS a new position, so every entry guard —
   // session window, day stops, cooldown, spread, ATR ceiling — gates it too.
   // Management of the existing position (SL trail) is never blocked by these.
   bool allowFlip = EntriesAllowedNow() &&
                    ((InpMode == FLIP_ALWAYS) ||
                     (InpMode == FLIP_IMPULSE_SMART && flipsInBurst < InpMaxFlipsInBurst && consecLosses < InpMaxWhipsawLosses));
   if(InpD1TrendFilter && InpD1GateFlips)
      allowFlip = allowFlip && TrendOK(-dir);   // a flip opens -dir: it must match the daily trend too
   if(!SpreadOK() || (InpMaxEntryATR > 0.0 && gLastATR > InpMaxEntryATR))
      allowFlip = false;                        // execution filters apply to flips as well

   if(!allowFlip)
     {
      // Cancel any stray pending order and trail position SL cleanly
      CancelMyPendingOrders();
      if(PositionSelectByTicket(tk))
        {
         double curSL = PositionGetDouble(POSITION_SL);
         bool better = (dir > 0 && (curSL == 0.0 || desiredStop > curSL + gATReff * InpTrailStepATR) && desiredStop < bid - minStops) ||
                       (dir < 0 && (curSL == 0.0 || desiredStop < curSL - gATReff * InpTrailStepATR) && desiredStop > ask + minStops);
         if(better)
            ExecOK(trade.PositionModify(tk, desiredStop, 0.0), "TRAIL_MODIFY");
        }
      return;
     }

   // Ensure position SL is cleared (flip happens via pending reverse STOP order!) or kept wide safety SL
   double safetySL = (dir > 0) ? NormalizeDouble(desiredStop - trailDist * 1.5, _Digits)
                               : NormalizeDouble(desiredStop + trailDist * 1.5, _Digits);
   if(PositionSelectByTicket(tk))
     {
      double curSL = PositionGetDouble(POSITION_SL);
      if(curSL == 0.0 || (dir > 0 && safetySL > curSL + gATReff * 0.5) || (dir < 0 && safetySL < curSL - gATReff * 0.5))
         ExecOK(trade.PositionModify(tk, safetySL, 0.0), "SAFETY_SL_MODIFY");
     }

   // Manage pending reverse STOP order
   ulong  pendTk  = 0;
   double pendPx  = 0.0;
   int    pendDir = 0;
   FindMyPendingOrder(pendTk, pendDir, pendPx);

   int wantPendDir = -dir;
   if(pendTk != 0 && pendDir != wantPendDir)
     {
      if(ExecOK(trade.OrderDelete(pendTk), "FLIP_ORDER_DELETE"))
         pendTk = 0;
      else
         return;   // stale opposite order still alive — do not place a second one
     }

   double step = MathMax(_Point * 5.0, gATReff * InpTrailStepATR);
   if(pendTk == 0)
     {
      double lot = ComputeLot(trailDist);
      if(lot <= 0.0) return;   // audit 3.1: refuse a flip order whose lot breaks the risk budget
      // Audit 1.2: the reverse stop order carries its own protective SL so the
      // flipped leg is protected from the very first tick after execution,
      // even if the terminal reconnects late.
      double slFlip = (wantPendDir < 0) ? NormalizeDouble(desiredStop + trailDist, _Digits)
                                        : NormalizeDouble(desiredStop - trailDist, _Digits);
      if(wantPendDir < 0 && desiredStop < bid - minStops)
         ExecOK(trade.SellStop(lot, desiredStop, _Symbol, slFlip, 0.0, ORDER_TIME_GTC, 0, "ISF2_FLIP"), "SELLSTOP_PLACE");
      else if(wantPendDir > 0 && desiredStop > ask + minStops)
         ExecOK(trade.BuyStop(lot, desiredStop, _Symbol, slFlip, 0.0, ORDER_TIME_GTC, 0, "ISF2_FLIP"), "BUYSTOP_PLACE");
     }
   else
     {
      bool moveOrder = (wantPendDir < 0 && desiredStop > pendPx + step && desiredStop < bid - minStops) ||
                       (wantPendDir > 0 && desiredStop < pendPx - step && desiredStop > ask + minStops);
      if(moveOrder)
        {
         double slFlip = (wantPendDir < 0) ? NormalizeDouble(desiredStop + trailDist, _Digits)
                                           : NormalizeDouble(desiredStop - trailDist, _Digits);
         ExecOK(trade.OrderModify(pendTk, desiredStop, slFlip, 0.0, ORDER_TIME_GTC, 0), "FLIP_ORDER_MODIFY");   // keep the SL on modify
        }
     }
  }

//+------------------------------------------------------------------+
double ComputeSwingStop(int dir, double entry)
  {
   if(!InpUseSwingStop || InpSwingBars < 1)
      return(0.0);
   MqlRates r[];
   ArraySetAsSeries(r, true);
   int cnt = CopyRates(_Symbol, InpTimeframe, 1, InpSwingBars, r);
   if(cnt < 1) return(0.0);
   double pad = gLastATR * 0.25;
   if(dir > 0)
     {
      double lo = r[0].low;
      for(int i = 1; i < cnt; i++) if(r[i].low < lo) lo = r[i].low;
      double s = NormalizeDouble(lo - pad, _Digits);
      return((s < entry) ? s : 0.0);
     }
   double hi = r[0].high;
   for(int i = 1; i < cnt; i++) if(r[i].high > hi) hi = r[i].high;
   double s = NormalizeDouble(hi + pad, _Digits);
   return((s > entry) ? s : 0.0);
  }

//+------------------------------------------------------------------+
//| B: pullback entry — limit order into a retrace of the impulse    |
//| bar instead of a market chase. Protective SL beyond the impulse  |
//| extreme; unfilled orders expire after InpPullbackBars bars.      |
//+------------------------------------------------------------------+
void PlacePullbackOrder(const int sig)
  {
   MqlRates r[];
   ArraySetAsSeries(r, true);
   if(CopyRates(_Symbol, InpTimeframe, 1, 1, r) < 1)
      return;
   double barRange = r[0].high - r[0].low;
   if(barRange <= 0.0) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double spread = ask - bid;
   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;

   // Limit level: InpPullbackPct retrace of the impulse bar, measured from
   // its extreme back towards its origin.
   double level = (sig > 0) ? r[0].high - barRange * (InpPullbackPct / 100.0)
                            : r[0].low + barRange * (InpPullbackPct / 100.0);
   level = NormalizeDouble(level, _Digits);

   // Protective SL beyond the impulse extreme (structure invalidation).
   double slPx = (sig > 0) ? NormalizeDouble(r[0].low - 0.3 * gATReff, _Digits)
                           : NormalizeDouble(r[0].high + 0.3 * gATReff, _Digits);

   if(sig > 0 && (level >= bid - minStops || slPx >= level))
     { gStatusReason = "PB_LEVEL_INVALID"; return; }
   if(sig < 0 && (level <= ask + minStops || slPx <= level))
     { gStatusReason = "PB_LEVEL_INVALID"; return; }

   double stopDist = MathMax(MathAbs(level - slPx), spread * InpMinTrailSpreadMult);
   double lot = ComputeLot(stopDist);
   if(lot <= 0.0) return;

   bool ok = (sig > 0)
             ? trade.BuyLimit(lot, level, _Symbol, slPx, 0.0, ORDER_TIME_GTC, 0, "ISF2_PB")
             : trade.SellLimit(lot, level, _Symbol, slPx, 0.0, ORDER_TIME_GTC, 0, "ISF2_PB");
   if(ExecOK(ok, "PB_LIMIT_PLACE"))
      gPbPlaceBar = iTime(_Symbol, InpTimeframe, 0);
  }

//+------------------------------------------------------------------+
//| B: timeout / supersede management for the pullback limit.        |
//+------------------------------------------------------------------+
void ManagePullbackOrder(const int newSig)
  {
   ulong ptk = 0; int pdir = 0; double ppx = 0.0;
   FindMyPendingOrder(ptk, pdir, ppx);
   if(ptk == 0) { gPbPlaceBar = 0; return; }

   bool expired = false;
   if(gPbPlaceBar > 0)
     {
      int alive = (int)((iTime(_Symbol, InpTimeframe, 0) - gPbPlaceBar) / PeriodSeconds(InpTimeframe));
      expired = (alive >= InpPullbackBars);
     }
   if(expired || (newSig != 0 && newSig != pdir))
     {
      if(ExecOK(trade.OrderDelete(ptk), "PB_ORDER_EXPIRE"))
         gPbPlaceBar = 0;
     }
  }

//+------------------------------------------------------------------+
void OpenInitial(int dir, string why = "ISF2_INIT")
  {
   if(!TrendOK(dir))
     {
      gStatusReason = "D1_TREND_BLOCKED";
      return;
     }
   if(InpEntryImpulseMin > 0.0 || InpEntryImpulseMax > 0.0)
     {
      double impulse = CurrentImpulseRatio();
      if(InpEntryImpulseMin > 0.0 && impulse < InpEntryImpulseMin)
        {
         gStatusReason = "IMPULSE_TOO_SMALL";
         return;
        }
      if(InpEntryImpulseMax > 0.0 && impulse > InpEntryImpulseMax)
        {
         gStatusReason = "IMPULSE_TOO_BIG";
         return;
        }
     }

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double spread = ask - bid;
   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;
   double px = (dir > 0) ? ask : bid;
   double unitInit = (InpTrailPPM > 0) ? (px * InpTrailPPM / 10000.0) : gATReff;
   double baseTrail = (InpFixedTrailPrice > 0.0) ? InpFixedTrailPrice : (unitInit * InpTrailATR);
   if(InpMinStopPrice > 0.0) baseTrail = MathMax(baseTrail, InpMinStopPrice);
   double trailDist = MathMax(baseTrail, MathMax(spread * InpMinTrailSpreadMult, minStops + spread + 5.0 * _Point));
   if(InpUseSwingStop)
     {
      double sw = ComputeSwingStop(dir, px);
      if(sw > 0.0)
         trailDist = MathMax(trailDist, MathAbs(px - sw));
     }
   double lot = ComputeLot(trailDist);
   if(lot <= 0.0) return;

   // Audit 1.2: open WITH a protective SL — never leave a naked position
   // between entry and the first trailing tick.
   double slPx = (dir > 0) ? NormalizeDouble(px - trailDist, _Digits)
                           : NormalizeDouble(px + trailDist, _Digits);

   bool ok = (dir > 0)
             ? trade.Buy(lot, _Symbol, px, slPx, 0.0, why)
             : trade.Sell(lot, _Symbol, px, slPx, 0.0, why);
   // Audit 3.2: a true return from CTrade still needs a retcode check.
   uint rc = trade.ResultRetcode();
   if(ok && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_DONE_PARTIAL))
     {
      gLastPosTicket   = 0; // picked up on next check
      gBestTrailAnchor = px;
      // dayEntries is incremented in OnTradeTransaction on the real DEAL_ENTRY_IN
     }
   else
      gStatusReason = StringFormat("OPEN_FAILED_rc%u", rc);
  }

//+------------------------------------------------------------------+
int DetectImpulseSignal()
  {
   MqlRates r[];
   ArraySetAsSeries(r, true);
   int need = MathMax(InpBreakoutBars + 4, InpVolLookback + 3);
   if(CopyRates(_Symbol, InpTimeframe, 1, need, r) < need)
      return(0);

   double barRange = r[0].high - r[0].low;
   gLastBarRange = barRange;
   gLastZVol = 0.0;
   if(barRange < gLastATR * InpMinImpulseATR)
     {
      gStatusReason = "WAIT_IMPULSE_RNG";
      return(0);
     }

   // Log-normal tick volume z-score check
   if(InpMinImpulseVolZ > -90.0)
     {
      double sum = 0.0;
      for(int i = 1; i <= InpVolLookback; i++)
         sum += MathLog((double)MathMax(1, (long)r[i].tick_volume));
      double mu = sum / InpVolLookback;
      double var = 0.0;
      for(int i = 1; i <= InpVolLookback; i++)
        {
         double d = MathLog((double)MathMax(1, (long)r[i].tick_volume)) - mu;
         var += d * d;
        }
      double sig = MathSqrt(MathMax(1e-9, var / InpVolLookback));
      double zVol = (MathLog((double)MathMax(1, (long)r[0].tick_volume)) - mu) / sig;
      gLastZVol = zVol;
      if(zVol < InpMinImpulseVolZ)
        {
         gStatusReason = "WAIT_VOL_Z";
         return(0);
        }
     }

   // Breakout of prior N bars
   double hi = r[1].high, lo = r[1].low;
   for(int i = 2; i <= InpBreakoutBars; i++)
     {
      if(r[i].high > hi) hi = r[i].high;
      if(r[i].low  < lo) lo = r[i].low;
     }

   double body = r[0].close - r[0].open;
   if(r[0].close > hi && body > barRange * 0.45)
      return(1);
   if(r[0].close < lo && -body > barRange * 0.45)
      return(-1);
   gStatusReason = "WAIT_BREAKOUT";
   return(0);
  }

//+------------------------------------------------------------------+
double RiskMultiplier()
  {
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity > gPeakEquity || gPeakEquity <= 0.0)
      gPeakEquity = equity;
   // Audit 3.4: persist the peak across restarts (terminal global variables).
   if(!MQLInfoInteger(MQL_TESTER))
      GlobalVariableSet(StringFormat("ISF2_%s_%I64d_peakEq", _Symbol, InpMagic), gPeakEquity);
   if(InpDDCutStartPct <= 0.0 || gPeakEquity <= 0.0)
      return(1.0);
   double dd = (gPeakEquity - equity) / gPeakEquity * 100.0;
   return(dd >= InpDDCutStartPct ? MathMax(0.05, InpDDCutFactor) : 1.0);
  }

//+------------------------------------------------------------------+
double ComputeLot(double stopDistPrice)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0.0) stepLot = 0.01;

   if(InpFixedLot > 0.0)
     {
      double l = MathFloor(InpFixedLot / stepLot) * stepLot;
      l = MathMax(minLot, MathMin(maxLot, NormalizeDouble(l, 2)));
      // Audit (Fixed Lot): even a fixed lot must respect the risk budget at the
      // actual stop distance — cap it; if even minLot busts the budget, refuse.
      double tickSizeF = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      double tickValF  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
      if(tickSizeF <= 0.0 || tickValF <= 0.0 || stopDistPrice <= 0.0)
         return(0.0);
      double riskMoneyF = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0) * RiskMultiplier();
      double denomStopF = MathMax(stopDistPrice, gATRlot * InpTrailATR);
      double moneyPerLotF = (denomStopF / tickSizeF) * tickValF;
      if(moneyPerLotF <= 0.0)
         return(0.0);
      double capLot = (riskMoneyF / moneyPerLotF);
      if(capLot < minLot)
        {
         PrintFormat("ISF2 RISK REFUSE: fixed lot %.2f would exceed risk budget (cap %.2f, min %.2f)", l, capLot, minLot);
         return(0.0);
        }
      double capped = NormalizeDouble(MathFloor(MathMin(l, capLot) / stepLot) * stepLot, 2);
      if(capped < l)
         PrintFormat("ISF2 RISK CAP: fixed lot %.2f -> %.2f (risk budget)", l, capped);
      return(capped);
     }

   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   // Audit 3.1: broken symbol properties or a bad stop distance -> REFUSE the
   // entry (return 0), never fall back to minLot at an uncontrolled risk.
   if(tickSize <= 0.0 || tickVal <= 0.0 || stopDistPrice <= 0.0)
      return(0.0);

   double riskMoney = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0) * RiskMultiplier();
   // Lot denominator uses gATRlot (floored on calm days in modes 2/3): the
   // trail geometry stays untouched, only the position size de-leverages.
   double denomStop = MathMax(stopDistPrice, gATRlot * InpTrailATR);
   double moneyPerLot = (denomStop / tickSize) * tickVal;
   if(moneyPerLot <= 0.0)
      return(0.0);

   double raw = MathFloor((riskMoney / moneyPerLot) / stepLot) * stepLot;
   // Audit 3.1: if even the min lot exceeds the risk budget — skip the entry.
   if(raw < minLot)
      return(0.0);
   return(MathMin(maxLot, NormalizeDouble(raw, 2)));
  }

//+------------------------------------------------------------------+
int CountMyPositions()
  {
   int c = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagic)
         c++;
     }
   return(c);
  }

//+------------------------------------------------------------------+
void FindMyPendingOrder(ulong &tk, int &dir, double &px)
  {
   tk = 0; dir = 0; px = 0.0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong otk = OrderGetTicket(i);
      if(otk == 0) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol || OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      long ot = OrderGetInteger(ORDER_TYPE);
      if(ot == ORDER_TYPE_BUY_STOP || ot == ORDER_TYPE_SELL_STOP)
        {
         tk  = otk;
         dir = (ot == ORDER_TYPE_BUY_STOP) ? 1 : -1;
         px  = OrderGetDouble(ORDER_PRICE_OPEN);
         return;
        }
     }
  }

//+------------------------------------------------------------------+
void CancelMyPendingOrders()
  {
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong otk = OrderGetTicket(i);
      if(otk == 0) continue;
      if(OrderGetString(ORDER_SYMBOL) == _Symbol && OrderGetInteger(ORDER_MAGIC) == InpMagic)
        {
         bool ok = trade.OrderDelete(otk);
         if(!ok)
            PrintFormat("ISF2 EXEC FAIL CANCEL_ORDER #%I64u: retcode=%u", otk, trade.ResultRetcode());
        }
     }
  }

//+------------------------------------------------------------------+
void FlattenAll()
  {
   CancelMyPendingOrders();
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagic)
         trade.PositionClose(tk, InpSlippagePoints);
     }
   gLastPosTicket = 0;
  }

//+------------------------------------------------------------------+
bool SpreadOK()
  {
   double sp = SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(gLastATR > 0.0 && InpMaxSpreadATR > 0.0 && (sp / gLastATR) > InpMaxSpreadATR)
      return(false);
   return(true);
  }

//+------------------------------------------------------------------+
bool DayEntriesBlocked()
  {
   if(dayBlocked)
      return(true);
   if(InpMaxConsecLossDay > 0 && dayLossStreak >= InpMaxConsecLossDay)
      return(true);
   if(InpMaxTradesDay > 0 && dayEntries >= InpMaxTradesDay)
      return(true);
   return(false);
  }

//+------------------------------------------------------------------+
void RebuildDayState()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   t.hour = 0; t.min = 0; t.sec = 0;
   datetime today = StructToTime(t);
   if(today != dayStamp)
     {
      dayStamp = today;
      dayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
      dayBlocked = false;
      consecLosses = 0;
      dayLossStreak = 0;
      dayEntries = 0;
     }
   if(dayStartEquity > 0.0)
     {
      double dd = (dayStartEquity - AccountInfoDouble(ACCOUNT_EQUITY)) / dayStartEquity * 100.0;
      // Audit 1.4: 0 must DISABLE the daily stop, not block everything.
      if(InpMaxDailyLossPct > 0.0 && dd >= InpMaxDailyLossPct)
         dayBlocked = true;
     }
  }

//+------------------------------------------------------------------+
double CurrentImpulseRatio()
  {
   if(gLastATR <= 0.0)
      return(0.0);
   MqlRates r[];
   ArraySetAsSeries(r, true);
   if(CopyRates(_Symbol, InpTimeframe, 1, 2, r) < 2)
      return(0.0);
   return((r[0].high - r[0].low) / gLastATR);
  }

//+------------------------------------------------------------------+
void CaptureEntryFeatures()
  {
   MqlDateTime t;
   SessionClock(t);                       // journal hour is MSK for the audit
   fHour = t.hour;
   fDow  = t.day_of_week;
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   fSpread = (ask - bid) / _Point;
   fATR    = gLastATR;
   fATRhtf = gATRhtf;
   fRatio  = (gATRhtf > 0.0) ? gLastATR / gATRhtf : 0.0;
   fZVol   = gLastZVol;
   fSpreadATR = (fATR > 0.0) ? (ask - bid) / fATR : 0.0;

   MqlRates r[];
   ArraySetAsSeries(r, true);
   if(CopyRates(_Symbol, InpTimeframe, 1, 5, r) >= 2 && fATR > 0.0)
      fImpRange = (r[0].high - r[0].low) / fATR;
   else
      fImpRange = 0.0;

   datetime dayStart = TimeCurrent() - (TimeCurrent() % 86400);
   int first = iBarShift(_Symbol, InpTimeframe, dayStart, false);
   double dayHigh = 0.0, dayLow = 0.0;
   for(int i = 0; i <= first; i++)
     {
      double h = iHigh(_Symbol, InpTimeframe, i);
      double l = iLow(_Symbol, InpTimeframe, i);
      if(h > dayHigh) dayHigh = h;
      if(dayLow == 0.0 || l < dayLow) dayLow = l;
     }
   double dayRange = dayHigh - dayLow;
   fDayRangeATR = (fATR > 0.0) ? dayRange / fATR : 0.0;
   double dayOpen = iOpen(_Symbol, InpTimeframe, first);
   fDayEff = (dayRange > 0.0) ? MathAbs(ask - dayOpen) / dayRange : 0.0;
  }

//+------------------------------------------------------------------+
//| Entry permission for ANY new position, initial or flip (audit 1.3) |
//+------------------------------------------------------------------+
bool EntriesAllowedNow()
  {
   if(!CanEnter()) return(false);
   if(DayEntriesBlocked()) return(false);
   if(TimeCurrent() < cooldownUntil) return(false);
   return(true);
  }

//+------------------------------------------------------------------+
//| Per-position tracking helpers (audit 1.5 / 7.2)                  |
//+------------------------------------------------------------------+
int PosSlot(const ulong pid)
  {
   for(int i = 0; i < pPosCount; i++)
      if(pIds[i] == pid) return(i);
   return(-1);
  }

void RemovePosSlot(const int slot)
  {
   if(slot < 0 || slot >= pPosCount) return;
   for(int i = slot; i < pPosCount - 1; i++)
     {
      pIds[i] = pIds[i + 1];  pEntryTm[i] = pEntryTm[i + 1];
      pVol[i] = pVol[i + 1];  pPrice[i] = pPrice[i + 1];
      pPnl[i] = pPnl[i + 1];  pComm[i] = pComm[i + 1];  pSwap[i] = pSwap[i + 1];
      pATR[i] = pATR[i + 1];  pZVol[i] = pZVol[i + 1];
      pSpread[i] = pSpread[i + 1]; pSpreadATR[i] = pSpreadATR[i + 1];
      pImpR[i] = pImpR[i + 1]; pDayR[i] = pDayR[i + 1]; pDayEff[i] = pDayEff[i + 1];
      pATRhtf[i] = pATRhtf[i + 1]; pRatio[i] = pRatio[i + 1]; pATRlot[i] = pATRlot[i + 1];
      pHour[i] = pHour[i + 1];  pDow[i] = pDow[i + 1];
      pComment[i] = pComment[i + 1];
     }
   pPosCount--;
  }

bool PositionStillOpen(const ulong pid)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetInteger(POSITION_IDENTIFIER) == (long)pid)
         return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Consecutive losing CLOSED positions in [from..now], counted      |
//| from the newest backwards (audit 1.5 aggregation semantics).      |
//+------------------------------------------------------------------+
int TrailingConsecLosses(const datetime from)
  {
   if(!HistorySelect(from, TimeCurrent() + 60)) return(0);
   int total = HistoryDealsTotal();
   // pass 1: aggregate net per position id, keep the last deal time per id
   ulong  ids[];    double nets[];  datetime lastTm[];
   int    n = 0;
   for(int i = 0; i < total; i++)
     {
      ulong dl = HistoryDealGetTicket(i);
      if(HistoryDealGetInteger(dl, DEAL_MAGIC) != InpMagic) continue;
      if(HistoryDealGetString(dl, DEAL_SYMBOL) != _Symbol) continue;
      ulong pid = (ulong)HistoryDealGetInteger(dl, DEAL_POSITION_ID);
      int slot = -1;
      for(int j = 0; j < n; j++) if(ids[j] == pid) { slot = j; break; }
      if(slot < 0)
        {
         slot = n++;
         ArrayResize(ids, n); ArrayResize(nets, n); ArrayResize(lastTm, n);
         ids[slot] = pid; nets[slot] = 0.0; lastTm[slot] = 0;
        }
      nets[slot] += HistoryDealGetDouble(dl, DEAL_PROFIT) +
                    HistoryDealGetDouble(dl, DEAL_COMMISSION) +
                    HistoryDealGetDouble(dl, DEAL_SWAP);
      datetime dt = (datetime)HistoryDealGetInteger(dl, DEAL_TIME);
      if(dt > lastTm[slot]) lastTm[slot] = dt;
     }
   // pass 2: order closed positions by their last deal time (newest first),
   // count trailing negative nets (still-open positions excluded below)
   int streak = 0;
   while(true)
     {
      // find the newest position not yet counted
      int    best = -1;
      for(int j = 0; j < n; j++)
        {
         if(lastTm[j] <= 0) continue;
         if(best < 0 || lastTm[j] > lastTm[best]) best = j;
        }
      if(best < 0) break;
      datetime tm = lastTm[best];
      lastTm[best] = 0;                      // mark as counted
      if(PositionStillOpen(ids[best])) continue;  // not closed yet — skip
      if(nets[best] < 0.0) streak++;
      else break;
     }
   return(streak);
  }

//+------------------------------------------------------------------+
//| Restore guard state after a terminal restart (audit 2.3 / 3.4).   |
//| Tester passes start clean, so nothing to restore there.           |
//+------------------------------------------------------------------+
void RestoreStateFromHistory()
  {
   if(MQLInfoInteger(MQL_TESTER))
     {
      gPeakEquity = AccountInfoDouble(ACCOUNT_EQUITY);
      return;
     }

   string gvPeak = StringFormat("ISF2_%s_%I64d_peakEq", _Symbol, InpMagic);
   gPeakEquity = GlobalVariableCheck(gvPeak) ? GlobalVariableGet(gvPeak)
                                             : AccountInfoDouble(ACCOUNT_EQUITY);
   string gvCd = StringFormat("ISF2_%s_%I64d_cooldown", _Symbol, InpMagic);
   if(GlobalVariableCheck(gvCd))
      cooldownUntil = (datetime)GlobalVariableGet(gvCd);

   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   t.hour = 0; t.min = 0; t.sec = 0;
   datetime dayStart = StructToTime(t);

   // today's entries (real executions, incl. flips) and the day-open equity
   double realizedToday = 0.0;
   if(HistorySelect(dayStart, TimeCurrent() + 60))
     {
      int total = HistoryDealsTotal();
      for(int i = 0; i < total; i++)
        {
         ulong dl = HistoryDealGetTicket(i);
         if(HistoryDealGetInteger(dl, DEAL_MAGIC) != InpMagic) continue;
         if(HistoryDealGetString(dl, DEAL_SYMBOL) != _Symbol) continue;
         if((int)HistoryDealGetInteger(dl, DEAL_ENTRY) == DEAL_ENTRY_IN)
            dayEntries++;
         realizedToday += HistoryDealGetDouble(dl, DEAL_PROFIT) +
                          HistoryDealGetDouble(dl, DEAL_COMMISSION) +
                          HistoryDealGetDouble(dl, DEAL_SWAP);
        }
     }
   dayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY) - realizedToday;   // approx: floating ignored
   dayStamp       = dayStart;             // prevent RebuildDayState from wiping the restored values

   // both intraday streaks use position-level aggregation over today
   int streak = TrailingConsecLosses(dayStart);
   consecLosses  = streak;
   dayLossStreak = streak;
   // flipsInBurst is NOT restored: burst counting resets on every fresh impulse
   // entry, so a restart simply starts a new burst — documented behaviour.

   PrintFormat("ImpulseStopFlipV2: state restored — dayEntries=%d consecLosses=%d dayStartEq=%.2f peakEq=%.2f",
               dayEntries, consecLosses, dayStartEquity, gPeakEquity);
  }

//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD) return;
   if(!HistoryDealSelect(trans.deal)) return;
   if(HistoryDealGetString(trans.deal, DEAL_SYMBOL) != _Symbol) return;
   if(HistoryDealGetInteger(trans.deal, DEAL_MAGIC) != InpMagic) return;

   int    entry = (int)HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
   ulong  pid   = (ulong)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID);

   if(entry == DEAL_ENTRY_IN)
     {
      // Audit 3.3: count every real execution (initial entries AND flip fills).
      dayEntries++;
      fVol = HistoryDealGetDouble(trans.deal, DEAL_VOLUME);
      CaptureEntryFeatures();            // snapshot bound to THIS position (audit 7.2)
      int slot = PosSlot(pid);
      if(slot < 0 && pPosCount < MAXPOS) { slot = pPosCount++; pPnl[slot] = 0.0; pComm[slot] = 0.0; pSwap[slot] = 0.0; }
      if(slot >= 0)
        {
         pIds[slot]     = pid;
         pEntryTm[slot] = (datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME);
         pVol[slot]     = fVol;
         pPrice[slot]   = HistoryDealGetDouble(trans.deal, DEAL_PRICE);
         pComment[slot] = HistoryDealGetString(trans.deal, DEAL_COMMENT);
         pATR[slot]  = fATR;      pZVol[slot] = fZVol;
         pSpread[slot] = fSpread; pSpreadATR[slot] = fSpreadATR;
         pImpR[slot] = fImpRange; pDayR[slot] = fDayRangeATR; pDayEff[slot] = fDayEff;
         pATRhtf[slot] = fATRhtf; pRatio[slot] = fRatio;     pATRlot[slot] = gATRlot;
         pHour[slot] = fHour;     pDow[slot]  = fDow;
        }
     }

   if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_INOUT)
     {
      int slot = PosSlot(pid);
      if(slot >= 0)
        {
         pPnl[slot]  += HistoryDealGetDouble(trans.deal, DEAL_PROFIT);
         pComm[slot] += HistoryDealGetDouble(trans.deal, DEAL_COMMISSION);
         pSwap[slot] += HistoryDealGetDouble(trans.deal, DEAL_SWAP);
        }
     }

   if(journal != INVALID_HANDLE)
     {
      string eName = (entry == DEAL_ENTRY_IN) ? "in" : ((entry == DEAL_ENTRY_OUT) ? "out" : "inout");
      string tName = (HistoryDealGetInteger(trans.deal, DEAL_TYPE) == DEAL_TYPE_BUY) ? "buy" : "sell";
      int slot = PosSlot(pid);
      double jATR = (slot >= 0) ? pATR[slot] : 0.0, jZVol = (slot >= 0) ? pZVol[slot] : 0.0;
      double jSpread = (slot >= 0) ? pSpread[slot] : 0.0, jSpreadATR = (slot >= 0) ? pSpreadATR[slot] : 0.0;
      double jImpR = (slot >= 0) ? pImpR[slot] : 0.0, jDayR = (slot >= 0) ? pDayR[slot] : 0.0;
      double jDayEff = (slot >= 0) ? pDayEff[slot] : 0.0;
      double jATRhtf = (slot >= 0) ? pATRhtf[slot] : 0.0, jRatio = (slot >= 0) ? pRatio[slot] : 0.0;
      double jATRlot = (slot >= 0) ? pATRlot[slot] : 0.0;
      int jHour = (slot >= 0) ? pHour[slot] : 0, jDow = (slot >= 0) ? pDow[slot] : 0;
      FileWrite(journal,
                TimeToString((datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME), TIME_DATE | TIME_SECONDS),
                (string)pid,
                eName, tName,
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_VOLUME), 2),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_PRICE), _Digits),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_PROFIT), 2),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_COMMISSION), 2),
                HistoryDealGetString(trans.deal, DEAL_COMMENT),
                DoubleToString(jATR, _Digits),
                DoubleToString(jZVol, 2),
                DoubleToString(jSpread, 0),
                DoubleToString(jSpreadATR, 4),
                DoubleToString(jImpR, 2),
                DoubleToString(jDayR, 2),
                DoubleToString(jDayEff, 3),
                (string)jHour,
                (string)jDow,
                DoubleToString(jATRhtf, _Digits),
                DoubleToString(jRatio, 3),
                DoubleToString(jATRlot, _Digits));
      FileFlush(journal);
     }

   // Audit 1.5: counters update ONLY on a FULLY CLOSED position, on the
   // aggregated net (profit + commissions + swap, opening commission included).
   if((entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_INOUT) && !PositionStillOpen(pid))
     {
      int slot = PosSlot(pid);
      if(slot >= 0)
        {
         double net = pPnl[slot] + pComm[slot] + pSwap[slot];
         if(net < 0.0)
           {
            consecLosses++;
            dayLossStreak++;
            // FLIP_ALWAYS deliberately never enters cooldown: pure stop-and-reverse,
            // every impulse must be able to flip the position.
            if(InpMode != FLIP_ALWAYS && consecLosses >= InpMaxWhipsawLosses)
              {
               cooldownUntil = TimeCurrent() + InpCooldownMinutes * 60;
               if(!MQLInfoInteger(MQL_TESTER))
                  GlobalVariableSet(StringFormat("ISF2_%s_%I64d_cooldown", _Symbol, InpMagic), (double)cooldownUntil);
              }
           }
         else if(net > 0.0)
           {
            consecLosses = 0;
            dayLossStreak = 0;
           }
         RemovePosSlot(slot);
        }
     }
  }

//+------------------------------------------------------------------+
void UpdatePanel()
  {
   double sp = SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID);
   Comment(StringFormat("ImpulseStopFlipV2 [%s] status=%s | sess(MSK)=%d..%d | ATR=%.2f (max=%.1f) | sp=%.2f | zV=%.2f | loss=%d/%d",
                        EnumToString(InpMode), gStatusReason,
                        InpSessionStart, InpSessionEnd,
                        gLastATR, InpMaxEntryATR, sp, gLastZVol, consecLosses, flipsInBurst));
  }
//+------------------------------------------------------------------+
