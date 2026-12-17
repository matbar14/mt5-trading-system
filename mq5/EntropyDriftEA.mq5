//+------------------------------------------------------------------+
//|                                              EntropyDriftEA.mq5  |
//|  Trades the conditional drift estimated by EntropyStateDrift:    |
//|  enter only when E[r_{t+h}|state] is statistically non-zero      |
//|  (|t| >= threshold), size proportional to the drift, exit on     |
//|  horizon / stop / target.                                        |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Statistical drift trading on Renyi-entropy state"
#property strict

#include <Trade\Trade.mqh>

input group           "=== Signal source ==="
input ENUM_TIMEFRAMES InpTimeframe      = PERIOD_M15;
input int             InpWindow         = 25;
input double          InpAlpha          = 0.50;
input int             InpATRPeriod      = 14;
input int             InpSmaPeriod      = 50;
input double          InpHitCut1        = 0.90;
input double          InpHitCut2        = 0.95;
input double          InpVarCut1        = 0.35;
input double          InpVarCut2        = 0.55;
input int             InpHorizon        = 4;
input double          InpDecay          = 0.995;
input int             InpMinSamples     = 40;

input group           "=== Statistical gate ==="
input double          InpTMin           = 2.00;  // min |t| of conditional drift
input double          InpMuMin          = 0.20;  // min |E[r]| in ATR units
input bool            InpInvert         = false; // trade against the estimated drift

input group           "=== Risk & exits ==="
input double          InpBaseRiskPct    = 1.00;  // risk % at |mu| = InpMuRef
input double          InpMuRef          = 1.00;  // |mu| at which base risk is used
input double          InpMaxRiskMult    = 2.00;  // cap on risk multiplier
input double          InpSL_ATR         = 1.50;  // stop in ATR
input double          InpTP_ATR         = 3.00;  // target in ATR (0 = none)
input int             InpExitBars       = 8;     // time exit in bars (0 = off)

input group           "=== Filters ==="
input bool            InpUseSession     = true;
input int             InpSessionStart   = 7;
input int             InpSessionEnd     = 17;
input int             InpMaxSpreadPts   = 40;
input double          InpMaxDailyLossPct= 3.0;

input group           "=== Execution ==="
input bool            InpDebug         = false;
input long            InpMagic          = 20261220;
input int             InpSlippage       = 15;

CTrade   trade;
int      hInd = INVALID_HANDLE;
int      hATR = INVALID_HANDLE;

datetime lastBar      = 0;
datetime dayStamp     = 0;
double   dayStartEq   = 0.0;
bool     dayBlocked   = false;
datetime gEntryBar    = 0;

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippage);
   trade.SetTypeFillingBySymbol(_Symbol);

   PrintFormat("EA inputs: win=%d alpha=%.3f atr=%d sma=%d h1=%.3f h2=%.3f v1=%.3f v2=%.3f hor=%d decay=%.3f minn=%d",
               InpWindow, InpAlpha, InpATRPeriod, InpSmaPeriod, InpHitCut1, InpHitCut2,
               InpVarCut1, InpVarCut2, InpHorizon, InpDecay, InpMinSamples);
   hInd = iCustom(_Symbol, InpTimeframe, "TradingSystem\\EntropyStateDrift",
                  InpWindow, InpAlpha, InpATRPeriod, InpSmaPeriod,
                  InpHitCut1, InpHitCut2, InpVarCut1, InpVarCut2,
                  InpHorizon, InpDecay, InpMinSamples);
   hATR = iATR(_Symbol, InpTimeframe, InpATRPeriod);

   if(hInd == INVALID_HANDLE || hATR == INVALID_HANDLE)
     {
      Print("EntropyDriftEA: indicator handle failed");
      return(INIT_FAILED);
     }
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hInd != INVALID_HANDLE) IndicatorRelease(hInd);
   if(hATR != INVALID_HANDLE) IndicatorRelease(hATR);
  }

