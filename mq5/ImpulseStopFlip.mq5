//+------------------------------------------------------------------+
//|                                              ImpulseStopFlip.mq5 |
//|   Trailing Stop-Order Reverse Scalper (Video mechanic + Guards)  |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Stop-and-reverse trailing stop-order scalper with impulse & whipsaw guards"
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
input ENUM_TIMEFRAMES InpTimeframe          = PERIOD_M1;
input int             InpATRPeriod          = 14;
input int             InpBreakoutBars       = 10;     // M1 breakout lookback
input int             InpVolLookback        = 40;     // Bars for log-normal tick vol z-score
input double          InpMinImpulseATR      = 1.10;   // Min M1 bar range / ATR to trigger impulse
input double          InpMinImpulseVolZ     = 0.50;   // Min log-normal zVol to trigger (-99 off)
input double          InpMaxSqueezeRatio    = 0.0;    // >0 requires prior 5-bar ATR / ATR20 <= ratio

input group           "=== Trailing Stop-Order ==="
input double          InpTrailATR           = 1.20;   // Initial trail distance in M1 ATR
input double          InpBreakEvenATR       = 0.0;    // >0 moves stop to BE(+0.05*ATR) after +N*ATR
input double          InpTightTrailATR      = 0.65;   // Accelerated trail after +AccelProfitATR
input double          InpAccelProfitATR     = 1.50;   // Profit in M1 ATR to tighten trail
input double          InpSuperTightATR      = 0.0;    // >0 Stage-3 trail after +BigProfitATR
input double          InpBigProfitATR       = 2.80;   // Profit in ATR to enter Stage-3 super-tight trail
input double          InpPartialTP_ATR      = 0.0;    // >0 closes PartialPct at +N*ATR once per position
input double          InpPartialPct         = 50.0;   // % of volume to close on PartialTP
input bool            InpUseSwingStop       = false;  // Anchor initial stop at N-bar swing low/high + 0.25*ATR
input int             InpSwingBars          = 3;      // Bars for structural swing stop
input double          InpFixedTrailPrice    = 0.0;    // >0 overrides ATR initial trail with fixed price dist
input double          InpFixedTightPrice    = 0.0;    // >0 overrides ATR tight trail with fixed price dist
input double          InpMinStopPrice       = 0.0;    // Minimum initial stop floor in price units
input double          InpMaxEntryATR        = 0.0;    // >0 skips entries when ATR exceeds this price level
input double          InpEntryImpulseMin    = 0.0;    // >0 requires last closed bar range / ATR >= value
input double          InpEntryImpulseMax    = 0.0;    // >0 skips entries when bar range / ATR exceeds value
input double          InpMinTrailSpreadMult = 2.50;   // Min trail >= spread * mult
input double          InpTrailStepATR       = 0.15;   // Min price advance to modify stop order
input int             InpMaxFlipsInBurst    = 2;      // Smart mode: max flips per burst
input int             InpMaxWhipsawLosses   = 2;      // Stop flipping after N consec losses -> cooldown
input int             InpCooldownMinutes    = 10;     // Cooldown after whipsaw or burst end

input group           "=== Risk & Session ==="
input double          InpRiskPercent        = 0.80;   // Risk per trade (% balance on Initial Trail)
input double          InpFixedLot           = 0.0;    // >0 overrides dynamic lot
input bool            InpUseSession         = true;
input int             InpSessionStartHour   = 15;     // Server hour start (NY / active window)
input int             InpSessionEndHour     = 19;     // Server hour end
input bool            InpCloseOutOfSession  = true;   // Flatten positions outside session
input double          InpMaxSpreadATR       = 0.30;   // Max spread / M1 ATR
input double          InpMaxDailyLossPct    = 3.0;    // Daily equity stop (%) - hard, 0 disables
input int             InpMaxConsecLossDay   = 1;      // Stop new entries after N losing trades in a day (0 disables)
input int             InpMaxTradesDay       = 0;      // Max entries per day (0 disables)
input double          InpDDCutStartPct      = 0.0;    // >0: cut risk while equity is this far below peak (%)
input double          InpDDCutFactor        = 0.5;    // risk multiplier while in that drawdown

