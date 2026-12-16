//+------------------------------------------------------------------+
//|                                                  TrendPulse.mq5  |
//|                     Trend-following breakout system with ATR risk |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Trend filter (EMA) + Donchian breakout + ATR risk model"
#property strict

#include <Trade\Trade.mqh>

enum ENUM_RISK_MODE
  {
   RISK_PERCENT = 0,
   RISK_FIXED_LOT = 1
  };

input group           "=== Signal ==="
input ENUM_TIMEFRAMES InpTimeframe        = PERIOD_H1;
input int             InpFastEMA          = 50;
input int             InpSlowEMA          = 200;
input int             InpBreakoutBars     = 20;
input int             InpATRPeriod        = 14;
input int             InpADXPeriod        = 14;
input double          InpADXMin           = 20.0;

input group           "=== Risk ==="
input ENUM_RISK_MODE  InpRiskMode         = RISK_PERCENT;
input double          InpRiskPercent      = 1.0;
input double          InpFixedLot         = 0.10;
input double          InpStopATR          = 1.5;
input double          InpTakeATR          = 3.0;
input double          InpBreakEvenATR     = 1.0;
input double          InpTrailStartATR    = 1.5;
input double          InpTrailATR         = 2.0;

input group           "=== Filters ==="
input bool            InpUseSession       = true;
input int             InpSessionStartHour = 7;
input int             InpSessionEndHour   = 20;
input bool            InpUseFridayClose   = true;
input int             InpFridayCloseHour  = 20;
input int             InpMaxSpreadPoints  = 15;
input int             InpMaxTradesPerDay  = 3;
input double          InpMaxDailyLossPct  = 3.0;

input group           "=== Execution ==="
input long            InpMagic            = 20261215;
input int             InpSlippagePoints   = 10;
input bool            InpShowPanel        = true;
input bool            InpJournal          = true;
input string          InpJournalTag       = "";

CTrade   trade;
int      hFast = INVALID_HANDLE;
int      hSlow = INVALID_HANDLE;
int      hATR  = INVALID_HANDLE;
int      hADX  = INVALID_HANDLE;
int      journal = INVALID_HANDLE;

struct PosState
  {
   ulong  ticket;
   double entry;
   double risk;      // SL distance in price
   bool   breakEven;
  };
PosState states[];

datetime lastBarTime   = 0;
datetime dayStamp      = 0;
double   dayStartEquity = 0.0;
int      tradesToday    = 0;
bool     dayBlocked     = false;

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);

   hFast = iMA(_Symbol, InpTimeframe, InpFastEMA, 0, MODE_EMA, PRICE_CLOSE);
   hSlow = iMA(_Symbol, InpTimeframe, InpSlowEMA, 0, MODE_EMA, PRICE_CLOSE);
   hATR  = iATR(_Symbol, InpTimeframe, InpATRPeriod);
   hADX  = iADX(_Symbol, InpTimeframe, InpADXPeriod);

   if(hFast == INVALID_HANDLE || hSlow == INVALID_HANDLE ||
      hATR  == INVALID_HANDLE || hADX  == INVALID_HANDLE)
     {
      Print("TrendPulse: failed to create indicator handles");
      return(INIT_FAILED);
     }

   InitJournal();
   ArrayResize(states, 0);
   SyncStates();
   RebuildDayState();
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hFast != INVALID_HANDLE) IndicatorRelease(hFast);
   if(hSlow != INVALID_HANDLE) IndicatorRelease(hSlow);
   if(hATR  != INVALID_HANDLE) IndicatorRelease(hATR);
   if(hADX  != INVALID_HANDLE) IndicatorRelease(hADX);
   if(journal != INVALID_HANDLE)
     {
      FileClose(journal);
      journal = INVALID_HANDLE;
     }
   Comment("");
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   if(!IsTradeAllowed())
      return;

   RebuildDayState();
   ManagePositions();

   datetime barTime = iTime(_Symbol, InpTimeframe, 0);
   if(barTime == lastBarTime)
     {
      if(InpShowPanel)
         UpdatePanel();
      return;
     }

   if(lastBarTime == 0)
     {
      lastBarTime = barTime;
      return;
     }
   lastBarTime = barTime;

   if(InpShowPanel)
      UpdatePanel();

   if(dayBlocked || HasPosition())
      return;
   if(tradesToday >= InpMaxTradesPerDay)
      return;

   int signal = GetSignal();
   if(signal == 0)
      return;

   OpenTrade(signal);
  }