//+------------------------------------------------------------------+
bool InSession()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   if(t.day_of_week == SATURDAY || t.day_of_week == SUNDAY) return(false);
   if(!InpUseSession) return(true);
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
bool HasPosition(ulong &ticket)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      ticket = tk;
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
double CalcLot(double slDist, double mu)
  {
   double mult = 1.0;
   if(InpMuRef > 0.0)
      mult = MathMin(InpMaxRiskMult, MathMax(0.25, MathAbs(mu) / InpMuRef));
   double riskPct = InpBaseRiskPct * mult;
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tickSize <= 0.0 || tickVal <= 0.0 || slDist <= 0.0) return(0.0);
   double moneyRisk = balance * riskPct / 100.0;
   double perLot = (slDist / tickSize) * tickVal;
   if(perLot <= 0.0) return(0.0);
   return(NormalizeLot(moneyRisk / perLot));
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   RefreshDay();

   double atr[], mu[], tv[];
   ArraySetAsSeries(atr, true);
   ArraySetAsSeries(mu, true);
   ArraySetAsSeries(tv, true);
   if(CopyBuffer(hATR, 0, 0, 3, atr) < 3) return;
   if(CopyBuffer(hInd, 0, 0, 3, mu)  < 3) return;
   if(CopyBuffer(hInd, 1, 0, 3, tv)  < 3) return;

   ulong ticket = 0;
   bool  inPos  = HasPosition(ticket);

   datetime barTime = iTime(_Symbol, InpTimeframe, 0);

   if(inPos && InpExitBars > 0 && gEntryBar > 0 && barTime != lastBar)
     {
      int barsHeld = iBarShift(_Symbol, InpTimeframe, gEntryBar, false);
      if(barsHeld >= InpExitBars)
         trade.PositionClose(ticket);
     }

   if(barTime == lastBar)
      return;
   lastBar = barTime;

   if(!InSession() || dayBlocked || inPos)
      return;

   double t = tv[1], m = mu[1], a = atr[1];
   if(InpDebug)
     {
      double hb[], vb[], ab[];
      ArraySetAsSeries(hb, true); ArraySetAsSeries(vb, true); ArraySetAsSeries(ab, true);
      int rh = CopyBuffer(hInd, 2, 0, 2, hb);
      int rv = CopyBuffer(hInd, 3, 0, 2, vb);
      int ra = CopyBuffer(hInd, 4, 0, 2, ab);
      PrintFormat("ESDdbg %s mu=%s t=%s atr=%.5f H=%s(%d) V=%s(%d) Ai=%s(%d)",
                  TimeToString(barTime), DoubleToString(m, 4), DoubleToString(t, 3), a,
                  rh > 0 ? DoubleToString(hb[1], 4) : "na", rh,
                  rv > 0 ? DoubleToString(vb[1], 4) : "na", rv,
                  ra > 0 ? DoubleToString(ab[1], 5) : "na", ra);
     }
   if(t == EMPTY_VALUE || m == EMPTY_VALUE) return;
   if(!(t == t) || !(m == m)) return;
   if(a <= 0.0 || MathAbs(t) < InpTMin || MathAbs(m) < InpMuMin)
      return;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if((ask - bid) / _Point > InpMaxSpreadPts)
      return;

   if(InpInvert) m = -m;
   double slDist = InpSL_ATR * a;
   double tpDist = InpTP_ATR * a;
   double lot    = CalcLot(slDist, m);
   if(lot <= 0.0)
      return;

   bool ok = false;
   if(m > 0.0)
     {
      double sl = NormalizeDouble(ask - slDist, _Digits);
      double tp = InpTP_ATR > 0.0 ? NormalizeDouble(ask + tpDist, _Digits) : 0.0;
      ok = trade.Buy(lot, _Symbol, ask, sl, tp, "ESD");
     }
   else
     {
      double sl = NormalizeDouble(bid + slDist, _Digits);
      double tp = InpTP_ATR > 0.0 ? NormalizeDouble(bid - tpDist, _Digits) : 0.0;
      ok = trade.Sell(lot, _Symbol, bid, sl, tp, "ESD");
     }

   if(ok)
     {
      gEntryBar = barTime;
      PrintFormat("ESD: %s %.2f lots, mu=%.2f t=%.2f atr=%.5f",
                  m > 0 ? "BUY" : "SELL", lot, m, t, a);
     }
  }
//+------------------------------------------------------------------+
