//+------------------------------------------------------------------+
//|                                            RenyiFreqTrader.mq5  |
//|   Frequency-oriented trading EA built on ManualRenyiAdvisor math |
//|   (SuperTrend direction + Renyi H_alpha/Shannon quality tiers).   |
//|                                                                  |
//|   Layers:                                                        |
//|     FLIP  — SuperTrend reversal entries (advisor's original       |
//|             signal), stop-and-reverse on ST flip.                 |
//|     CONT  — continuation entries on pullbacks inside an           |
//|             established SuperTrend direction. One signal per      |
//|             pullback (a new extreme must form first).             |
//|                                                                  |
//|   Stops ride the SuperTrend line (favorable-only). All signals    |
//|   on closed bars only. Execution audited: protective SL at open,  |
//|   retcode checks, per-position result aggregation.                |
//+------------------------------------------------------------------+
#property copyright "trading-system"
#property version   "1.00"
#property strict

#include <Trade/Trade.mqh>

CTrade trade;

//--- enums / inputs ------------------------------------------------------
enum ENUM_RFT_TIER { RFT_TIER_ANY = 0, RFT_TIER_1 = 1, RFT_TIER_2 = 2 };

input group           "=== Execution ==="
input long            InpMagic              = 20261219;
input int             InpSlippagePoints     = 15;
input bool            InpJournal            = true;
input string          InpJournalTag         = "";

input group           "=== SuperTrend & Entropy (advisor math) ==="
input int             InpATRPeriod          = 14;     // Wilder ATR (ST bands + variance scaling)
input double          InpSTMult             = 4.50;   // SuperTrend ATR multiplier
input int             InpPEWindow           = 25;     // Ordinal-pattern window
input double          InpAlpha              = 0.50;   // Renyi order alpha (0.5 = tail-noise sensitive)
input double          InpHighRenyi          = 0.90;   // Tier 2 max H_alpha
input double          InpBaseShannon        = 0.90;   // Tier 1 max H_1
input double          InpMinNormVar         = 0.47;   // Min normalized return variance

input group           "=== Signal frequency ==="
input bool            InpFlipEnabled        = true;   // Enter on SuperTrend reversal (SAR)
input double          InpFlipMinTier        = 1.0;    // Min tier for reversal entries (0=any)
input bool            InpContEnabled        = true;   // Continuation entries on pullbacks
input double          InpContMinTier        = 1.0;    // Min tier for continuation entries (0=any)
input double          InpContRetrATR        = 0.80;   // Min pullback depth from recent extreme, ATR
input double          InpContTouchBufATR    = 0.30;   // "line touch" buffer around ST line, ATR
input int             InpContLookback       = 10;     // Bars for the recent extreme
input int             InpContSLMode         = 0;      // CONT stop: 0=ST line, 1=pullback extreme (tighter R)
input double          InpTPRMult            = 0.0;    // >0: take-profit at R*mult of stop distance

input group           "=== Trading ==="
input double          InpRiskPercent        = 0.8;    // Risk % per trade
input double          InpFixedLot           = 0.0;    // >0 overrides dynamic lot (risk-capped)
input double          InpSTStopBufATR       = 0.50;   // SL buffer beyond the ST line, ATR
input double          InpMaxSpreadATR       = 0.30;   // Skip entries when spread/ATR above this
input double          InpMaxDailyLossPct    = 3.0;    // Daily loss stop, % (0 = off)
input int             InpMaxConsecLoss      = 3;      // Cooldown after N consecutive losing positions
input int             InpCooldownMinutes    = 15;     // Cooldown length

input group           "=== Session ==="
input bool            InpUseSession         = true;
input int             InpSessionStart       = 12;     // MSK hour start
input int             InpSessionEnd         = 20;     // MSK hour end (exclusive)
input bool            InpSessionMsk         = true;
input int             InpServerGmtWinter    = 2;
input int             InpServerGmtSummer    = 3;
input bool            InpBlockMonday        = false;
input string          InpBlockHours         = "";     // MSK hours with no new entries
input bool            InpCloseOutOfSession  = true;

