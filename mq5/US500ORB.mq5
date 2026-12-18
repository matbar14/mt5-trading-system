//+------------------------------------------------------------------+
//|                                                    US500ORB.mq5  |
//| Opening Range Breakout for index CFDs (built for US500).         |
//| Research on 2026 real ticks (M1): impulses do NOT continue on    |
//| US500, but the first-30-min range breakout of the US cash        |
//| session carries a trend-day tail edge.                           |
//| Core: one first breakout of the opening range, SL at the         |
//| opposite range edge, force-flat at session end.                  |
//| Extensions: partial fix at +1R with BE stop, and re-entries in   |
//| the direction of the first trade on new day-extreme break with   |
//| a short stop (0.5 * range width).                                |
//+------------------------------------------------------------------+
#property copyright "trading-system"
#property version   "2.00"
#property strict

#include <Trade/Trade.mqh>

CTrade trade;

input group           "=== Execution ==="
input long            InpMagic              = 20261220;
input int             InpSlippagePoints     = 15;
input bool            InpJournal            = true;
input string          InpJournalTag         = "";

input group           "=== ORB (server hours) ==="
input int             InpOrbMinutes         = 30;     // Opening range length, minutes
input int             InpSessStartHour      = 13;     // US cash session start (server, UTC)
input int             InpSessStartMin       = 30;
input int             InpSessEndHour        = 20;     // Force-flat hour (server, UTC)
input double          InpRiskPercent        = 0.8;    // Risk % per trade
input double          InpFixedLot           = 0.0;    // >0 overrides dynamic lot (risk-capped)
input double          InpTPRMult            = 0.0;    // >0: hard TP at R*mult (0 = ride)
input double          InpMaxSpreadATR       = 0.30;   // Skip day when spread/ATR above this

input group           "=== Trade management ==="
input double          InpPartialPct         = 50.0;   // % of volume fixed at +1R (0 = off)
input bool            InpBEAfterPartial     = true;   // Move stop to BE after partial fix
input double          InpTrailRMult         = 0.0;    // >0: after partial, trail remainder at mult*R
input int             InpReentryMax         = 0;      // Re-entries per day after full close
input double          InpReStopRMult        = 0.5;    // Re-entry stop = mult * range width

input group           "=== Inefficiency regime (Hawkes intensity) ==="
input int             InpMaxHawkesI         = 12;     // Skip entry when intensity >= this (0 = off)
input int             InpHawkesWindow       = 48;     // Intensity window, M5 bars (4h)
input double          InpHawkesSig          = 2.0;    // "Big" return threshold, sigma of day profile

input group           "=== Misc ==="
input bool            InpBlockMonday        = false;

int      journal = INVALID_HANDLE;
int      hATR5 = INVALID_HANDLE;
double   gATR = 0.0;
datetime gATRBar = 0;

// --- day state
datetime gDay = 0;
double   gRangeHi = 0.0, gRangeLo = 0.0;
double   gDayHi = 0.0, gDayLo = 0.0;    // running extremes since session start
int      gFirstDir = 0;                 // direction of the first trade of the day
int      gReLeft = 0;                   // re-entries remaining today
double   gDayStartEquity = 0.0;
bool     gBlocked = false;              // day blocked (monday / day-stop)

// --- position state (netting: one position per symbol)
ulong    gPosTicket = 0;
int      gPosDir = 0;
double   gPosEntry = 0.0, gPosSL0 = 0.0, gW = 0.0;
bool     gPartialDone = false;
double   gTrailBest = 0.0;

// --- Hawkes intensity state: density of >InpHawkesSig seasonal-sigma returns
//     in the last InpHawkesWindow M5 bars. Seasonality = per-hour EMA of |ret|.
double   gTodMed[24];          // per-hour EMA of |M5 ret|
datetime gTodBar = 0;         // last M5 bar processed
double   gPrevClose5 = 0.0;
double   gHawkesI = 0.0;       // current intensity (count in window)