//+------------------------------------------------------------------+
void RebuildDayState()
  {
   datetime now = TimeCurrent();
   MqlDateTime t;
   TimeToStruct(now, t);
   t.hour = 0; t.min = 0; t.sec = 0;
   datetime today = StructToTime(t);

   if(today != dayStamp)
     {
      dayStamp        = today;
      dayStartEquity  = AccountInfoDouble(ACCOUNT_EQUITY);
      tradesToday     = 0;
      dayBlocked      = false;
     }

   if(dayStartEquity > 0.0)
     {
      double equity = AccountInfoDouble(ACCOUNT_EQUITY);
      double ddPct  = (dayStartEquity - equity) / dayStartEquity * 100.0;
      if(ddPct >= InpMaxDailyLossPct)
         dayBlocked = true;
     }
  }

//+------------------------------------------------------------------+
void InitJournal()
  {
   if(!InpJournal)
      return;

   string tag = (InpJournalTag == "") ? "" : "_" + InpJournalTag;
   string fname = StringFormat("TrendPulse_%s_%I64d%s.csv", _Symbol, InpMagic, tag);
   journal = FileOpen(fname, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(journal == INVALID_HANDLE)
     {
      PrintFormat("TrendPulse: journal open failed (%d)", GetLastError());
      return;
     }
   FileWrite(journal, "time", "position_id", "deal", "entry", "type", "volume",
             "price", "profit", "commission", "swap", "comment");
   FileFlush(journal);
  }

//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(journal == INVALID_HANDLE || trans.type != TRADE_TRANSACTION_DEAL_ADD)
      return;
   if(!HistoryDealSelect(trans.deal))
      return;
   if(HistoryDealGetString(trans.deal, DEAL_SYMBOL) != _Symbol)
      return;

   int entry = (int)HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
   string entryName = (entry == DEAL_ENTRY_IN) ? "in"
                      : (entry == DEAL_ENTRY_OUT) ? "out" : "inout";
   string typeName = (HistoryDealGetInteger(trans.deal, DEAL_TYPE) == DEAL_TYPE_BUY) ? "buy" : "sell";

   FileWrite(journal,
             TimeToString((datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME), TIME_DATE | TIME_SECONDS),
             (string)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID),
             (string)trans.deal,
             entryName,
             typeName,
             DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_VOLUME), 2),
             DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_PRICE), _Digits),
             DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_PROFIT), 2),
             DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_COMMISSION), 2),
             DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_SWAP), 2),
             HistoryDealGetString(trans.deal, DEAL_COMMENT));
   FileFlush(journal);
  }

//+------------------------------------------------------------------+
bool IsTradeAllowed()
  {
   if(!MQLInfoInteger(MQL_TRADE_ALLOWED) && !MQLInfoInteger(MQL_TESTER))
      return(false);
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) && !MQLInfoInteger(MQL_TESTER))
      return(false);
   return(true);
  }

//+------------------------------------------------------------------+
bool InSession()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);

   if(InpUseFridayClose && t.day_of_week == FRIDAY && t.hour >= InpFridayCloseHour)
      return(false);
   if(t.day_of_week == SATURDAY || t.day_of_week == SUNDAY)
      return(false);
   if(!InpUseSession)
      return(true);

   if(InpSessionStartHour <= InpSessionEndHour)
      return(t.hour >= InpSessionStartHour && t.hour < InpSessionEndHour);
   return(t.hour >= InpSessionStartHour || t.hour < InpSessionEndHour);
  }

//+------------------------------------------------------------------+
double CurrentSpreadPoints()
  {
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(_Point <= 0.0)
      return(0.0);
   return((ask - bid) / _Point);
  }