//--- state ---------------------------------------------------------------
int      journal = INVALID_HANDLE;

int      gSTDir      = 0;        // SuperTrend direction of the last closed bar
double   gSTLine     = 0.0;      // SuperTrend line (trailing stop level)
int      gTier       = -1;       // entropy tier of the last closed bar (-1 warm-up)
double   gH = 1.0, gShan = 1.0, gVar = 0.0;
double   gATR        = 0.0;      // Wilder ATR of the last closed bar
datetime gLastBar    = 0;

int      gConsecLosses   = 0;
datetime gCooldownUntil  = 0;
double   gDayStartEquity = 0.0;
datetime gDayStamp       = 0;
bool     gDayBlocked     = false;
int      gDayLossStreak  = 0;
int      gDayEntries     = 0;

// continuation state: a new extreme must form before the next CONT signal
datetime gLastExtremeTm = 0;
double   gLastPullbackExt = 0.0;   // pullback extreme (for CONT SL mode 1)

int      gBlockHours[];

string   gStatusBlock = "";

//--- per-position tracking (audit pattern from ImpulseStopFlipV2) --------
#define MAXPOS 128
ulong    pIds[MAXPOS];
int      pPosCount = 0;
double   pPnl[MAXPOS], pComm[MAXPOS], pSwap[MAXPOS];
int      pHour[MAXPOS], pDow[MAXPOS], pTier[MAXPOS];
string   pComment[MAXPOS];

double   fATR = 0.0, fSpread = 0.0, fSpreadATR = 0.0;
int      fHour = 0, fDow = 0, fTier = -1;

//+------------------------------------------------------------------+
//| Advisor math: ordinal-pattern Renyi / Shannon (1:1 port)         |
//+------------------------------------------------------------------+
void CalcRenyiShannon(const MqlRates &r[], const int endIdx, const int win, double &outRenyi, double &outShan)
  {
   int counts[6];
   ArrayInitialize(counts, 0);
   int startIdx = endIdx - win + 1;
   int total    = win - 2;
   if(startIdx < 0 || total <= 0) { outRenyi = 1.0; outShan = 1.0; return; }

   for(int k = startIdx; k <= endIdx - 2; k++)
     {
      double a = r[k].close;
      double b = r[k + 1].close;
      double c = r[k + 2].close;
      int pat  = 0;
      if(a <= b)
        {
         if(b <= c)      pat = 0;
         else if(a <= c) pat = 1;
         else            pat = 4;
        }
      else
        {
         if(a <= c)      pat = 2;
         else if(b <= c) pat = 3;
         else            pat = 5;
        }
      counts[pat]++;
     }

   double hMax = MathLog(6.0);
   double hShan = 0.0, sumPow = 0.0;
   bool isShan = (MathAbs(InpAlpha - 1.0) < 1e-6);
   for(int p = 0; p < 6; p++)
     {
      if(counts[p] <= 0) continue;
      double prob = (double)counts[p] / (double)total;
      hShan -= prob * MathLog(prob);
      if(!isShan)
         sumPow += MathPow(prob, InpAlpha);
     }
   outShan  = hShan / hMax;
   outRenyi = isShan ? outShan : (MathLog(MathMax(1e-12, sumPow)) / (1.0 - InpAlpha)) / hMax;
  }

