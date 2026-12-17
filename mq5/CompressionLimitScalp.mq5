//+------------------------------------------------------------------+
//|                                        CompressionLimitScalp.mq5  |
//|                                                                  |
//|  Trend-agnostic scalper on range breakouts during expansion.      |
//|                                                                  |
//|  State:  comp = ATR(14) / mean(ATR(14), range bars)               |
//|          H    = Renyi permutation entropy (window w, alpha)       |
//|  Trigger: close breaks the Donchian range of the last `range`      |
//|           bars while comp >= threshold; direction = side of break  |
//|                                                                  |
//|  Entry modes:                                                    |
//|    market - fill at the breakout close                            |
//|    limit  - rest a limit order at the broken boundary so the       |
//|             fill happens on the pullback that the breakout just    |
//|             created, paying inside the spread instead of above it  |
//|                                                                  |
//|  Exits: TP/SL in ATR, optional time exit in bars.                 |
//|  The entropy gate restricts the trade to a chosen tercile of the   |
//|  entropy distribution, which is where the measured edge lived.     |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

input group           "=== Signal ==="
input ENUM_TIMEFRAMES InpTF             = PERIOD_M5;
input int             InpAtrPeriod      = 14;
input int             InpRangeBars      = 24;    // Donchian range length
input double          InpExpRatioMin    = 1.00;  // ATR / mean(ATR) minimum
input int             InpWindow         = 25;    // entropy window
input double          InpAlpha          = 0.50;  // Renyi order
input int             InpTercileMode    = 1;     // 0 any, 1 low/mid only, 2 high only

input group           "=== Entry ==="
input int             InpEntryMode      = 1;     // 0 market, 1 limit pullback
input double          InpLimitOffset    = 0.10;  // limit offset inside the break, ATR
input int             InpLimitBars      = 3;     // cancel the limit after N bars
input int             InpMaxSpreadPts   = 400;
input double          InpMaxCostAtr      = 0.0;  // max spread/ATR allowed (0 = off)

input group           "=== Exits ==="
input double          InpTP_ATR         = 1.50;
input double          InpSL_ATR         = 0.80;
input int             InpMaxBars        = 24;
input int             InpTriggerMode    = 0;     // 0 follow breakout, 1 fade failed breakout
input int             InpFalseBars      = 6;     // failed breakout window, bars
input bool            InpFadeBreakout   = false; // trade against the breakout
input bool            InpRegimeFilter   = false; // use efficiency-ratio regime gate
input int             InpRegimeBars     = 96;    // efficiency ratio window
input double          InpRegimeCut      = 0.30;  // ER above = trend, below = chop

input group           "=== Risk ==="
input double          InpRiskPct        = 0.50;
input bool            InpUseSession     = false;
input int             InpSessionStart   = 7;
input int             InpSessionEnd     = 21;
input bool            InpSessionMsk     = false; // session hours are MSK, server offset auto
input int             InpServerGmtWinter= 2;     // server GMT offset outside US DST
input int             InpServerGmtSummer= 3;     // server GMT offset during US DST
input double          InpMaxDailyLossPct= 3.0;

input group           "=== Regime (setup audit) ==="
input bool            InpD1TrendFilter  = false; // trade only with EMA20(D1) trend side
input bool            InpBlockMonday    = false; // no entries on Monday
input string          InpBlockHours     = "";    // MSK hours blocked for entries, e.g. "13"

input bool            InpDebug          = false;
input long            InpMagic          = 20261223;
input int             InpSlippage       = 30;

CTrade   trade;
int      hATR = INVALID_HANDLE;
int      hD1EMA = INVALID_HANDLE;
int      gBlockHours[];

double   gHi = 0.0, gLo = 0.0;
ulong    gPending = 0;
datetime gPendingBar = 0;
datetime gEntryBar = 0;
datetime lastBar = 0;
int      gBreakSide = 0;
int      gRetest    = 0;
datetime gBreakBar  = 0;
double   gBreakLevel = 0.0;
datetime dayStamp = 0;
double   dayStartEq = 0.0;
bool     dayBlocked = false;

