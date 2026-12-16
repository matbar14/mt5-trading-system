//+------------------------------------------------------------------+
//|                                        EntropySuperTrendSAR.mq5  |
//|     SuperTrend Stop-and-Reverse filtered by Permutation Entropy  |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "M15 SuperTrend Stop-and-Reverse with Bandt-Pompe Permutation Entropy filter"
#property strict

#include <Trade\Trade.mqh>

input group           "=== SuperTrend & Entropy ==="
input ENUM_TIMEFRAMES InpTimeframe         = PERIOD_M15;
input int             InpATRPeriod         = 14;
input double          InpSTMult            = 3.50;   // SuperTrend ATR multiplier
input int             InpPEWindow          = 25;     // Closes window for Permutation Entropy (order=3)
input double          InpMaxPE             = 0.92;   // Max normalized PE to allow entry/flip (1.0 = off)

input group           "=== Higher-TF Trend Filter ==="
input bool            InpUseHTFTrend       = false;  // Filter entries by higher-TF EMA
input ENUM_TIMEFRAMES InpHTFTimeframe      = PERIOD_H4;
input int             InpHTFEMAPeriod      = 20;     // Higher-TF EMA period

input group           "=== Stops & Trailing ==="
input bool            InpUseBandHardSL     = true;   // Set broker SL at SuperTrend band (else wide safety SL)
input double          InpSafetySLMult      = 1.50;   // When HardSL=false, broker safety SL = band * mult
input double          InpTrailStepATR      = 0.15;   // Min ATR step to move broker SL
input double          InpBreakEvenATR      = 0.0;    // >0 moves SL to BE(+0.05*ATR) after +N*ATR profit

input group           "=== Risk & Session ==="
input double          InpRiskPercent       = 1.00;   // Risk % of balance on initial SuperTrend distance
input double          InpFixedLot          = 0.0;    // >0 overrides dynamic lot
input bool            InpUseSession        = true;
input int             InpSessionStartHour  = 7;      // Server hour start (UTC on Exness)
input int             InpSessionEndHour    = 17;     // Server hour end (exclusive)
input bool            InpCloseOutOfSession = false;  // Flatten open positions outside session
input bool            InpSkipRollover      = true;   // Skip entries/flips during 21:00..22:59 server time
input double          InpMaxSpreadATR      = 0.25;   // Max spread / ATR to enter
input double          InpMaxDailyLossPct   = 3.0;    // Daily equity stop (%)

input group           "=== Execution ==="
input long            InpMagic             = 20261218;
input int             InpSlippagePoints    = 15;
input bool            InpShowPanel         = false;
input bool            InpJournal           = true;
input string          InpJournalTag        = "";

CTrade   trade;
int      hATR           = INVALID_HANDLE;
int      hHTFEMA        = INVALID_HANDLE;
int      journal        = INVALID_HANDLE;

datetime lastBarTime    = 0;
datetime dayStamp       = 0;
double   dayStartEquity = 0.0;
bool     dayBlocked     = false;