//+------------------------------------------------------------------+
//| Recompute everything for the last CLOSED bar (rolling window).   |
//| SuperTrend state converges over the history before the bar;      |
//| entropy tier is evaluated at index n-2 (advisor's decision bar). |
//+------------------------------------------------------------------+
bool ComputeState()
  {
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int need = MathMax(InpPEWindow + InpATRPeriod + 60, 260);
   int n = CopyRates(_Symbol, PERIOD_CURRENT, 0, need, r);
   if(n < InpPEWindow + InpATRPeriod + 5)
      return(false);

   double atrArr[];
   ArrayResize(atrArr, n);
   double trSum = 0.0;
   for(int i = 0; i < n; i++)
     {
      double prevC = (i > 0) ? r[i - 1].close : r[i].open;
      double tr = MathMax(r[i].high - r[i].low,
                          MathMax(MathAbs(r[i].high - prevC), MathAbs(r[i].low - prevC)));
      if(i < InpATRPeriod)
        {
         trSum += tr;
         atrArr[i] = trSum / (double)(i + 1);
        }
      else
         atrArr[i] = (atrArr[i - 1] * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;
     }

   double upper = 0.0, lower = 0.0;
   int    dir = 1;
   for(int i = 0; i < n; i++)
     {
      double hl   = 0.5 * (r[i].high + r[i].low);
      double rawU = hl + InpSTMult * atrArr[i];
      double rawL = hl - InpSTMult * atrArr[i];
      if(i == 0)
        {
         upper = rawU; lower = rawL;
         dir = (r[i].close >= hl) ? 1 : -1;
         continue;
        }
      double prevU = upper, prevL = lower;
      int    prevD = dir;
      upper = (r[i - 1].close <= prevU) ? MathMin(rawU, prevU) : rawU;
      lower = (r[i - 1].close >= prevL) ? MathMax(rawL, prevL) : rawL;
      if(prevD == 1 && r[i].close < lower)      dir = -1;
      else if(prevD == -1 && r[i].close > upper) dir = 1;

      if(i == n - 2)
        {
         gATR    = atrArr[i];
         gSTDir  = dir;
         gSTLine = (dir > 0) ? lower : upper;

         double hR = 1.0, hS = 1.0, vR = 0.0;
         if(i >= InpPEWindow - 1)
           {
            CalcRenyiShannon(r, i, InpPEWindow, hR, hS);
            int nRets = InpPEWindow - 1;
            double sum = 0.0;
            for(int k = i - nRets + 1; k <= i; k++)
               sum += (r[k].close - r[k - 1].close) / MathMax(atrArr[k], _Point);
            double mu = sum / (double)nRets;
            double sq = 0.0;
            for(int k = i - nRets + 1; k <= i; k++)
              {
               double d = ((r[k].close - r[k - 1].close) / MathMax(atrArr[k], _Point)) - mu;
               sq += d * d;
              }
            vR = sq / (double)nRets;
           }
         gH = hR; gShan = hS; gVar = vR;
         if(i < InpPEWindow - 1)  gTier = -1;
         else if(vR < InpMinNormVar) gTier = 0;
         else if(hR <= InpHighRenyi) gTier = 2;
         else if(hS <= InpBaseShannon) gTier = 1;
         else                         gTier = 0;
        }
     }
   return(true);
  }

//+------------------------------------------------------------------+
//| Session / day state (MSK, DST-aware — proven V2 pattern)         |
//+------------------------------------------------------------------+
bool ServerUsDst(const datetime srvNow)
  {
   MqlDateTime t;
   TimeToStruct(srvNow, t);
   int y = t.year;
   if(y < 2007) return(false);
   datetime spring = NthSunday(y, 3, 2);
   datetime fall   = NthSunday(y, 11, 1);
   return(srvNow >= spring && srvNow < fall);
  }

datetime NthSunday(const int year, const int month, const int nth)
  {
   MqlDateTime t;
   t.year = year; t.mon = month; t.day = 1; t.hour = 0; t.min = 0; t.sec = 0;
   datetime first = StructToTime(t);
   TimeToStruct(first, t);
   int dow = t.day_of_week;                    // 0 = Sunday
   int firstSunday = 1 + ((7 - dow) % 7);
   return(first + (datetime)((firstSunday + 7 * (nth - 1)) * 86400));
  }

void SessionClock(MqlDateTime &t)
  {
   datetime now = TimeCurrent();
   if(!InpSessionMsk) { TimeToStruct(now, t); return; }
   int mskGmt = 3;
   int srvGmt = ServerUsDst(now) ? InpServerGmtSummer : InpServerGmtWinter;
   TimeToStruct(now + (datetime)((mskGmt - srvGmt) * 3600), t);
  }

bool InSession()
  {
   MqlDateTime t;
   SessionClock(t);
   if(t.day_of_week == SATURDAY || t.day_of_week == SUNDAY) return(false);
   if(!InpUseSession) return(true);
   return(t.hour >= InpSessionStart && t.hour < InpSessionEnd);
  }

bool HourBlocked()
  {
   MqlDateTime t;
   SessionClock(t);
   if(InpBlockMonday && t.day_of_week == MONDAY) return(true);
   for(int i = 0; i < ArraySize(gBlockHours); i++)
      if(t.hour == gBlockHours[i]) return(true);
   return(false);
  }

void RebuildDayState()
  {
   MqlDateTime t;
   SessionClock(t);
   t.hour = 0; t.min = 0; t.sec = 0;
   datetime dayStart = StructToTime(t);
   if(dayStart != gDayStamp)
     {
      gDayStamp       = dayStart;
      gDayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
      gDayBlocked     = false;
      gDayLossStreak  = 0;
      gDayEntries     = 0;
     }
   if(gDayStartEquity > 0.0 && InpMaxDailyLossPct > 0.0)
     {
      double dd = (gDayStartEquity - AccountInfoDouble(ACCOUNT_EQUITY)) / gDayStartEquity * 100.0;
      if(dd >= InpMaxDailyLossPct)
         gDayBlocked = true;
     }
  }

//+------------------------------------------------------------------+
//| Risk / lot (proven V2 pattern: refuse, never minLot fallback)    |
//+------------------------------------------------------------------+
double ComputeLot(double stopDistPrice)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0.0) stepLot = 0.01;

   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickVal <= 0.0 || stopDistPrice <= 0.0)
      return(0.0);

   if(InpFixedLot > 0.0)
     {
      double l = MathFloor(InpFixedLot / stepLot) * stepLot;
      l = MathMax(minLot, MathMin(maxLot, NormalizeDouble(l, 2)));
      double riskMoneyF = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0);
      double moneyPerLotF = (stopDistPrice / tickSize) * tickVal;
      if(moneyPerLotF <= 0.0) return(0.0);
      double capLot = riskMoneyF / moneyPerLotF;
      if(capLot < minLot) return(0.0);
      return(MathMin(l, NormalizeDouble(MathFloor(capLot / stepLot) * stepLot, 2)));
     }

   double riskMoney = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0);
   double moneyPerLot = (stopDistPrice / tickSize) * tickVal;
   if(moneyPerLot <= 0.0)
      return(0.0);
   double raw = MathFloor((riskMoney / moneyPerLot) / stepLot) * stepLot;
   if(raw < minLot)
      return(0.0);
   return(MathMin(maxLot, NormalizeDouble(raw, 2)));
  }