// --- per-position audit
double   pPnl = 0.0, pComm = 0.0, pSwap = 0.0;

//+------------------------------------------------------------------+
bool ExecOK(const bool res, const string what)
  {
   uint rc = trade.ResultRetcode();
   if(res && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_DONE_PARTIAL || rc == TRADE_RETCODE_PLACED))
      return(true);
   PrintFormat("ORB EXEC FAIL %s: retcode=%u (%s)", what, rc, trade.ResultRetcodeDescription());
   return(false);
  }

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
      double moneyPerLotF = (stopDistPrice / tickSize) * tickVal;
      double capLot = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0) / moneyPerLotF;
      if(capLot < minLot) return(0.0);
      return(MathMin(l, NormalizeDouble(MathFloor(capLot / stepLot) * stepLot, 2)));
     }

   double riskMoney = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0);
   double moneyPerLot = (stopDistPrice / tickSize) * tickVal;
   if(moneyPerLot <= 0.0) return(0.0);
   double raw = MathFloor((riskMoney / moneyPerLot) / stepLot) * stepLot;
   if(raw < minLot) return(0.0);
   return(MathMin(maxLot, NormalizeDouble(raw, 2)));
  }

int CountMyPositions()
  {
   if(PositionSelect(_Symbol) && PositionGetInteger(POSITION_MAGIC) == InpMagic)
      return(1);
   return(0);
  }

void CloseMyPositions(const string why)
  {
   if(PositionSelect(_Symbol) && PositionGetInteger(POSITION_MAGIC) == InpMagic)
     {
      ulong tk = (ulong)PositionGetInteger(POSITION_TICKET);
      if(!ExecOK(trade.PositionClose(_Symbol, InpSlippagePoints), "CLOSE_" + why))
         PrintFormat("ORB: retry close #%I64u next tick", tk);
     }
  }

bool SpreadOK()
  {
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(gATR <= 0.0 || InpMaxSpreadATR <= 0.0) return(true);
   return((ask - bid) / gATR <= InpMaxSpreadATR);
  }

