//+------------------------------------------------------------------+
//|                                               RenyiUtilitySAR.mq5|
//|   Real-tick backtest harness & EA for RenyiEntropyUtility.mq5    |
//|   Uses iCustom(RenyiEntropyUtility) + SuperTrend SAR + EU sizing |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "SuperTrend SAR driven by TradingSystem\\RenyiEntropyUtility indicator tiers"
#property strict

#include <Trade\Trade.mqh>

input group "=== Indicator Parameters ==="
input ENUM_TIMEFRAMES InpTimeframe     = PERIOD_M15;
input int             InpATRPeriod     = 14;
input double          InpSTMult        = 3.50;
input int             InpPEWindow      = 25;
input double          InpAlpha         = 0.50;
input double          InpHighUtilRenyi = 0.92;
input double          InpBaseShannon   = 0.92;
input double          InpMinNormVar    = 0.47;

input group "=== Expected-Utility Risk & Execution ==="
input int    InpMinTier           = 1;     // 1 = trade Tier1+Tier2, 2 = Tier2 only
input double InpBaseRiskPct       = 1.00;  // Risk % in Tier 1
input double InpTier2Mult         = 1.75;  // Risk multiplier in Tier 2 (Expected Utility boost)
input bool   InpUseSession        = true;
input int    InpSessionStartHour  = 7;
input int    InpSessionEndHour    = 17;
input bool   InpSkipRollover      = true;
input double InpMaxSpreadATR      = 0.35;
input double InpMaxDailyLossPct   = 0.0;
input long   InpMagic             = 20261219;

CTrade   trade;
int      hATR       = INVALID_HANDLE;
int      hRenyiInd  = INVALID_HANDLE;

datetime lastBarTime    = 0;
datetime dayStamp       = 0;
double   dayStartEquity = 0.0;
bool     dayBlocked     = false;

bool     stInit  = false;
int      stDir   = 0;
double   stUpper = 0.0;
double   stLower = 0.0;
double   lastATR = 0.0;

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(15);
   trade.SetTypeFillingBySymbol(_Symbol);

   hATR = iATR(_Symbol, InpTimeframe, InpATRPeriod);
   if(hATR == INVALID_HANDLE) return(INIT_FAILED);

   hRenyiInd = iCustom(_Symbol, InpTimeframe, "TradingSystem\\RenyiEntropyUtility",
                       InpPEWindow, InpAlpha, InpATRPeriod,
                       InpHighUtilRenyi, InpBaseShannon, InpMinNormVar, InpTier2Mult,
                       false, false);
   if(hRenyiInd == INVALID_HANDLE)
     {
      Print("Failed to load TradingSystem\\RenyiEntropyUtility");
      return(INIT_FAILED);
     }

   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   dt.hour = 0; dt.min = 0; dt.sec = 0;
   dayStamp = StructToTime(dt);
   dayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hATR != INVALID_HANDLE) IndicatorRelease(hATR);
   if(hRenyiInd != INVALID_HANDLE) IndicatorRelease(hRenyiInd);
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   dt.hour = 0; dt.min = 0; dt.sec = 0;
   datetime today = StructToTime(dt);
   if(today != dayStamp)
     {
      dayStamp = today;
      dayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
      dayBlocked = false;
     }

   if(InpMaxDailyLossPct > 0.0 && !dayBlocked && dayStartEquity > 0.0)
     {
      double ddPct = (dayStartEquity - AccountInfoDouble(ACCOUNT_EQUITY)) / dayStartEquity * 100.0;
      if(ddPct >= InpMaxDailyLossPct)
        {
         dayBlocked = true;
         CloseMyPositions();
         return;
        }
     }

   datetime bt = iTime(_Symbol, InpTimeframe, 0);
   if(bt == 0) return;

   if(!stInit)
     {
      if(!WarmupST()) return;
      lastBarTime = bt;
      return;
     }

   if(bt != lastBarTime)
     {
      lastBarTime = bt;
      OnNewClosedBar();
     }
  }

//+------------------------------------------------------------------+
bool WarmupST()
  {
   int warmup = MathMin(200, Bars(_Symbol, InpTimeframe) - 2);
   if(warmup < 35) return(false);
   MqlRates r[];
   double atr[];
   ArraySetAsSeries(r, false);
   ArraySetAsSeries(atr, false);
   if(CopyRates(_Symbol, InpTimeframe, 1, warmup, r) < warmup) return(false);
   if(CopyBuffer(hATR, 0, 1, warmup, atr) < warmup) return(false);

   double hl0 = 0.5 * (r[0].high + r[0].low);
   int dir = (r[0].close > hl0) ? 1 : -1;
   double ub = hl0 + InpSTMult * atr[0];
   double lb = hl0 - InpSTMult * atr[0];

   for(int i = 1; i < warmup; i++)
     {
      double hl = 0.5 * (r[i].high + r[i].low);
      double rawU = hl + InpSTMult * atr[i];
      double rawL = hl - InpSTMult * atr[i];
      ub = (r[i - 1].close <= ub) ? MathMin(rawU, ub) : rawU;
      lb = (r[i - 1].close >= lb) ? MathMax(rawL, lb) : rawL;
      if(dir == 1 && r[i].close < lb) dir = -1;
      else if(dir == -1 && r[i].close > ub) dir = 1;
     }

   stDir = dir; stUpper = ub; stLower = lb;
   lastATR = atr[warmup - 1];
   stInit = true;
   return(true);
  }