bool ExecOK(const bool res, const string what)
  {
   uint rc = trade.ResultRetcode();
   if(res && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_DONE_PARTIAL || rc == TRADE_RETCODE_PLACED))
      return(true);
   PrintFormat("RFT EXEC FAIL %s: retcode=%u (%s)", what, rc, trade.ResultRetcodeDescription());
   return(false);
  }

//+------------------------------------------------------------------+
//| Position helpers                                                 |
//+------------------------------------------------------------------+
int CountMyPositions()
  {
   int cnt = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      cnt++;
     }
   return(cnt);
  }

int MyPositionDir()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      return((PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1);
     }
   return(0);
  }

void CloseMyPositions(const string why)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(!ExecOK(trade.PositionClose(tk, InpSlippagePoints), "CLOSE_" + why))
         PrintFormat("RFT: retry close #%I64u on next tick (%s)", tk, why);
     }
  }

void TrailToSTLine()
  {
   if(gSTLine <= 0.0 || gSTDir == 0) return;
   double buf = gATR * InpSTStopBufATR;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;

      int    dir  = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
      if(dir != gSTDir) continue;                      // stop follows only its own trend side
      double curSL = PositionGetDouble(POSITION_SL);
      double want  = (dir > 0) ? NormalizeDouble(gSTLine - buf, _Digits)
                               : NormalizeDouble(gSTLine + buf, _Digits);
      bool better = (dir > 0) ? (curSL == 0.0 || want > curSL) : (curSL == 0.0 || want < curSL);
      if(better)
         ExecOK(trade.PositionModify(tk, want, 0.0), "ST_TRAIL");
     }
  }