void UpdateHawkes()
  {
   // update seasonality profile + intensity on each closed M5 bar
   datetime b5 = iTime(_Symbol, PERIOD_M5, 1);
   if(b5 == gTodBar) return;
   if(b5 == 0) return;
   gTodBar = b5;
   double c5 = iClose(_Symbol, PERIOD_M5, 1);
   if(gPrevClose5 > 0.0)
     {
      double r = MathAbs(c5 - gPrevClose5);
      MqlDateTime t5;
      TimeToStruct(b5, t5);
      int h = t5.hour;
      if(gTodMed[h] <= 0.0) gTodMed[h] = r;
      else                  gTodMed[h] = gTodMed[h] * 0.99 + r * 0.01;   // ~100-bar memory per hour slot
      // renormalize recent returns and count big ones
      double sig = MathMax(gTodMed[h], 1e-12);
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

void ResetDay()
  {
   gRangeHi = 0.0; gRangeLo = 0.0;
   gDayHi = 0.0;   gDayLo = 0.0;
   gFirstDir = 0;
   gReLeft = InpReentryMax;
   gBlocked = false;
   gPosTicket = 0; gPosDir = 0;
   gPartialDone = false;
   gTrailBest = 0.0;
  }

void OnTick()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   int nowMin = t.hour * 60 + t.min;
   int startMin = InpSessStartHour * 60 + InpSessStartMin;
   int endMin   = InpSessEndHour * 60;

   // --- day rollover (single owner)
   datetime today = iTime(_Symbol, PERIOD_D1, 0);
   if(today != gDay)
     {
      gDay = today;
      ResetDay();
      gDayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
     }

   // --- ATR refresh once per M5 bar
   UpdateHawkes();
   datetime ab = iTime(_Symbol, PERIOD_M5, 1);
   if(ab != gATRBar)
     {
      double a[1];
      if(CopyBuffer(hATR5, 0, 1, 1, a) == 1 && a[0] > 0.0)
         gATR = a[0];
      gATRBar = ab;
     }

   // --- outside session / weekend / blocked day: flat
   bool mondayBlock = (InpBlockMonday && t.day_of_week == MONDAY);
   if(t.day_of_week == SATURDAY || t.day_of_week == SUNDAY || mondayBlock ||
      nowMin >= endMin || nowMin < startMin)
     {
      if(CountMyPositions() > 0)
         CloseMyPositions("SESSION_END");
      return;
     }

   // --- daily loss guard (~2R): flat, day over
   if(!gBlocked && gDayStartEquity > 0.0 && CountMyPositions() > 0)
     {
      double dd = (gDayStartEquity - AccountInfoDouble(ACCOUNT_EQUITY)) / gDayStartEquity * 100.0;
      if(dd >= 2.0 * InpRiskPercent)
        {
         CloseMyPositions("DAY_STOP");
         gBlocked = true;
         return;
        }
     }

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   // --- opening range
   if(gRangeHi <= 0.0 && nowMin >= startMin + InpOrbMinutes)
     {
      datetime sessStart = TimeCurrent() - (nowMin - startMin) * 60;
      MqlRates r[];
      ArraySetAsSeries(r, true);
      int cnt = CopyRates(_Symbol, PERIOD_M1, sessStart, sessStart + InpOrbMinutes * 60 - 1, r);
      if(cnt >= InpOrbMinutes / 2)
        {
         double hi = r[0].high, lo = r[0].low;
         for(int i = 1; i < cnt; i++)
           {
            hi = MathMax(hi, r[i].high);
            lo = MathMin(lo, r[i].low);
           }
         if(hi > lo && hi - lo > (ask - bid) * 2.0)
           {
            gRangeHi = hi; gRangeLo = lo;
            gDayHi = hi;   gDayLo = lo;
           }
        }
      if(gRangeHi <= 0.0) return;
     }
   if(gRangeHi <= 0.0) return;

   // --- running day extremes (every tick, incl. while position is open);
   // re-entry logic compares against the PRE-tick level (new break = true new extreme)
   double dHiPrev = gDayHi, dLoPrev = gDayLo;
   if(bid > gDayHi) gDayHi = bid;
   if(gDayLo <= 0.0 || bid < gDayLo) gDayLo = bid;

   // --- manage open position
   if(CountMyPositions() > 0)
     {
      if(gPosTicket == 0)
        {
         // (re)acquire after restart
         gPosTicket = (ulong)PositionGetInteger(POSITION_TICKET);
         if(gPosEntry <= 0.0)
           {
            gPosEntry  = PositionGetDouble(POSITION_PRICE_OPEN);
            gPosSL0    = PositionGetDouble(POSITION_SL);
            gPosDir    = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
            gW         = (gPosSL0 > 0.0) ? MathAbs(gPosEntry - gPosSL0) : gRangeHi - gRangeLo;
           }
        }
      double W = (gW > 0.0) ? gW : (gRangeHi - gRangeLo);
      // hard TP
      if(InpTPRMult > 0.0 && PositionGetDouble(POSITION_TP) <= 0.0)
        {
         double tp = (gPosDir > 0) ? NormalizeDouble(gPosEntry + W * InpTPRMult, _Digits)
                                   : NormalizeDouble(gPosEntry - W * InpTPRMult, _Digits);
         ExecOK(trade.PositionModify(gPosTicket, PositionGetDouble(POSITION_SL), tp), "SET_TP");
        }
      // partial fix at +1R
      if(InpPartialPct > 0.0 && !gPartialDone)
        {
         double fav = (gPosDir > 0) ? (bid - gPosEntry) : (gPosEntry - ask);
         if(fav >= W)
           {
            double vol  = PositionGetDouble(POSITION_VOLUME);
            double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
            if(step <= 0.0) step = 0.01;
            double part = MathFloor(vol * InpPartialPct / 100.0 / step) * step;
            double minV = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
            if(part >= minV && vol - part >= minV)
              {
               if(ExecOK(trade.PositionClosePartial(gPosTicket, part, InpSlippagePoints), "PARTIAL"))
                 {
                  gPartialDone = true;
                  if(InpBEAfterPartial)
                    {
                     double be = (gPosDir > 0) ? NormalizeDouble(gPosEntry + (ask - bid), _Digits)
                                               : NormalizeDouble(gPosEntry - (ask - bid), _Digits);
                     ExecOK(trade.PositionModify(gPosTicket, be, PositionGetDouble(POSITION_TP)), "BE");
                    }
                  gTrailBest = (gPosDir > 0) ? (bid - gPosEntry) : (gPosEntry - ask);
                 }
              }
            else
               gPartialDone = true;   // volume too small to split: skip partial
           }
        }
      // trail remainder behind the running best price
      if(InpTrailRMult > 0.0 && gPartialDone)
        {
         double fav = (gPosDir > 0) ? (bid - gPosEntry) : (gPosEntry - ask);
         if(fav > gTrailBest) gTrailBest = fav;
         double curSL = PositionGetDouble(POSITION_SL);
         double newSL = (gPosDir > 0) ? NormalizeDouble(gPosEntry + (gTrailBest - W * InpTrailRMult) * gPosDir, _Digits)
                                      : NormalizeDouble(gPosEntry + (gTrailBest - W * InpTrailRMult) * gPosDir, _Digits);
         if((gPosDir > 0 && newSL > curSL) || (gPosDir < 0 && (curSL == 0.0 || newSL < curSL)))
            ExecOK(trade.PositionModify(gPosTicket, newSL, PositionGetDouble(POSITION_TP)), "TRAIL");
        }
      return;                         // position is open — no entries
     }
   else if(gPosTicket != 0)
     {
      // position fully closed (SL/TP/day-stop) — release state
      gPosTicket = 0; gPosDir = 0; gPosEntry = 0.0;
     }

   // --- entry
   if(gBlocked || !SpreadOK()) return;
   if(nowMin >= endMin - 5) return;    // no fresh entries in the last 5 min
   if(InpMaxHawkesI > 0 && gHawkesI >= InpMaxHawkesI) return;   // post-storm regime: skip

   int dir = 0;
   double entry = 0.0, sl = 0.0, stopDist = 0.0;

   if(gFirstDir == 0)
     {
      if(bid > gRangeHi)      { dir = 1;  entry = ask; sl = gRangeLo; }
      else if(ask < gRangeLo) { dir = -1; entry = bid; sl = gRangeHi; }
      stopDist = (dir > 0) ? (entry - sl) : (sl - entry);
     }
   else if(gReLeft > 0)
     {
      // re-entry in the first-trade direction, on new day-extreme break
      if(gFirstDir > 0 && bid > dHiPrev)
        { dir = 1; entry = ask; stopDist = (gRangeHi - gRangeLo) * InpReStopRMult; sl = entry - stopDist; }
      else if(gFirstDir < 0 && ask < dLoPrev)
        { dir = -1; entry = bid; stopDist = (gRangeHi - gRangeLo) * InpReStopRMult; sl = entry + stopDist; }
     }
   if(dir == 0) return;
   double minStops = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                             (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;
   stopDist = MathMax(stopDist, MathMax((ask - bid) * 2.0, minStops + (ask - bid) + 5.0 * _Point));
   sl = (dir > 0) ? NormalizeDouble(entry - stopDist, _Digits)
                  : NormalizeDouble(entry + stopDist, _Digits);

   double lot = ComputeLot(stopDist);
   if(lot <= 0.0) { gBlocked = true; return; }

   double tp = 0.0;
   if(InpTPRMult > 0.0)
      tp = (dir > 0) ? NormalizeDouble(entry + stopDist * InpTPRMult, _Digits)
                     : NormalizeDouble(entry - stopDist * InpTPRMult, _Digits);

   bool isFirst = (gFirstDir == 0);
   string why = StringFormat("%s%s", (dir > 0) ? "ORB_UP" : "ORB_DN", isFirst ? "" : "_RE");
   if(!ExecOK((dir > 0) ? trade.Buy(lot, _Symbol, entry, sl, tp, why)
                        : trade.Sell(lot, _Symbol, entry, sl, tp, why), "OPEN_" + why))
      return;

   if(isFirst) gFirstDir = dir;
   else        gReLeft--;
   gPosDir = dir; gPosEntry = entry; gPosSL0 = sl;
   gW = stopDist; gPartialDone = false;
   gTrailBest = 0.0;
   gPosTicket = 0;   // re-acquire next tick from the live position
  }

int OnInit()
  {
   if(InpOrbMinutes < 5 || InpRiskPercent <= 0.0 || InpSessStartMin < 0 || InpSessStartMin > 59)
     {
      Print("US500ORB INIT FAILED: invalid inputs");
      return(INIT_PARAMETERS_INCORRECT);
     }
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);
   hATR5 = iATR(_Symbol, PERIOD_M5, 14);
   if(hATR5 == INVALID_HANDLE)
      return(INIT_FAILED);
   for(int i = 0; i < 24; i++) gTodMed[i] = 0.0;

   if(InpJournal)
     {
      string tag = (InpJournalTag == "") ? "" : "_" + InpJournalTag;
      string fn  = StringFormat("US500ORB_%s_%I64d%s.csv", _Symbol, InpMagic, tag);
      if(FileIsExist(fn, FILE_COMMON))
        {
         journal = FileOpen(fn, FILE_READ | FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
         if(journal != INVALID_HANDLE) FileSeek(journal, 0, SEEK_END);
        }
      else
        {
         journal = FileOpen(fn, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
         if(journal != INVALID_HANDLE)
           {
            FileWrite(journal, "time", "pos_id", "entry", "type", "vol", "price", "profit", "comm", "comment");
            FileFlush(journal);
           }
        }
     }
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   if(journal != INVALID_HANDLE) FileClose(journal);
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
   double dProfit = HistoryDealGetDouble(trans.deal, DEAL_PROFIT);
   double dComm   = HistoryDealGetDouble(trans.deal, DEAL_COMMISSION);
   double dSwap   = HistoryDealGetDouble(trans.deal, DEAL_SWAP);

   pPnl += dProfit; pComm += dComm; pSwap += dSwap;

   if(journal != INVALID_HANDLE)
     {
      string eName = (entry == DEAL_ENTRY_IN) ? "in" : ((entry == DEAL_ENTRY_OUT) ? "out" : "inout");
      string tName = (HistoryDealGetInteger(trans.deal, DEAL_TYPE) == DEAL_TYPE_BUY) ? "buy" : "sell";
      FileWrite(journal,
                TimeToString((datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME), TIME_DATE | TIME_SECONDS),
                (string)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID), eName, tName,
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_VOLUME), 2),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_PRICE), _Digits),
                DoubleToString(dProfit, 2),
                DoubleToString(dComm, 2),
                HistoryDealGetString(trans.deal, DEAL_COMMENT));
      FileFlush(journal);
     }

   if((entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_INOUT) && !PositionOpenByMagic())
     {
      double net = pPnl + pComm + pSwap;
      ulong  pid  = (ulong)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID);
      PrintFormat("ORB position closed #%I64u: net=%.2f", pid, net);
      pPnl = 0.0; pComm = 0.0; pSwap = 0.0;
      gPosTicket = 0; gPosEntry = 0.0;
     }
  }

bool PositionOpenByMagic()
  {
   return(PositionSelect(_Symbol) && PositionGetInteger(POSITION_MAGIC) == InpMagic);
  }