//+------------------------------------------------------------------+
void OnNewClosedBar()
  {
   MqlRates r[];
   double atr[];
   double tierBuf[];
   ArraySetAsSeries(r, true);
   ArraySetAsSeries(atr, true);
   ArraySetAsSeries(tierBuf, true);

   if(CopyRates(_Symbol, InpTimeframe, 1, 3, r) < 3) return;
   if(CopyBuffer(hATR, 0, 1, 2, atr) < 2) return;
   if(CopyBuffer(hRenyiInd, 4, 1, 1, tierBuf) < 1) return;

   lastATR = atr[0];
   double hl   = 0.5 * (r[0].high + r[0].low);
   double rawU = hl + InpSTMult * lastATR;
   double rawL = hl - InpSTMult * lastATR;
   stUpper = (r[1].close <= stUpper) ? MathMin(rawU, stUpper) : rawU;
   stLower = (r[1].close >= stLower) ? MathMax(rawL, stLower) : rawL;

   int newDir = stDir;
   if(stDir == 1 && r[0].close < stLower) newDir = -1;
   else if(stDir == -1 && r[0].close > stUpper) newDir = 1;

   bool flipped = (newDir != stDir);
   stDir = newDir;

   int tier = (int)MathRound(tierBuf[0]);

   if(flipped)
     {
      if(IsRolloverHour()) return;

      ulong tk = 0; int curDir = 0;
      FindMyPosition(tk, curDir);
      if(tk != 0 && curDir != stDir)
         CloseMyPositions();

      if(dayBlocked) return;
      if(InpUseSession && !InSession()) return;
      if(tier < InpMinTier) return;

      double spread = SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID);
      if(lastATR > 0.0 && InpMaxSpreadATR > 0.0 && spread > lastATR * InpMaxSpreadATR) return;

      double riskPct = (tier >= 2) ? (InpBaseRiskPct * InpTier2Mult) : InpBaseRiskPct;
      OpenPosition(stDir, riskPct);
     }
   else
     {
      TrailBrokerSL();
     }
  }

//+------------------------------------------------------------------+
void OpenPosition(int dir, double riskPct)
  {
   ulong tk = 0; int curDir = 0;
   FindMyPosition(tk, curDir);
   if(tk != 0) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double px  = (dir > 0) ? ask : bid;

   double band     = (dir > 0) ? stLower : stUpper;
   double bandDist = MathAbs(px - band);
   double slDist   = MathMax(bandDist, lastATR * 1.5);
   double lot      = ComputeLot(slDist, riskPct);
   if(lot <= 0.0) return;

   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;
   double useDist = MathMax(bandDist, minStops + 5.0 * _Point);
   double sl = NormalizeDouble((dir > 0) ? (px - useDist) : (px + useDist), _Digits);

   if(dir > 0) trade.Buy(lot, _Symbol, px, sl, 0.0, "REU_SAR");
   else        trade.Sell(lot, _Symbol, px, sl, 0.0, "REU_SAR");
  }

//+------------------------------------------------------------------+
void TrailBrokerSL()
  {
   ulong tk = 0; int dir = 0;
   FindMyPosition(tk, dir);
   if(tk == 0 || !PositionSelectByTicket(tk)) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;
   double desiredSL = NormalizeDouble((dir > 0) ? stLower : stUpper, _Digits);
   double curSL     = PositionGetDouble(POSITION_SL);
   double step      = MathMax(_Point * 5.0, lastATR * 0.15);

   if((dir > 0 && (curSL == 0.0 || desiredSL > curSL + step) && desiredSL < bid - minStops) ||
      (dir < 0 && (curSL == 0.0 || desiredSL < curSL - step) && desiredSL > ask + minStops))
      trade.PositionModify(tk, desiredSL, 0.0);
  }

//+------------------------------------------------------------------+
double ComputeLot(double stopDistPrice, double riskPct)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0.0) stepLot = 0.01;
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickVal <= 0.0 || stopDistPrice <= 0.0) return(minLot);

   double riskMoney   = AccountInfoDouble(ACCOUNT_BALANCE) * (riskPct / 100.0);
   double moneyPerLot = (stopDistPrice / tickSize) * tickVal;
   if(moneyPerLot <= 0.0) return(minLot);
   double raw = MathFloor((riskMoney / moneyPerLot) / stepLot) * stepLot;
   return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(raw, 2))));
  }

//+------------------------------------------------------------------+
void FindMyPosition(ulong &tk, int &dir)
  {
   tk = 0; dir = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ptk = PositionGetTicket(i);
      if(ptk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagic)
        {
         tk  = ptk;
         dir = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
         return;
        }
     }
  }

//+------------------------------------------------------------------+
void CloseMyPositions()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagic)
         trade.PositionClose(tk);
     }
  }

//+------------------------------------------------------------------+
bool InSession()
  {
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   if(InpSessionStartHour <= InpSessionEndHour)
      return(dt.hour >= InpSessionStartHour && dt.hour < InpSessionEndHour);
   return(dt.hour >= InpSessionStartHour || dt.hour < InpSessionEndHour);
  }

//+------------------------------------------------------------------+
bool IsRolloverHour()
  {
   if(!InpSkipRollover) return(false);
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   return(dt.hour == 21 || dt.hour == 22);
  }
//+------------------------------------------------------------------+