//+------------------------------------------------------------------+
bool HasPosition()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
int GetSignal()
  {
   double fast[], slow[], atr[], adx[];
   ArraySetAsSeries(fast, true);
   ArraySetAsSeries(slow, true);
   ArraySetAsSeries(atr, true);
   ArraySetAsSeries(adx, true);

   int need = InpBreakoutBars + 2;
   if(CopyBuffer(hFast, 0, 0, 3, fast) < 3)   return(0);
   if(CopyBuffer(hSlow, 0, 0, 3, slow) < 3)   return(0);
   if(CopyBuffer(hATR,  0, 0, 3, atr)  < 3)   return(0);
   if(CopyBuffer(hADX,  0, 0, 3, adx)  < 3)   return(0);

   if(atr[1] <= 0.0)
      return(0);
   if(adx[1] < InpADXMin)
      return(0);

   double high[], low[];
   ArraySetAsSeries(high, true);
   ArraySetAsSeries(low, true);
   if(CopyHigh(_Symbol, InpTimeframe, 0, need, high) < need) return(0);
   if(CopyLow(_Symbol, InpTimeframe, 0, need, low)   < need) return(0);

   double rangeHigh = high[2];
   double rangeLow  = low[2];
   for(int i = 2; i < need; i++)
     {
      if(high[i] > rangeHigh) rangeHigh = high[i];
      if(low[i]  < rangeLow)  rangeLow  = low[i];
     }

   double closePrev = iClose(_Symbol, InpTimeframe, 1);

   bool trendUp   = fast[1] > slow[1] && closePrev > slow[1];
   bool trendDown = fast[1] < slow[1] && closePrev < slow[1];

   if(trendUp && closePrev > rangeHigh)
      return(1);
   if(trendDown && closePrev < rangeLow)
      return(-1);
   return(0);
  }

//+------------------------------------------------------------------+
double CalcLot(double slDistance)
  {
   if(InpRiskMode == RISK_FIXED_LOT)
      return(NormalizeLot(InpFixedLot));
   if(slDistance <= 0.0)
      return(0.0);

   double balance   = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskMoney = balance * InpRiskPercent / 100.0;
   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tickSize <= 0.0 || tickValue <= 0.0)
      return(0.0);

   double lossPerLot = slDistance / tickSize * tickValue;
   if(lossPerLot <= 0.0)
      return(0.0);

   return(NormalizeLot(riskMoney / lossPerLot));
  }

//+------------------------------------------------------------------+
double NormalizeLot(double lot)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(lotStep <= 0.0)
      lotStep = 0.01;

   lot = MathFloor(lot / lotStep) * lotStep;
   if(lot < minLot) lot = minLot;
   if(lot > maxLot) lot = maxLot;
   return(NormalizeDouble(lot, 2));
  }

//+------------------------------------------------------------------+
double StopLevelDistance()
  {
   long stopLevel = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   return((double)stopLevel * _Point);
  }

//+------------------------------------------------------------------+
void OpenTrade(int direction)
  {
   if(!InSession())
      return;
   if(CurrentSpreadPoints() > InpMaxSpreadPoints)
      return;

   double atr[];
   ArraySetAsSeries(atr, true);
   if(CopyBuffer(hATR, 0, 0, 3, atr) < 3)
      return;
   double atrValue = atr[1];
   if(atrValue <= 0.0)
      return;

   double slDistance = InpStopATR * atrValue;
   double tpDistance = InpTakeATR * atrValue;
   double lot        = CalcLot(slDistance);
   if(lot <= 0.0)
      return;

   double minDist = StopLevelDistance() + SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) * _Point;
   if(slDistance < minDist)
      return;

   bool ok = false;
   if(direction > 0)
     {
      double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      double sl  = NormalizeDouble(ask - slDistance, _Digits);
      double tp  = NormalizeDouble(ask + tpDistance, _Digits);
      ok = trade.Buy(lot, _Symbol, 0.0, sl, tp, "TrendPulse");
     }
   else
     {
      double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      double sl  = NormalizeDouble(bid + slDistance, _Digits);
      double tp  = NormalizeDouble(bid - tpDistance, _Digits);
      ok = trade.Sell(lot, _Symbol, 0.0, sl, tp, "TrendPulse");
     }

   if(ok)
     {
      tradesToday++;
      SyncStates();
      PrintFormat("TrendPulse: %s %.2f lots, ATR=%.5f, SL=%.1f pips",
                  direction > 0 ? "BUY" : "SELL", lot, atrValue, slDistance / _Point);
     }
   else
      PrintFormat("TrendPulse: order failed ret=%d (%s)", trade.ResultRetcode(),
                  trade.ResultRetcodeDescription());
  }