//+------------------------------------------------------------------+
//| Entries                                                          |
//+------------------------------------------------------------------+
void OpenEntry(const int dir, const string why)
  {
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double spread = ask - bid;
   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;

   // Stop anchor: FLIP entries ride the SuperTrend line; CONT entries use
   // the structural pullback extreme when SL mode 1 is selected (tighter R).
   double stopAnchor = gSTLine;
   if(why == "RFT_CONT" && InpContSLMode == 1 && gLastPullbackExt > 0.0)
      stopAnchor = gLastPullbackExt;

   double buf = gATR * InpSTStopBufATR;
   double slPx = (dir > 0) ? NormalizeDouble(stopAnchor - buf, _Digits)
                           : NormalizeDouble(stopAnchor + buf, _Digits);
   double px = (dir > 0) ? ask : bid;
   double stopDist = (dir > 0) ? (px - slPx) : (slPx - px);
   stopDist = MathMax(stopDist, MathMax(spread * 2.5, minStops + spread + 5.0 * _Point));
   slPx = (dir > 0) ? NormalizeDouble(px - stopDist, _Digits)
                    : NormalizeDouble(px + stopDist, _Digits);

   double tp = 0.0;
   if(InpTPRMult > 0.0)
      tp = (dir > 0) ? NormalizeDouble(px + stopDist * InpTPRMult, _Digits)
                     : NormalizeDouble(px - stopDist * InpTPRMult, _Digits);

   double lot = ComputeLot(stopDist);
   if(lot <= 0.0)
     {
      gStatusBlock = "RISK_REFUSE";
      return;
     }

   if(ExecOK((dir > 0) ? trade.Buy(lot, _Symbol, px, slPx, tp, why)
                       : trade.Sell(lot, _Symbol, px, slPx, tp, why), "OPEN_" + why))
      gDayEntries++;
  }

//+------------------------------------------------------------------+
//| Continuation setup on the last closed bar                        |
//+------------------------------------------------------------------+
bool ContinuationSignal(const int dir)
  {
   if(!InpContEnabled) return(false);
   if(gTier < MathMax(0.0, InpContMinTier)) return(false);
   if(gSTDir != dir || gSTLine <= 0.0 || gATR <= 0.0) return(false);

   MqlRates r[];
   ArraySetAsSeries(r, true);
   int need = InpContLookback + 2;
   if(CopyRates(_Symbol, PERIOD_CURRENT, 1, need, r) < need)
      return(false);

   // recent extreme in trend direction + its bar time
   double extreme = (dir > 0) ? r[0].high : r[0].low;
   datetime extremeTm = r[0].time;
   double lowestLow = r[0].low, highestHigh = r[0].high;
   for(int i = 1; i < InpContLookback; i++)
     {
      if(dir > 0 && r[i].high > extreme) { extreme = r[i].high; extremeTm = r[i].time; }
      if(dir < 0 && r[i].low  < extreme) { extreme = r[i].low;  extremeTm = r[i].time; }
      if(r[i].low  < lowestLow)  lowestLow = r[i].low;
      if(r[i].high > highestHigh) highestHigh = r[i].high;
     }
   // one signal per pullback: the extreme must be NEW since the last signal
   if(extremeTm == gLastExtremeTm) return(false);

   double closed = r[0].close;
   double touched = false;
   for(int i = 0; i < InpContLookback; i++)
     {
      if(dir > 0 && r[i].low  <= gSTLine + gATR * InpContTouchBufATR) touched = true;
      if(dir < 0 && r[i].high >= gSTLine - gATR * InpContTouchBufATR) touched = true;
     }
   if(!touched) return(false);                       // correction tested the ST line

   double retrace = (dir > 0) ? (extreme - closed) : (closed - extreme);
   if(retrace < gATR * InpContRetrATR) return(false); // meaningful correction happened
   // remember the pullback extreme (low for buy, high for sell) for SL mode 1
   gLastPullbackExt = (dir > 0) ? lowestLow : highestHigh;
   // structure intact: price still on the trend side of the line
   if(dir > 0 && closed < gSTLine) return(false);
   if(dir < 0 && closed > gSTLine) return(false);
   // confirmation bar closes in trend direction
   if(dir > 0 && r[0].close <= r[0].open) return(false);
   if(dir < 0 && r[0].close >= r[0].open) return(false);

   gLastExtremeTm = extremeTm;                       // consume this pullback
   return(true);
  }