//+------------------------------------------------------------------+
int PatternAt(const double &c[], int i)
  {
   double a = c[i + 2], b = c[i + 1], d = c[i];
   if(a <= b)
     {
      if(b <= d)      return(0);
      if(a <= d)      return(1);
      return(4);
     }
   if(a <= d)         return(2);
   if(b <= d)         return(3);
   return(5);
  }

//+------------------------------------------------------------------+
double RenyiSeries(const double &c[], int i)
  {
   int counts[6];
   ArrayInitialize(counts, 0);
   for(int k = i; k <= i + InpWindow - 1; k++)
      counts[PatternAt(c, k)]++;
   double total = InpWindow - 2.0, powSum = 0.0;
   for(int p = 0; p < 6; p++)
     {
      if(counts[p] <= 0) continue;
      powSum += MathPow(counts[p] / total, InpAlpha);
     }
   return(MathLog(MathMax(1e-12, powSum)) / (1.0 - InpAlpha) / MathLog(6.0));
  }

//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Nth Sunday of a month at 00:00 server time (n=1..5)              |
//+------------------------------------------------------------------+
datetime NthSunday(const int year, const int month, const int n)
  {
   MqlDateTime t;
   t.year = year; t.mon = month; t.day = 1;
   t.hour = 0; t.min = 0; t.sec = 0;
   datetime first = StructToTime(t);
   TimeToStruct(first, t);
   int firstDow = t.day_of_week;          // 0 = Sunday
   int day = 1 + ((7 - firstDow) % 7) + 7 * (n - 1);
   t.day = day;
   return(StructToTime(t));
  }

//+------------------------------------------------------------------+
//| US DST flag from the server date. The Exness server clock follows
//| US DST (verified from Sunday-open shifts), so the second-Sunday- |
//| of-March / first-Sunday-of-November rules applied to the server  |
//| date give the current server GMT offset.                         |
//+------------------------------------------------------------------+
bool ServerUsDst(const datetime srv)
  {
   MqlDateTime t;
   TimeToStruct(srv, t);
   datetime dstStart = NthSunday(t.year, 3, 2);
   datetime dstEnd   = NthSunday(t.year, 11, 1);
   return(srv >= dstStart && srv < dstEnd);
  }

//+------------------------------------------------------------------+
//| Local (MSK) time of day for session checks                       |
//+------------------------------------------------------------------+
void SessionClock(MqlDateTime &t)
  {
   datetime now = TimeCurrent();
   TimeToStruct(now, t);
   if(!InpSessionMsk) return;
   int mskGmt = 3;                          // MSK has no DST
   int srvGmt = ServerUsDst(now) ? InpServerGmtSummer : InpServerGmtWinter;
   int hour = t.hour + (mskGmt - srvGmt);   // shift into MSK
   t.hour = ((hour % 24) + 24) % 24;
  }

//+------------------------------------------------------------------+
bool InSession()
  {
   if(!InpUseSession) return(true);
   MqlDateTime t;
   SessionClock(t);
   if(t.day_of_week == SATURDAY || t.day_of_week == SUNDAY) return(false);
   if(InpBlockMonday && t.day_of_week == MONDAY) return(false);
   for(int i = 0; i < ArraySize(gBlockHours); i++)
      if(t.hour == gBlockHours[i]) return(false);
   if(InpSessionStart <= InpSessionEnd)
      return(t.hour >= InpSessionStart && t.hour < InpSessionEnd);
   return(t.hour >= InpSessionStart || t.hour < InpSessionEnd);
  }

//+------------------------------------------------------------------+
void RefreshDay()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   t.hour = 0; t.min = 0; t.sec = 0;
   datetime today = StructToTime(t);
   if(today != dayStamp)
     {
      dayStamp = today;
      dayStartEq = AccountInfoDouble(ACCOUNT_EQUITY);
      dayBlocked = false;
     }
   if(dayStartEq > 0.0 && InpMaxDailyLossPct > 0.0)
     {
      double dd = (dayStartEq - AccountInfoDouble(ACCOUNT_EQUITY)) / dayStartEq * 100.0;
      if(dd >= InpMaxDailyLossPct) dayBlocked = true;
     }
  }