//+------------------------------------------------------------------+
void SyncStates()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;

      int idx = FindState(ticket);
      if(idx >= 0)
         continue;

      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl    = PositionGetDouble(POSITION_SL);
      double risk  = MathAbs(entry - sl);

      if(risk <= 0.0)
        {
         double atr[];
         ArraySetAsSeries(atr, true);
         if(CopyBuffer(hATR, 0, 0, 3, atr) >= 3)
            risk = InpStopATR * atr[1];
        }

      int n = ArraySize(states);
      ArrayResize(states, n + 1);
      states[n].ticket    = ticket;
      states[n].entry     = entry;
      states[n].risk      = risk;
      states[n].breakEven = false;
     }

   for(int i = ArraySize(states) - 1; i >= 0; i--)
     {
      if(!PositionSelectByTicket(states[i].ticket))
        {
         for(int j = i; j < ArraySize(states) - 1; j++)
            states[j] = states[j + 1];
         ArrayResize(states, ArraySize(states) - 1);
        }
     }
  }

//+------------------------------------------------------------------+
int FindState(ulong ticket)
  {
   for(int i = 0; i < ArraySize(states); i++)
      if(states[i].ticket == ticket)
         return(i);
   return(-1);
  }

//+------------------------------------------------------------------+
void ManagePositions()
  {
   SyncStates();

   for(int i = 0; i < ArraySize(states); i++)
     {
      if(!PositionSelectByTicket(states[i].ticket))
         continue;

      long   type   = PositionGetInteger(POSITION_TYPE);
      double entry  = states[i].entry;
      double risk   = states[i].risk;
      double slCur  = PositionGetDouble(POSITION_SL);
      double tpCur  = PositionGetDouble(POSITION_TP);
      double price  = (type == POSITION_TYPE_BUY) ? SymbolInfoDouble(_Symbol, SYMBOL_BID)
                                                 : SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      if(risk <= 0.0)
         continue;

      double profitDist = (type == POSITION_TYPE_BUY) ? (price - entry) : (entry - price);
      double newSL = slCur;

      if(!states[i].breakEven && profitDist >= InpBreakEvenATR * risk)
        {
         newSL = (type == POSITION_TYPE_BUY)
                 ? NormalizeDouble(entry + _Point, _Digits)
                 : NormalizeDouble(entry - _Point, _Digits);
         states[i].breakEven = true;
        }

      if(profitDist >= InpTrailStartATR * risk)
        {
         double atr[];
         ArraySetAsSeries(atr, true);
         if(CopyBuffer(hATR, 0, 0, 3, atr) >= 3 && atr[1] > 0.0)
           {
            double trail = InpTrailATR * atr[1];
            double cand  = (type == POSITION_TYPE_BUY) ? price - trail : price + trail;
            cand = NormalizeDouble(cand, _Digits);
            if(type == POSITION_TYPE_BUY && cand > newSL)
               newSL = cand;
            if(type == POSITION_TYPE_SELL && cand < newSL)
               newSL = cand;
           }
        }

      double minDist = StopLevelDistance();
      bool valid = (type == POSITION_TYPE_BUY)
                   ? (newSL < price - minDist && newSL > slCur + _Point / 2)
                   : (newSL > price + minDist && (slCur == 0.0 || newSL < slCur - _Point / 2));
      if(!valid)
         continue;

      if(!trade.PositionModify(states[i].ticket, newSL, tpCur))
         PrintFormat("TrendPulse: modify failed ret=%d (%s)",
                     trade.ResultRetcode(), trade.ResultRetcodeDescription());
     }
  }

//+------------------------------------------------------------------+
void UpdatePanel()
  {
   double fast[], slow[], atr[], adx[];
   ArraySetAsSeries(fast, true);
   ArraySetAsSeries(slow, true);
   ArraySetAsSeries(atr, true);
   ArraySetAsSeries(adx, true);
   if(CopyBuffer(hFast, 0, 0, 2, fast) < 2) return;
   if(CopyBuffer(hSlow, 0, 0, 2, slow) < 2) return;
   if(CopyBuffer(hATR,  0, 0, 2, atr)  < 2) return;
   if(CopyBuffer(hADX,  0, 0, 2, adx)  < 2) return;

   string trend = (fast[1] > slow[1]) ? "UP" : "DOWN";
   double exEquity = AccountInfoDouble(ACCOUNT_EQUITY) - dayStartEquity;

   string txt = StringFormat(
                   "TrendPulse v1.00\n"
                   "Trend: %s   ADX: %.1f   ATR: %.5f\n"
                   "Spread: %.1f p   Trades today: %d/%d\n"
                   "Day P/L: %.2f   %s",
                   trend, adx[1], atr[1], CurrentSpreadPoints(),
                   tradesToday, InpMaxTradesPerDay, exEquity,
                   dayBlocked ? "BLOCKED (daily loss)" : "active");
   Comment(txt);
  }
//+------------------------------------------------------------------+