//+------------------------------------------------------------------+
//| Per-position audit helpers (V2 pattern)                          |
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
      pIds[i] = pIds[i + 1];
      pPnl[i] = pPnl[i + 1];  pComm[i] = pComm[i + 1];  pSwap[i] = pSwap[i + 1];
      pHour[i] = pHour[i + 1];  pDow[i] = pDow[i + 1];  pTier[i] = pTier[i + 1];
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
//| Standard events                                                  |
//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpATRPeriod < 2 || InpPEWindow < 6 || InpAlpha <= 0.0 ||
      InpSTMult <= 0.0 || InpRiskPercent <= 0.0 ||
      (InpFlipMinTier < 0 || InpFlipMinTier > 2) ||
      (InpContMinTier  < 0 || InpContMinTier  > 2))
     {
      Print("RFT INIT FAILED: invalid inputs");
      return(INIT_PARAMETERS_INCORRECT);
     }

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);

   // block hours: "24" = none (run-script convention)
   string bh = InpBlockHours;
   if(bh == "24") bh = "";
   if(bh != "")
     {
      string parts[];
      int k = StringSplit(bh, ',', parts);
      ArrayResize(gBlockHours, 0);
      for(int i = 0; i < k; i++)
        {
         string s = parts[i];
         StringTrimLeft(s); StringTrimRight(s);
         if(s == "") continue;
         int h = (int)StringToInteger(s);
         int sz = ArraySize(gBlockHours);
         ArrayResize(gBlockHours, sz + 1);
         gBlockHours[sz] = h;
        }
     }

   if(InpJournal)
     {
      string tag = (InpJournalTag == "") ? "" : "_" + InpJournalTag;
      string fn  = StringFormat("RenyiFreqTrader_%s_%I64d%s.csv", _Symbol, InpMagic, tag);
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
                      "atr", "spread", "spread_atr", "hour", "dow", "tier");
            FileFlush(journal);
           }
        }
     }

   if(!MQLInfoInteger(MQL_TESTER))
      PrintFormat("RFT INIT: sym=%s bal=%.2f sess(MSK)=%d..%d stMult=%.2f flipTier>=%.1f cont=%s(>=%.1f) retr=%.2fATR",
                  _Symbol, AccountInfoDouble(ACCOUNT_BALANCE), InpSessionStart, InpSessionEnd,
                  InpSTMult, InpFlipMinTier, (string)InpContEnabled, InpContMinTier, InpContRetrATR);
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   if(journal != INVALID_HANDLE)
      FileClose(journal);
  }