//+------------------------------------------------------------------+
bool Busy()
  {
   if(PositionsTotal() > 0)
      for(int i = PositionsTotal() - 1; i >= 0; i--)
        {
         ulong tk = PositionGetTicket(i);
         if(tk == 0) continue;
         if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
         if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
         return(true);
        }
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong tk = OrderGetTicket(i);
      if(tk == 0) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
double NormalizeLot(double lot)
  {
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0.0) step = 0.01;
   lot = MathFloor(lot / step) * step;
   return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(lot, 2))));
  }

//+------------------------------------------------------------------+
double CalcLot(double slDist)
  {
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tickSize <= 0.0 || tickVal <= 0.0 || slDist <= 0.0) return(0.0);
   double perLot = (slDist / tickSize) * tickVal;
   if(perLot <= 0.0) return(0.0);
   return(NormalizeLot(AccountInfoDouble(ACCOUNT_BALANCE) * InpRiskPct / 100.0 / perLot));
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippage);
   trade.SetTypeFillingBySymbol(_Symbol);
   hATR = iATR(_Symbol, InpTF, InpAtrPeriod);
   hD1EMA = iMA(_Symbol, PERIOD_D1, 20, 0, MODE_EMA, PRICE_CLOSE);
   // parse "13,14" into gBlockHours
   string parts[];
   int n = StringSplit(InpBlockHours, ',', parts);
   ArrayResize(gBlockHours, 0);
   for(int i = 0; i < n; i++)
     {
      string s = parts[i];
      StringTrimLeft(s); StringTrimRight(s);
      if(StringLen(s) == 0) continue;
      int h = (int)StringToInteger(s);
      int sz = ArraySize(gBlockHours);
      ArrayResize(gBlockHours, sz + 1);
      gBlockHours[sz] = h;
     }
   return((hATR == INVALID_HANDLE || hD1EMA == INVALID_HANDLE) ? INIT_FAILED : INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hATR != INVALID_HANDLE) IndicatorRelease(hATR);
   if(hD1EMA != INVALID_HANDLE) IndicatorRelease(hD1EMA);
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   RefreshDay();

   datetime barTime = iTime(_Symbol, InpTF, 0);
   int barsHeld = (gEntryBar > 0) ? iBarShift(_Symbol, InpTF, gEntryBar, false) : 0;

   if(InpMaxBars > 0 && barsHeld >= InpMaxBars && barTime != lastBar)
     {
      for(int i = PositionsTotal() - 1; i >= 0; i--)
        {
         ulong tk = PositionGetTicket(i);
         if(tk == 0) continue;
         if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
         if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
         trade.PositionClose(tk);
        }
     }

   if(barTime == lastBar)
      return;

   int need = MathMax(InpRangeBars + 2, InpAtrPeriod + 2);
   need = MathMax(need, InpWindow + 4);
   if(InpRegimeFilter) need = MathMax(need, InpRegimeBars + 4);
   double cl[];
   ArraySetAsSeries(cl, true);
   if(CopyClose(_Symbol, InpTF, 0, need + 2, cl) < need + 2)
      return;
   double atr[];
   ArraySetAsSeries(atr, true);
   if(CopyBuffer(hATR, 0, 0, InpRangeBars + 4, atr) < InpRangeBars + 4)
      return;

   lastBar = barTime;

   // cancel a stale limit
   if(gPending != 0 && InpLimitBars > 0 && gPendingBar > 0 &&
      iBarShift(_Symbol, InpTF, gPendingBar, false) >= InpLimitBars)
     {
      if(OrderSelect(gPending)) trade.OrderDelete(gPending);
      gPending = 0;
     }

   double atrNow = atr[1];
   if(atrNow <= 0.0) return;

   double atrMean = 0.0;
   int cnt = 0;
   for(int i = 1; i <= InpRangeBars; i++)
     {
      if(atr[i] <= 0.0) continue;
      atrMean += atr[i];
      cnt++;
     }
   if(cnt < 10) return;
   atrMean /= cnt;
   double comp = atrNow / atrMean;

   double hi = -DBL_MAX, lo = DBL_MAX;
   for(int i = 1; i <= InpRangeBars; i++)
     {
      if(cl[i + 1] > hi) hi = cl[i + 1];
      if(cl[i + 1] < lo) lo = cl[i + 1];
     }
   gHi = hi;
   gLo = lo;

   double hEnt = RenyiSeries(cl, 1);
   bool gateEnt = true;
   if(InpTercileMode == 1)      gateEnt = (hEnt <= 0.972);   // low/mid terciles
   else if(InpTercileMode == 2) gateEnt = (hEnt > 0.972);    // high tercile

   int side = 0;
   if(cl[1] > hi)      side = 1;
   else if(cl[1] < lo) side = -1;

   if(InpDebug)
      PrintFormat("CLS %s comp=%.2f H=%.3f side=%d busy=%d blocked=%d sess=%d gates=%d%d%d spread=%d",
                  TimeToString(iTime(_Symbol, InpTF, 1)), comp, hEnt, side,
                  (int)Busy(), (int)dayBlocked, (int)InSession(),
                  (int)(side != 0), (int)(comp >= InpExpRatioMin), (int)gateEnt,
                  (int)((SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID)) / _Point));

   if(InpTriggerMode == 3)
     {
      // exact mirror of the failed-breakout fade: when price trades back inside
      // the broken range, continue in the ORIGINAL breakout direction
      if(side != 0 && comp >= InpExpRatioMin && gateEnt && gBreakSide == 0)
        {
         gBreakSide = side;
         gBreakBar = iTime(_Symbol, InpTF, 1);
         gBreakLevel = (side > 0) ? hi : lo;
         return;
        }
      if(gBreakSide == 0) return;
      int age3 = iBarShift(_Symbol, InpTF, gBreakBar, false);
      if(age3 > InpFalseBars) { gBreakSide = 0; return; }
      bool inside3 = (gBreakSide > 0) ? (cl[1] < gBreakLevel) : (cl[1] > gBreakLevel);
      if(!inside3) return;
      side = gBreakSide;
      gBreakSide = 0;
     }
   else if(InpTriggerMode == 2)
     {
      // retest entry: breakout -> return inside -> new close beyond the level
      if(side != 0 && comp >= InpExpRatioMin && gateEnt && gBreakSide == 0)
        {
         gBreakSide = side;
         gBreakBar = iTime(_Symbol, InpTF, 1);
         gBreakLevel = (side > 0) ? hi : lo;
         gRetest = 0;
         return;
        }
      if(gBreakSide == 0) return;
      int age2 = iBarShift(_Symbol, InpTF, gBreakBar, false);
      if(age2 > InpFalseBars + 12) { gBreakSide = 0; gRetest = 0; return; }
      bool inside = (gBreakSide > 0) ? (cl[1] < gBreakLevel) : (cl[1] > gBreakLevel);
      bool beyond = (gBreakSide > 0) ? (cl[1] > gBreakLevel) : (cl[1] < gBreakLevel);
      if(inside) { gRetest = 1; return; }
      if(gRetest == 0) return;                       // require the retest first
      if(!beyond) return;
      side = gBreakSide;                             // continue with the original break
      gBreakSide = 0; gRetest = 0;
     }
   else if(InpTriggerMode == 1)
     {
      // remember the last qualified breakout
      if(side != 0 && comp >= InpExpRatioMin && gateEnt)
        {
         gBreakSide = side;
         gBreakBar = iTime(_Symbol, InpTF, 1);
         gBreakLevel = (side > 0) ? hi : lo;
        }
      if(InpDebug) PrintFormat("CLSfb %s side=%d comp=%.2f H=%.3f gSide=%d age=%d inside=%d",
                               TimeToString(iTime(_Symbol, InpTF, 1)), side, comp, hEnt, gBreakSide,
                               (gBreakSide != 0) ? iBarShift(_Symbol, InpTF, gBreakBar, false) : -1,
                               (gBreakSide != 0) ? (int)((gBreakSide > 0) ? (cl[1] < gBreakLevel) : (cl[1] > gBreakLevel)) : -1);
      if(gBreakSide == 0) return;
      int age = iBarShift(_Symbol, InpTF, gBreakBar, false);
      if(age <= 0 || age > InpFalseBars) return;
      bool backInside = (gBreakSide > 0) ? (cl[1] < gBreakLevel) : (cl[1] > gBreakLevel);
      if(!backInside) return;
      side = -gBreakSide;          // fade the failed breakout
      gBreakSide = 0;
     }
   else if(side == 0 || comp < InpExpRatioMin || !gateEnt) return;

   // efficiency ratio: |net move| / total path over the regime window
   double er = 0.0;
   if(InpRegimeFilter)
     {
      double net = MathAbs(cl[1] - cl[InpRegimeBars + 1]);
      double path = 0.0;
      for(int i = 1; i <= InpRegimeBars; i++) path += MathAbs(cl[i] - cl[i + 1]);
      er = (path > 0.0) ? net / path : 0.0;
      bool trending = (er >= InpRegimeCut);
      if(!InpFadeBreakout && !trending) return;   // follow only in trends
      if(InpFadeBreakout && trending) return;     // fade only in chop
     }
   if(InpFadeBreakout) side = -side;
   if(dayBlocked || !InSession() || Busy()) return;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if((ask - bid) / _Point > InpMaxSpreadPts) return;
   double costAtr = (ask - bid) / MathMax(atrNow, 1e-9);
   if(InpMaxCostAtr > 0.0 && costAtr > InpMaxCostAtr) return;
   if(InpD1TrendFilter)
     {
      // closed daily bar only: yesterday's close vs yesterday's EMA20 — no intraday whipsaw
      double emaD1[1];
      if(CopyBuffer(hD1EMA, 0, 1, 1, emaD1) < 1) return;
      double prevClose = iClose(_Symbol, PERIOD_D1, 1);
      if(side > 0 && prevClose <= emaD1[0]) return;    // longs only above D1 EMA20
      if(side < 0 && prevClose >= emaD1[0]) return;    // shorts only below D1 EMA20
     }

   double slDist = InpSL_ATR * atrNow;
   double tpDist = InpTP_ATR * atrNow;
   double lot = CalcLot(slDist);
   if(lot <= 0.0) return;

   if(InpEntryMode == 0)
     {
      bool ok = (side > 0)
                ? trade.Buy(lot, _Symbol, ask, NormalizeDouble(ask - slDist, _Digits),
                            NormalizeDouble(ask + tpDist, _Digits), "CLS")
                : trade.Sell(lot, _Symbol, bid, NormalizeDouble(bid + slDist, _Digits),
                             NormalizeDouble(bid - tpDist, _Digits), "CLS");
      if(ok) gEntryBar = iTime(_Symbol, InpTF, 1);
      if(!ok || InpDebug)
         PrintFormat("CLS market ret=%d (%s) lot=%.2f slDist=%.2f spread=%d",
                     trade.ResultRetcode(), trade.ResultRetcodeDescription(), lot, slDist,
                     (int)((ask - bid) / _Point));
      return;
     }

   // limit entry: rest the order at the broken boundary pulled back by the offset
   if(side > 0)
     {
      double px = NormalizeDouble(hi - InpLimitOffset * atrNow, _Digits);
      if(px >= ask) return;                     // would be a marketable order
      if(trade.BuyLimit(lot, px, _Symbol, NormalizeDouble(px - slDist, _Digits),
                        NormalizeDouble(px + tpDist, _Digits), ORDER_TIME_GTC, 0, "CLS"))
        {
         gPending = trade.ResultOrder();
         gPendingBar = iTime(_Symbol, InpTF, 1);
         gEntryBar = gPendingBar;
        }
      else if(InpDebug)
         PrintFormat("CLS buylimit ret=%d (%s) px=%.2f lot=%.2f",
                     trade.ResultRetcode(), trade.ResultRetcodeDescription(), px, lot);
     }
   else
     {
      double px = NormalizeDouble(lo + InpLimitOffset * atrNow, _Digits);
      if(px <= bid) return;
      if(trade.SellLimit(lot, px, _Symbol, NormalizeDouble(px + slDist, _Digits),
                         NormalizeDouble(px - tpDist, _Digits), ORDER_TIME_GTC, 0, "CLS"))
        {
         gPending = trade.ResultOrder();
         gPendingBar = iTime(_Symbol, InpTF, 1);
         gEntryBar = gPendingBar;
        }
     }
  }
//+------------------------------------------------------------------+