bool     stInit         = false;
int      stDir          = 0;
double   stUpper        = 0.0;
double   stLower        = 0.0;
double   lastPE         = 1.0;
double   lastATR        = 0.0;
double   lastEntryPx    = 0.0;
ulong    lastPosTicket  = 0;
string   gStatus        = "INIT";

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);

   hATR = iATR(_Symbol, InpTimeframe, InpATRPeriod);
   if(hATR == INVALID_HANDLE)
      return(INIT_FAILED);

   if(InpUseHTFTrend)
     {
      hHTFEMA = iMA(_Symbol, InpHTFTimeframe, InpHTFEMAPeriod, 0, MODE_EMA, PRICE_CLOSE);
      if(hHTFEMA == INVALID_HANDLE)
         return(INIT_FAILED);
     }

   if(InpJournal)
     {
      string tag = (InpJournalTag == "") ? "" : "_" + InpJournalTag;
      string fn  = StringFormat("EntropyST_%s_%I64d%s.csv", _Symbol, InpMagic, tag);
      journal = FileOpen(fn, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
      if(journal != INVALID_HANDLE)
        {
         FileWrite(journal, "time", "pos_id", "entry", "type", "vol", "price", "profit", "comm", "comment");
         FileFlush(journal);
        }
     }

   RebuildDayState();
   PrintFormat("EntropySuperTrendSAR INIT: sym=%s tf=%s atr=%d mult=%.2f peWin=%d maxPE=%.2f sess=%d..%d risk=%.2f%%",
               _Symbol, EnumToString(InpTimeframe), InpATRPeriod, InpSTMult, InpPEWindow, InpMaxPE,
               InpSessionStartHour, InpSessionEndHour, InpRiskPercent);
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hATR != INVALID_HANDLE) IndicatorRelease(hATR);
   if(hHTFEMA != INVALID_HANDLE) IndicatorRelease(hHTFEMA);
   if(journal != INVALID_HANDLE) FileClose(journal);
   if(InpShowPanel) Comment("");
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   CheckDailyReset();

   if(InpMaxDailyLossPct > 0.0 && !dayBlocked && dayStartEquity > 0.0)
     {
      double ddPct = (dayStartEquity - AccountInfoDouble(ACCOUNT_EQUITY)) / dayStartEquity * 100.0;
      if(ddPct >= InpMaxDailyLossPct)
        {
         dayBlocked = true;
         CloseMyPositions();
         gStatus = "DAILY_LOSS_STOP";
         UpdatePanel();
         return;
        }
     }

   if(InpCloseOutOfSession && InpUseSession && !InSession())
     {
      CloseMyPositions();
      gStatus = "OUT_OF_SESSION";
      UpdatePanel();
      return;
     }

   datetime barTime = iTime(_Symbol, InpTimeframe, 0);
   if(barTime == 0) return;

   if(!stInit)
     {
      if(!WarmupSuperTrend())
         return;
      lastBarTime = barTime;
     }
   else if(barTime != lastBarTime)
     {
      lastBarTime = barTime;
      OnNewClosedBar();
     }

   ManageBreakEven();
   UpdatePanel();
  }

//+------------------------------------------------------------------+
bool WarmupSuperTrend()
  {
   int warmup = MathMin(200, Bars(_Symbol, InpTimeframe) - 2);
   if(warmup < 30) return(false);
   MqlRates r[];
   double atr[];
   ArraySetAsSeries(r, false);
   ArraySetAsSeries(atr, false);
   if(CopyRates(_Symbol, InpTimeframe, 1, warmup, r) < warmup) return(false);
   if(CopyBuffer(hATR, 0, 1, warmup, atr) < warmup) return(false);

   int dir = (r[0].close > 0.5 * (r[0].high + r[0].low)) ? 1 : -1;
   double hl0 = 0.5 * (r[0].high + r[0].low);
   double ub = hl0 + InpSTMult * atr[0];
   double lb = hl0 - InpSTMult * atr[0];

   for(int i = 1; i < warmup; i++)
     {
      double hl = 0.5 * (r[i].high + r[i].low);
      double rawU = hl + InpSTMult * atr[i];
      double rawL = hl - InpSTMult * atr[i];
      ub = (r[i-1].close <= ub) ? MathMin(rawU, ub) : rawU;
      lb = (r[i-1].close >= lb) ? MathMax(rawL, lb) : rawL;
      if(dir == 1 && r[i].close < lb)
         dir = -1;
      else if(dir == -1 && r[i].close > ub)
         dir = 1;
     }

   stDir   = dir;
   stUpper = ub;
   stLower = lb;
   lastATR = atr[warmup - 1];
   stInit  = true;
   return(true);
  }

//+------------------------------------------------------------------+
void OnNewClosedBar()
  {
   MqlRates r[];
   double atr[];
   ArraySetAsSeries(r, true);   // r[0] = last closed bar (shift 1), r[1] = shift 2
   ArraySetAsSeries(atr, true);
   int need = MathMax(InpPEWindow + 2, 4);
   if(CopyRates(_Symbol, InpTimeframe, 1, need, r) < need) return;
   if(CopyBuffer(hATR, 0, 1, 2, atr) < 2) return;

   lastATR = atr[0];
   double hl   = 0.5 * (r[0].high + r[0].low);
   double rawU = hl + InpSTMult * lastATR;
   double rawL = hl - InpSTMult * lastATR;

   stUpper = (r[1].close <= stUpper) ? MathMin(rawU, stUpper) : rawU;
   stLower = (r[1].close >= stLower) ? MathMax(rawL, stLower) : rawL;

   int newDir = stDir;
   if(stDir == 1 && r[0].close < stLower)
      newDir = -1;
   else if(stDir == -1 && r[0].close > stUpper)
      newDir = 1;

   lastPE = ComputePermEntropyOrder3(r, InpPEWindow);

   bool flipped = (newDir != stDir);
   stDir = newDir;

   if(flipped)
     {
      if(IsRolloverHour())
        {
         gStatus = "SKIP_ROLLOVER";
         return;
        }

      // Close any opposite open position on SuperTrend flip
      int curDir = 0;
      ulong curTk = 0;
      FindMyPosition(curTk, curDir);
      if(curTk != 0 && curDir != stDir)
         CloseMyPositions();

      if(dayBlocked)
        {
         gStatus = "DAY_BLOCKED";
         return;
        }
      if(InpUseSession && !InSession())
        {
         gStatus = "OUT_OF_SESSION";
         return;
        }
      if(lastPE > InpMaxPE)
        {
         gStatus = StringFormat("HIGH_PE(%.3f)", lastPE);
         return;
        }
      if(!AllowHTFDirection(stDir))
        {
         gStatus = "HTF_FILTER";
         return;
        }

      double spread = SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID);
      if(lastATR > 0.0 && InpMaxSpreadATR > 0.0 && spread > lastATR * InpMaxSpreadATR)
        {
         gStatus = "WIDE_SPREAD";
         return;
        }

      OpenPosition(stDir);
     }
   else
     {
      TrailBrokerSL();
     }
  }