void OnTick()
  {
   RebuildDayState();

   // out-of-session: flatten and wait
   if(InpCloseOutOfSession && !InSession())
     {
      if(CountMyPositions() > 0)
         CloseMyPositions("OUT_OF_SESSION");
      return;
     }

   // once per closed bar: recompute ST + entropy state, evaluate signals
   datetime barTime = iTime(_Symbol, PERIOD_CURRENT, 0);
   if(barTime == gLastBar) return;
   bool firstBar = (gLastBar == 0);
   gLastBar = barTime;

   if(!ComputeState())
      return;

   // trailing stop rides the ST line on every bar
   TrailToSTLine();

   if(firstBar) return;          // skip signals on the first computed bar

   // SAR: SuperTrend flipped on the closed bar
   static int prevSTDir = 0;
   if(prevSTDir == 0)
     {
      prevSTDir = gSTDir;        // seed on the first computed bar
      return;
     }

   if(gSTDir != prevSTDir)
     {
      prevSTDir = gSTDir;
      // advisor exits on ST flip regardless of tier; re-entry needs tier
      if(CountMyPositions() > 0)
         CloseMyPositions("ST_FLIP");
      if(!gDayBlocked && !HourBlocked() && TimeCurrent() >= gCooldownUntil
         && InpFlipEnabled && gTier >= (int)InpFlipMinTier)
        {
         gStatusBlock = "";
         OpenEntry(gSTDir, "RFT_FLIP");
        }
      return;                    // no continuation evaluation on the flip bar
     }

   // daily-loss stop / cooldown: manage, no new entries
   if(gDayBlocked || HourBlocked() || TimeCurrent() < gCooldownUntil)
      return;

   // flat -> continuation entry (the frequency layer)
   if(CountMyPositions() == 0 && SpreadOK() && ContinuationSignal(gSTDir))
     {
      gStatusBlock = "";
      OpenEntry(gSTDir, "RFT_CONT");
     }
  }

bool SpreadOK()
  {
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(gATR <= 0.0 || InpMaxSpreadATR <= 0.0) return(true);
   return((ask - bid) / gATR <= InpMaxSpreadATR);
  }

//+------------------------------------------------------------------+
//| Trade transactions: per-position audit + journal                 |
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
      fVol = HistoryDealGetDouble(trans.deal, DEAL_VOLUME);
      CaptureEntryFeatures();
      int slot = PosSlot(pid);
      if(slot < 0 && pPosCount < MAXPOS)
        {
         slot = pPosCount++;
         pPnl[slot] = 0.0; pComm[slot] = 0.0; pSwap[slot] = 0.0;
        }
      if(slot >= 0)
        {
         pIds[slot]     = pid;
         pComment[slot] = HistoryDealGetString(trans.deal, DEAL_COMMENT);
         pTier[slot]    = fTier;
         pHour[slot]    = fHour;
         pDow[slot]     = fDow;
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
      double jATR = (slot >= 0) ? fATR : 0.0;
      FileWrite(journal,
                TimeToString((datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME), TIME_DATE | TIME_SECONDS),
                (string)pid, eName, tName,
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_VOLUME), 2),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_PRICE), _Digits),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_PROFIT), 2),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_COMMISSION), 2),
                HistoryDealGetString(trans.deal, DEAL_COMMENT),
                DoubleToString(jATR, _Digits),
                DoubleToString(fSpread, 0),
                DoubleToString(fSpreadATR, 4),
                (string)((slot >= 0) ? pHour[slot] : 0),
                (string)((slot >= 0) ? pDow[slot] : 0),
                (string)((slot >= 0) ? pTier[slot] : -1));
      FileFlush(journal);
     }

   // counters on FULL position close (V2 aggregation pattern)
   if((entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_INOUT) && !PositionStillOpen(pid))
     {
      int slot = PosSlot(pid);
      if(slot >= 0)
        {
         double net = pPnl[slot] + pComm[slot] + pSwap[slot];
         if(net < 0.0)
           {
            gConsecLosses++;
            gDayLossStreak++;
            if(gConsecLosses >= InpMaxConsecLoss)
              {
               gConsecLosses = 0;
               gCooldownUntil = TimeCurrent() + InpCooldownMinutes * 60;
              }
           }
         else if(net > 0.0)
           {
            gConsecLosses = 0;
            gDayLossStreak = 0;
           }
         RemovePosSlot(slot);
        }
     }
  }

double fVol = 0.0;

void CaptureEntryFeatures()
  {
   MqlDateTime t;
   SessionClock(t);
   fHour = t.hour;
   fDow  = t.day_of_week;
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   fSpread = (ask - bid) / _Point;
   fATR    = gATR;
   fSpreadATR = (gATR > 0.0) ? (ask - bid) / gATR : 0.0;
   fTier   = gTier;
  }