input group           "=== Execution ==="
input long            InpMagic              = 20261217;
input int             InpSlippagePoints     = 15;
input bool            InpShowPanel          = false;
input bool            InpJournal            = true;
input string          InpJournalTag         = "";

CTrade   trade;
int      hATR        = INVALID_HANDLE;
int      journal     = INVALID_HANDLE;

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
double   gLastATR         = 0.0;
double   gBestTrailAnchor = 0.0; // Highest bid for Buy, lowest ask for Sell
double   gStructStopPrice = 0.0; // Initial structural swing stop (when InpUseSwingStop)
ulong    gLastPosTicket   = 0;
int      gLastPosDir      = 0;
double   gLastPosEntry    = 0.0;
bool     gPartialTaken    = false;
string   gStatusReason    = "INIT";
double   gLastBarRange    = 0.0;
double   gLastZVol        = 0.0;
double   fATR = 0.0, fZVol = 0.0, fSpread = 0.0, fSpreadATR = 0.0;
double   fImpRange = 0.0, fDayRangeATR = 0.0, fDayEff = 0.0;
int      fHour = 0, fDow = 0;
double   fVol = 0.0;

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);

   hATR = iATR(_Symbol, InpTimeframe, InpATRPeriod);
   if(hATR == INVALID_HANDLE)
      return(INIT_FAILED);

   if(InpJournal)
     {
      string tag = (InpJournalTag == "") ? "" : "_" + InpJournalTag;
      string fn  = StringFormat("ImpulseStopFlip_%s_%I64d%s.csv", _Symbol, InpMagic, tag);
      journal = FileOpen(fn, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
      if(journal != INVALID_HANDLE)
        {
         FileWrite(journal, "time", "pos_id", "entry", "type", "vol", "price", "profit", "comm", "comment",
                   "atr", "zvol", "spread", "spread_atr", "imp_range", "day_range_atr", "day_eff", "hour", "dow");
         FileFlush(journal);
        }
     }
   RebuildDayState();
   PrintFormat("ImpulseStopFlip INIT: sym=%s tf=%s bal=%.2f mqlTrade=%d termTrade=%d sess=%d..%d maxATR=%.2f minImpATR=%.2f minZ=%.2f maxSpATR=%.2f",
               _Symbol, EnumToString(InpTimeframe), AccountInfoDouble(ACCOUNT_BALANCE),
               (int)MQLInfoInteger(MQL_TRADE_ALLOWED), (int)TerminalInfoInteger(TERMINAL_TRADE_ALLOWED),
               InpSessionStartHour, InpSessionEndHour, InpMaxEntryATR, InpMinImpulseATR, InpMinImpulseVolZ, InpMaxSpreadATR);
   AuditTodaySession();
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void AuditTodaySession()
  {
   MqlRates r[];
   ArraySetAsSeries(r, true);
   int got = CopyRates(_Symbol, InpTimeframe, 1, 140, r);
   double atrBuf[];
   ArraySetAsSeries(atrBuf, true);
   int agot = CopyBuffer(hATR, 0, 1, 140, atrBuf);
   if(got < InpVolLookback + 2 || agot < got)
     {
      PrintFormat("AuditTodaySession: waiting history (rates=%d atr=%d)", got, agot);
      return;
     }
   MqlDateTime nowSt;
   TimeToStruct(TimeCurrent(), nowSt);
   int inSessCnt = 0, passAtrMax = 0, passRange = 0, passZ = 0, passBrk = 0;
   double maxRngRatio = 0.0, maxZ = -99.0, maxAtr = 0.0;
   for(int idx = 0; idx < got - InpVolLookback - 2; idx++)
     {
      MqlDateTime bt;
      TimeToStruct(r[idx].time, bt);
      if(bt.year != nowSt.year || bt.mon != nowSt.mon || bt.day != nowSt.day) continue;
      if(InpUseSession && (bt.hour < InpSessionStartHour || bt.hour >= InpSessionEndHour)) continue;
      inSessCnt++;
      double atr = atrBuf[idx];
      if(atr <= 0.0) continue;
      if(atr > maxAtr) maxAtr = atr;
      double rng = r[idx].high - r[idx].low;
      double rr = rng / atr;
      if(rr > maxRngRatio) maxRngRatio = rr;
      double sum = 0.0, var = 0.0;
      for(int k = 1; k <= InpVolLookback; k++) sum += MathLog((double)MathMax(1, (long)r[idx + k].tick_volume));
      double mu = sum / InpVolLookback;
      for(int k = 1; k <= InpVolLookback; k++) { double d = MathLog((double)MathMax(1, (long)r[idx + k].tick_volume)) - mu; var += d * d; }
      double z = (MathLog((double)MathMax(1, (long)r[idx].tick_volume)) - mu) / MathSqrt(MathMax(1e-9, var / InpVolLookback));
      if(z > maxZ) maxZ = z;
      double hi = r[idx + 1].high, lo = r[idx + 1].low;
      for(int k = 2; k <= InpBreakoutBars && (idx + k) < got; k++) { if(r[idx + k].high > hi) hi = r[idx + k].high; if(r[idx + k].low < lo) lo = r[idx + k].low; }
      double body = r[idx].close - r[idx].open;
      bool brk = (r[idx].close > hi && body > rng * 0.45) || (r[idx].close < lo && -body > rng * 0.45);
      if(InpMaxEntryATR <= 0.0 || atr <= InpMaxEntryATR) passAtrMax++;
      if(rr >= InpMinImpulseATR) passRange++;
      if(z >= InpMinImpulseVolZ) passZ++;
      if(brk) passBrk++;
      if(rr >= 0.9 || brk)
         PrintFormat("  AUDIT %s rng=%.2f atr=%.2f r/atr=%.2f zVol=%.2f brk=%d",
                     TimeToString(r[idx].time, TIME_MINUTES), rng, atr, rr, z, brk ? 1 : 0);
     }
   PrintFormat("AUDIT SUMMARY today sessBars=%d atrOK=%d rngOK=%d zOK=%d brkOK=%d maxATR=%.2f maxRng/ATR=%.2f maxZ=%.2f",
               inSessCnt, passAtrMax, passRange, passZ, passBrk, maxAtr, maxRngRatio, maxZ);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hATR != INVALID_HANDLE) IndicatorRelease(hATR);
   if(journal != INVALID_HANDLE) { FileClose(journal); journal = INVALID_HANDLE; }
   Comment("");
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   bool showPanel = (InpShowPanel && (!MQLInfoInteger(MQL_TESTER) || MQLInfoInteger(MQL_VISUAL_MODE)));
   if(!MQLInfoInteger(MQL_TRADE_ALLOWED) && !MQLInfoInteger(MQL_TESTER)) { gStatusReason = "EA_TRADE_DISABLED"; if(showPanel) UpdatePanel(); return; }
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) && !MQLInfoInteger(MQL_TESTER)) { gStatusReason = "TERM_ALGO_OFF"; if(showPanel) UpdatePanel(); return; }

   RebuildDayState();

   // Refresh ATR periodically
   double atrBuf[];
   ArraySetAsSeries(atrBuf, true);
   if(CopyBuffer(hATR, 0, 0, 2, atrBuf) >= 2 && atrBuf[1] > 0.0)
      gLastATR = atrBuf[1];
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

   datetime barTime = iTime(_Symbol, InpTimeframe, 0);
   if(barTime == lastBarTime)
     {
      if(showPanel)
         UpdatePanel();
      return;
     }
   if(lastBarTime == 0) { lastBarTime = barTime; gStatusReason = "WAIT_FIRST_CLOSE"; if(showPanel) UpdatePanel(); return; }
   lastBarTime = barTime;

   if(!InSession()) { gStatusReason = "OUT_OF_SESSION"; if(showPanel) UpdatePanel(); return; }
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
      PrintFormat("SKIP %s: wide spread (sp/atr > %.2f, atr=%.2f)", TimeToString(TimeCurrent(), TIME_MINUTES), InpMaxSpreadATR, gLastATR);
      if(showPanel) UpdatePanel();
      return;
     }
   if(InpMaxEntryATR > 0.0 && gLastATR > InpMaxEntryATR)
     {
      gStatusReason = "ATR_GT_MAX";
      PrintFormat("SKIP %s: atr=%.2f > maxATR=%.2f", TimeToString(TimeCurrent(), TIME_MINUTES), gLastATR, InpMaxEntryATR);
      if(showPanel) UpdatePanel();
      return;
     }

   int sig = DetectImpulseSignal();
   if(sig != 0)
     {
      CancelMyPendingOrders();
      flipsInBurst = 0;
      gStatusReason = (sig > 0) ? "SIGNAL_BUY" : "SIGNAL_SELL";
      OpenInitial(sig);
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

      for(int i = 0; i < posCnt; i++)
        {
         if(i != newestIdx)
            trade.PositionClose(tickets[i], InpSlippagePoints);
        }

      flipsInBurst++;
      gLastPosTicket   = tickets[newestIdx];
      gLastPosDir      = dirs[newestIdx];
      gLastPosEntry    = entries[newestIdx];
      gBestTrailAnchor = gLastPosEntry;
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

   // Partial Take Profit once when trade reaches +InpPartialTP_ATR
   if(InpPartialTP_ATR > 0.0 && !gPartialTaken && curMove >= gLastATR * InpPartialTP_ATR)
     {
      double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
      double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
      if(stepLot <= 0.0) stepLot = 0.01;
      double closeVol = MathFloor((vol * (InpPartialPct / 100.0)) / stepLot) * stepLot;
      double remVol   = NormalizeDouble(vol - closeVol, 2);
      if(closeVol >= minLot && remVol >= minLot)
        {
         if(trade.PositionClosePartial(tk, closeVol, InpSlippagePoints))
           {
            gPartialTaken = true;
            vol = remVol;
           }
        }
      else
         gPartialTaken = true;
     }

   bool accelerated = (openMove >= gLastATR * InpAccelProfitATR);
   bool superTight  = (InpSuperTightATR > 0.0 && openMove >= gLastATR * InpBigProfitATR);

   double baseTrail = (InpFixedTrailPrice > 0.0) ? InpFixedTrailPrice : (gLastATR * InpTrailATR);
   if(InpMinStopPrice > 0.0) baseTrail = MathMax(baseTrail, InpMinStopPrice);
   double tightTrail = (InpFixedTightPrice > 0.0) ? InpFixedTightPrice : (gLastATR * InpTightTrailATR);

   double rawTrail = superTight ? (gLastATR * InpSuperTightATR) : (accelerated ? tightTrail : baseTrail);
   double spreadFloor = spread * (superTight ? 1.5 : (accelerated ? MathMax(1.8, InpMinTrailSpreadMult * 0.7) : InpMinTrailSpreadMult));
   double trailDist = MathMax(rawTrail, MathMax(spreadFloor, minStops + spread + 5.0 * _Point));

   double desiredStop = (dir > 0) ? NormalizeDouble(gBestTrailAnchor - trailDist, _Digits)
                                  : NormalizeDouble(gBestTrailAnchor + trailDist, _Digits);

   // Breakeven lock once openMove reaches +InpBreakEvenATR
   if(InpBreakEvenATR > 0.0 && openMove >= gLastATR * InpBreakEvenATR)
     {
      double bePad = MathMax(spread + 5.0 * _Point, gLastATR * 0.05);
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

   // Decide whether next exit should FLIP (pending reverse stop order) or just CLOSE (position SL)
   bool allowFlip = (InpMode == FLIP_ALWAYS) ||
                    (InpMode == FLIP_IMPULSE_SMART && flipsInBurst < InpMaxFlipsInBurst && consecLosses < InpMaxWhipsawLosses);

   if(!allowFlip)
     {
      // Cancel any stray pending order and trail position SL cleanly
      CancelMyPendingOrders();
      if(PositionSelectByTicket(tk))
        {
         double curSL = PositionGetDouble(POSITION_SL);
         bool better = (dir > 0 && (curSL == 0.0 || desiredStop > curSL + gLastATR * InpTrailStepATR) && desiredStop < bid - minStops) ||
                       (dir < 0 && (curSL == 0.0 || desiredStop < curSL - gLastATR * InpTrailStepATR) && desiredStop > ask + minStops);
         if(better)
            trade.PositionModify(tk, desiredStop, 0.0);
        }
      return;
     }

   // Ensure position SL is cleared (flip happens via pending reverse STOP order!) or kept wide safety SL
   double safetySL = (dir > 0) ? NormalizeDouble(desiredStop - trailDist * 1.5, _Digits)
                               : NormalizeDouble(desiredStop + trailDist * 1.5, _Digits);
   if(PositionSelectByTicket(tk))
     {
      double curSL = PositionGetDouble(POSITION_SL);
      if(curSL == 0.0 || (dir > 0 && safetySL > curSL + gLastATR * 0.5) || (dir < 0 && safetySL < curSL - gLastATR * 0.5))
         trade.PositionModify(tk, safetySL, 0.0);
     }

   // Manage pending reverse STOP order
   ulong  pendTk  = 0;
   double pendPx  = 0.0;
   int    pendDir = 0;
   FindMyPendingOrder(pendTk, pendDir, pendPx);

   int wantPendDir = -dir;
   if(pendTk != 0 && pendDir != wantPendDir)
     {
      trade.OrderDelete(pendTk);
      pendTk = 0;
     }

   double step = MathMax(_Point * 5.0, gLastATR * InpTrailStepATR);
   if(pendTk == 0)
     {
      double lot = ComputeLot(trailDist);
      if(wantPendDir < 0 && desiredStop < bid - minStops)
         trade.SellStop(lot, desiredStop, _Symbol, 0.0, 0.0, ORDER_TIME_GTC, 0, "ISF_FLIP");
      else if(wantPendDir > 0 && desiredStop > ask + minStops)
         trade.BuyStop(lot, desiredStop, _Symbol, 0.0, 0.0, ORDER_TIME_GTC, 0, "ISF_FLIP");
     }
   else
     {
      bool moveOrder = (wantPendDir < 0 && desiredStop > pendPx + step && desiredStop < bid - minStops) ||
                       (wantPendDir > 0 && desiredStop < pendPx - step && desiredStop > ask + minStops);
      if(moveOrder)
         trade.OrderModify(pendTk, desiredStop, 0.0, 0.0, ORDER_TIME_GTC, 0);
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
void OpenInitial(int dir)
  {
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
   double baseTrail = (InpFixedTrailPrice > 0.0) ? InpFixedTrailPrice : (gLastATR * InpTrailATR);
   if(InpMinStopPrice > 0.0) baseTrail = MathMax(baseTrail, InpMinStopPrice);
   double trailDist = MathMax(baseTrail, MathMax(spread * InpMinTrailSpreadMult, minStops + spread + 5.0 * _Point));
   double px = (dir > 0) ? ask : bid;
   if(InpUseSwingStop)
     {
      double sw = ComputeSwingStop(dir, px);
      if(sw > 0.0)
         trailDist = MathMax(trailDist, MathAbs(px - sw));
     }
   double lot = ComputeLot(trailDist);
   if(lot <= 0.0) return;

   bool ok = (dir > 0)
             ? trade.Buy(lot, _Symbol, px, 0.0, 0.0, "ISF_INIT")
             : trade.Sell(lot, _Symbol, px, 0.0, 0.0, "ISF_INIT");
   if(ok)
     {
      gLastPosTicket   = 0; // picked up on next check
      gBestTrailAnchor = px;
      dayEntries++;
     }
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
      return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(l, 2))));
     }

   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickVal <= 0.0 || stopDistPrice <= 0.0)
      return(minLot);

   double riskMoney = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0) * RiskMultiplier();
   double moneyPerLot = (stopDistPrice / tickSize) * tickVal;
   if(moneyPerLot <= 0.0) return(minLot);

   double raw = MathFloor((riskMoney / moneyPerLot) / stepLot) * stepLot;
   return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(raw, 2))));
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
         trade.OrderDelete(otk);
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
bool InSession()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   if(t.day_of_week == SATURDAY || t.day_of_week == SUNDAY) return(false);
   if(!InpUseSession) return(true);
   if(InpSessionStartHour <= InpSessionEndHour)
      return(t.hour >= InpSessionStartHour && t.hour < InpSessionEndHour);
   return(t.hour >= InpSessionStartHour || t.hour < InpSessionEndHour);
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
      if(dd >= InpMaxDailyLossPct) dayBlocked = true;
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
   TimeToStruct(TimeCurrent(), t);
   fHour = t.hour;
   fDow  = t.day_of_week;
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   fSpread = (ask - bid) / _Point;
   fATR    = gLastATR;
   fZVol   = gLastZVol;
   fSpreadATR = (fATR > 0.0) ? (ask - bid) / fATR : 0.0;

   MqlRates r[];
   ArraySetAsSeries(r, true);
   if(CopyRates(_Symbol, InpTimeframe, 1, 5, r) >= 2 && fATR > 0.0)
      fImpRange = (r[0].high - r[0].low) / fATR;
   else
      fImpRange = 0.0;

   datetime dayStart = TimeCurrent() - (t.hour * 3600 + t.min * 60 + t.sec);
   double hi = iHigh(_Symbol, InpTimeframe, iBarShift(_Symbol, InpTimeframe, dayStart, false));
   double lo = iLow(_Symbol, InpTimeframe, iBarShift(_Symbol, InpTimeframe, dayStart, false));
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
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD) return;
   if(!HistoryDealSelect(trans.deal)) return;
   if(HistoryDealGetString(trans.deal, DEAL_SYMBOL) != _Symbol) return;
   if(HistoryDealGetInteger(trans.deal, DEAL_MAGIC) != InpMagic) return;

   int entry = (int)HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
   if(entry == DEAL_ENTRY_IN)
     {
      fVol = HistoryDealGetDouble(trans.deal, DEAL_VOLUME);
      CaptureEntryFeatures();
     }
   if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_INOUT)
     {
      double net = HistoryDealGetDouble(trans.deal, DEAL_PROFIT) +
                   HistoryDealGetDouble(trans.deal, DEAL_COMMISSION) +
                   HistoryDealGetDouble(trans.deal, DEAL_SWAP);
      if(net < 0.0)
        {
         consecLosses++;
         dayLossStreak++;
         if(consecLosses >= InpMaxWhipsawLosses && InpMode != FLIP_ALWAYS)
            cooldownUntil = TimeCurrent() + InpCooldownMinutes * 60;
        }
      else if(net > 0.0)
        {
         consecLosses = 0;
         dayLossStreak = 0;
        }
     }

   if(journal != INVALID_HANDLE)
     {
      string eName = (entry == DEAL_ENTRY_IN) ? "in" : ((entry == DEAL_ENTRY_OUT) ? "out" : "inout");
      string tName = (HistoryDealGetInteger(trans.deal, DEAL_TYPE) == DEAL_TYPE_BUY) ? "buy" : "sell";
      FileWrite(journal,
                TimeToString((datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME), TIME_DATE | TIME_SECONDS),
                (string)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID),
                eName, tName,
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_VOLUME), 2),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_PRICE), _Digits),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_PROFIT), 2),
                DoubleToString(HistoryDealGetDouble(trans.deal, DEAL_COMMISSION), 2),
                HistoryDealGetString(trans.deal, DEAL_COMMENT),
                DoubleToString(fATR, _Digits),
                DoubleToString(fZVol, 2),
                DoubleToString(fSpread, 0),
                DoubleToString(fSpreadATR, 4),
                DoubleToString(fImpRange, 2),
                DoubleToString(fDayRangeATR, 2),
                DoubleToString(fDayEff, 3),
                (string)fHour,
                (string)fDow);
      FileFlush(journal);
     }
  }

//+------------------------------------------------------------------+
void UpdatePanel()
  {
   double sp = SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID);
   Comment(StringFormat("ImpulseStopFlip [%s] status=%s | sess=%d..%d UTC | ATR=%.2f (max=%.1f) | sp=%.2f | zV=%.2f | loss=%d/%d",
                        EnumToString(InpMode), gStatusReason,
                        InpSessionStartHour, InpSessionEndHour,
                        gLastATR, InpMaxEntryATR, sp, gLastZVol, consecLosses, flipsInBurst));
  }
//+------------------------------------------------------------------+