//+------------------------------------------------------------------+
bool AllowHTFDirection(int dir)
  {
   if(!InpUseHTFTrend || hHTFEMA == INVALID_HANDLE)
      return(true);
   double emaBuf[];
   double closeBuf[];
   ArraySetAsSeries(emaBuf, true);
   ArraySetAsSeries(closeBuf, true);
   if(CopyBuffer(hHTFEMA, 0, 1, 1, emaBuf) < 1) return(false);
   if(CopyClose(_Symbol, InpHTFTimeframe, 1, 1, closeBuf) < 1) return(false);
   if(dir > 0) return(closeBuf[0] > emaBuf[0]);
   if(dir < 0) return(closeBuf[0] < emaBuf[0]);
   return(false);
  }

//+------------------------------------------------------------------+
double ComputePermEntropyOrder3(const MqlRates &r[], int win)
  {
   // r is series (r[0] newest closed, r[win-1] oldest). Iterate chronologically!
   if(win < 5) return(1.0);
   int counts[6];
   ArrayInitialize(counts, 0);
   int total = win - 2;
   for(int k = win - 1; k >= 2; k--)
     {
      double a = r[k].close;
      double b = r[k - 1].close;
      double c = r[k - 2].close;
      int pat = 0;
      if(a <= b)
        {
         if(b <= c)      pat = 0; // (0,1,2)
         else if(a <= c) pat = 1; // (0,2,1)
         else            pat = 4; // (2,0,1)
        }
      else
        {
         if(a <= c)      pat = 2; // (1,0,2)
         else if(b <= c) pat = 3; // (1,2,0)
         else            pat = 5; // (2,1,0)
        }
      counts[pat]++;
     }
   double h = 0.0;
   for(int p = 0; p < 6; p++)
     {
      if(counts[p] > 0)
        {
         double prob = (double)counts[p] / (double)total;
         h -= prob * MathLog(prob);
        }
     }
   return(h / MathLog(6.0));
  }

//+------------------------------------------------------------------+
void OpenPosition(int dir)
  {
   ulong tk = 0;
   int curDir = 0;
   FindMyPosition(tk, curDir);
   if(tk != 0) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double px  = (dir > 0) ? ask : bid;

   double band   = (dir > 0) ? stLower : stUpper;
   double bandDist = MathAbs(px - band);
   double slDist = MathMax(bandDist, lastATR * 1.5);
   double lot    = ComputeLot(slDist);
   if(lot <= 0.0) return;

   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;
   double useDist  = InpUseBandHardSL ? MathMax(bandDist, minStops + 5.0 * _Point)
                                      : MathMax(slDist * InpSafetySLMult, minStops + 5.0 * _Point);
   double sl = NormalizeDouble((dir > 0) ? (px - useDist) : (px + useDist), _Digits);

   bool ok = (dir > 0) ? trade.Buy(lot, _Symbol, px, sl, 0.0, "EST_SAR")
                       : trade.Sell(lot, _Symbol, px, sl, 0.0, "EST_SAR");
   if(ok)
     {
      lastEntryPx   = px;
      lastPosTicket = 0;
      gStatus       = (dir > 0) ? "LONG_OPEN" : "SHORT_OPEN";
     }
  }

//+------------------------------------------------------------------+
void TrailBrokerSL()
  {
   ulong tk = 0;
   int dir = 0;
   FindMyPosition(tk, dir);
   if(tk == 0 || !PositionSelectByTicket(tk)) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;

   double band = (dir > 0) ? stLower : stUpper;
   double desiredSL = InpUseBandHardSL
                      ? NormalizeDouble(band, _Digits)
                      : NormalizeDouble((dir > 0) ? (band - lastATR * (InpSafetySLMult - 1.0))
                                                  : (band + lastATR * (InpSafetySLMult - 1.0)), _Digits);

   double curSL = PositionGetDouble(POSITION_SL);
   double step  = MathMax(_Point * 5.0, lastATR * InpTrailStepATR);

   bool better = (dir > 0 && (curSL == 0.0 || desiredSL > curSL + step) && desiredSL < bid - minStops) ||
                 (dir < 0 && (curSL == 0.0 || desiredSL < curSL - step) && desiredSL > ask + minStops);
   if(better)
      trade.PositionModify(tk, desiredSL, 0.0);
  }

//+------------------------------------------------------------------+
void ManageBreakEven()
  {
   if(InpBreakEvenATR <= 0.0 || lastATR <= 0.0) return;
   ulong tk = 0;
   int dir = 0;
   FindMyPosition(tk, dir);
   if(tk == 0 || !PositionSelectByTicket(tk)) return;

   double entry = PositionGetDouble(POSITION_PRICE_OPEN);
   double curSL = PositionGetDouble(POSITION_SL);
   double bid   = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask   = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;

   double profit = (dir > 0) ? (bid - entry) : (entry - ask);
   if(profit < lastATR * InpBreakEvenATR) return;

   double beSL = NormalizeDouble((dir > 0) ? (entry + 0.05 * lastATR) : (entry - 0.05 * lastATR), _Digits);
   if((dir > 0 && (curSL == 0.0 || beSL > curSL) && beSL < bid - minStops) ||
      (dir < 0 && (curSL == 0.0 || beSL < curSL) && beSL > ask + minStops))
      trade.PositionModify(tk, beSL, 0.0);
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
      return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(l, 2))));
     }

   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickVal <= 0.0 || stopDistPrice <= 0.0)
      return(minLot);

   double riskMoney   = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0);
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
void RebuildDayState()
  {
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   dt.hour = 0; dt.min = 0; dt.sec = 0;
   dayStamp = StructToTime(dt);
   dayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   dayBlocked = false;
  }

//+------------------------------------------------------------------+
void CheckDailyReset()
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
  }

//+------------------------------------------------------------------+
void UpdatePanel()
  {
   if(!InpShowPanel) return;
   double spPts = (SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID)) / _Point;
   Comment(StringFormat("EntropySuperTrendSAR | %s M15\nstDir=%d | PE=%.3f (max=%.2f) | ATR=%.5f | sp=%.0fpt\n%s",
                        _Symbol, stDir, lastPE, InpMaxPE, lastATR, spPts, gStatus));
  }

//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(journal == INVALID_HANDLE) return;
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD || trans.deal == 0) return;
   if(!HistoryDealSelect(trans.deal)) return;
   if(HistoryDealGetString(trans.deal, DEAL_SYMBOL) != _Symbol) return;
   if(HistoryDealGetInteger(trans.deal, DEAL_MAGIC) != InpMagic) return;

   long   entryType = HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
   long   dealType  = HistoryDealGetInteger(trans.deal, DEAL_TYPE);
   long   posId     = HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID);
   double vol       = HistoryDealGetDouble(trans.deal, DEAL_VOLUME);
   double price     = HistoryDealGetDouble(trans.deal, DEAL_PRICE);
   double profit    = HistoryDealGetDouble(trans.deal, DEAL_PROFIT);
   double comm      = HistoryDealGetDouble(trans.deal, DEAL_COMMISSION);
   string cmt       = HistoryDealGetString(trans.deal, DEAL_COMMENT);
   datetime tm      = (datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME);

   string eStr = (entryType == DEAL_ENTRY_IN) ? "in" : ((entryType == DEAL_ENTRY_OUT) ? "out" : "inout");
   string tStr = (dealType == DEAL_TYPE_BUY) ? "buy" : "sell";
   FileWrite(journal, TimeToString(tm, TIME_DATE | TIME_SECONDS), IntegerToString(posId),
             eStr, tStr, DoubleToString(vol, 2), DoubleToString(price, _Digits),
             DoubleToString(profit, 2), DoubleToString(comm, 2), cmt);
   FileFlush(journal);
  }
//+------------------------------------------------------------------+
