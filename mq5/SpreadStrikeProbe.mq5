//+------------------------------------------------------------------+
//|                                            SpreadStrikeProbe.mq5 |
//|     Measures real-tick spread spikes, collapse & forward returns |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property strict

input int    InpStartHour       = 8;
input int    InpEndHour         = 20;
input int    InpBaseWindowTicks = 200;
input int    InpMinJumpPts      = 3;      // Min spread jump above baseline (points)
input int    InpSpikeWindowSec  = 15;     // Max window to build strike
input int    InpCollapseMaxSec  = 30;     // Max seconds from peak to collapse
input int    InpMinTicksInWin   = 12;     // Min ticks during strike window (activity filter)
input int    InpCooldownSec     = 30;

int      fLog = INVALID_HANDLE;
int      fDist = INVALID_HANDLE;

// Rolling spread baseline circular buffer
double   spRing[];
int      spRingPos  = 0;
int      spRingFill = 0;
double   cachedBaseSp = 1.0;
int      baseTickCnt  = 0;

// Strike state
bool     inSpike        = false;
double   spikeBaseSp    = 0.0;
double   spikePeakSp    = 0.0;
datetime spikeStartT    = 0;
datetime spikePeakT     = 0;
double   spikeStartBid  = 0.0;
double   spikeStartAsk  = 0.0;
double   spikePeakBid   = 0.0;
double   spikePeakAsk   = 0.0;
int      spikeTicks     = 0;
datetime lastEventTime  = 0;

// Pending forward-return trackers
struct FwdObs
  {
   bool     active;
   datetime t0;
   double   mid0;
   double   basePts;
   double   peakPts;
   double   nowPts;
   int      durSec;
   int      ticksWin;
   int      strikeDir;
   double   dBidPts;
   double   dAskPts;
   double   fwd30;
   double   fwd60;
   double   fwd180;
   double   fwd300;
   bool     got30;
   bool     got60;
   bool     got180;
   bool     got300;
  };
FwdObs pending[32];

// Histogram counters (session hours)
long histTotal = 0;
long histBuckets[12]; // 0,1,2,3,4,5,6,7,8,9,10,>10

//+------------------------------------------------------------------+
int OnInit()
  {
   ArrayResize(spRing, InpBaseWindowTicks);
   ArrayInitialize(spRing, 0.0);
   ArrayInitialize(histBuckets, 0);
   for(int i = 0; i < 32; i++) pending[i].active = false;

   fLog = FileOpen("SpreadStrikes_EURUSD.csv", FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fLog != INVALID_HANDLE)
     {
      FileWrite(fLog, "time", "hour", "base_pts", "peak_pts", "collapse_pts",
                "dur_sec", "ticks_win", "strike_dir", "dBid_pts", "dAsk_pts",
                "fwd30_pts", "fwd60_pts", "fwd180_pts", "fwd300_pts");
      FileFlush(fLog);
     }
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(fLog != INVALID_HANDLE)
     {
      FileFlush(fLog);
      FileClose(fLog);
      fLog = INVALID_HANDLE;
     }
   fDist = FileOpen("SpreadDist_EURUSD.csv", FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fDist != INVALID_HANDLE)
     {
      FileWrite(fDist, "spread_pts_bucket", "ticks", "pct");
      for(int b = 0; b < 12; b++)
        {
         string lbl = (b < 11) ? IntegerToString(b) : ">10";
         double pct = (histTotal > 0) ? (100.0 * histBuckets[b] / histTotal) : 0.0;
         FileWrite(fDist, lbl, IntegerToString(histBuckets[b]), DoubleToString(pct, 4));
        }
      FileClose(fDist);
     }
  }

//+------------------------------------------------------------------+
double GetSpreadMedian()
  {
   if(spRingFill < 20) return(1.0);
   double tmp[];
   ArrayResize(tmp, spRingFill);
   for(int i = 0; i < spRingFill; i++) tmp[i] = spRing[i];
   ArraySort(tmp);
   return(tmp[spRingFill / 2]);
  }

//+------------------------------------------------------------------+
void UpdatePending(datetime now, double mid)
  {
   for(int i = 0; i < 32; i++)
     {
      if(!pending[i].active) continue;
      long dt = (long)(now - pending[i].t0);
      double diffPts = (mid - pending[i].mid0) / _Point;
      if(!pending[i].got30  && dt >= 30)  { pending[i].fwd30  = diffPts; pending[i].got30  = true; }
      if(!pending[i].got60  && dt >= 60)  { pending[i].fwd60  = diffPts; pending[i].got60  = true; }
      if(!pending[i].got180 && dt >= 180) { pending[i].fwd180 = diffPts; pending[i].got180 = true; }
      if(!pending[i].got300 && dt >= 300)
        {
         pending[i].fwd300 = diffPts;
         pending[i].got300 = true;
         if(fLog != INVALID_HANDLE)
           {
            MqlDateTime mt;
            TimeToStruct(pending[i].t0, mt);
            FileWrite(fLog,
                      TimeToString(pending[i].t0, TIME_DATE | TIME_SECONDS),
                      IntegerToString(mt.hour),
                      DoubleToString(pending[i].basePts, 1),
                      DoubleToString(pending[i].peakPts, 1),
                      DoubleToString(pending[i].nowPts, 1),
                      IntegerToString(pending[i].durSec),
                      IntegerToString(pending[i].ticksWin),
                      IntegerToString(pending[i].strikeDir),
                      DoubleToString(pending[i].dBidPts, 1),
                      DoubleToString(pending[i].dAskPts, 1),
                      DoubleToString(pending[i].fwd30, 1),
                      DoubleToString(pending[i].fwd60, 1),
                      DoubleToString(pending[i].fwd180, 1),
                      DoubleToString(pending[i].fwd300, 1));
           }
         pending[i].active = false;
        }
     }
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   datetime now = TimeCurrent();
   MqlDateTime mt;
   TimeToStruct(now, mt);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   if(_Point <= 0.0 || bid <= 0.0 || ask <= 0.0) return;

   double mid = (bid + ask) * 0.5;
   double spPts = MathRound((ask - bid) / _Point);

   UpdatePending(now, mid);

   if(mt.hour < InpStartHour || mt.hour >= InpEndHour)
      return;

   // Histogram
   int b = (int)MathMax(0, MathMin(11, spPts));
   histBuckets[b]++;
   histTotal++;

   double baseSp = cachedBaseSp;

   // Update rolling baseline only when not inside a spike
   if(!inSpike)
     {
      spRing[spRingPos] = spPts;
      spRingPos = (spRingPos + 1) % InpBaseWindowTicks;
      if(spRingFill < InpBaseWindowTicks) spRingFill++;
      baseTickCnt++;
      if(baseTickCnt >= 20)
        {
         cachedBaseSp = GetSpreadMedian();
         baseTickCnt = 0;
         baseSp = cachedBaseSp;
        }
     }

   if(spRingFill < 50) return;

   if(!inSpike)
     {
      if(spPts >= baseSp + InpMinJumpPts && (now - lastEventTime) >= InpCooldownSec)
        {
         inSpike       = true;
         spikeBaseSp   = baseSp;
         spikePeakSp   = spPts;
         spikeStartT   = now;
         spikePeakT    = now;
         spikeStartBid = bid;
         spikeStartAsk = ask;
         spikePeakBid  = bid;
         spikePeakAsk  = ask;
         spikeTicks    = 1;
        }
      return;
     }

   // Inside active spread spike
   spikeTicks++;
   if(spPts >= spikePeakSp && (now - spikeStartT) <= InpSpikeWindowSec)
     {
      spikePeakSp  = spPts;
      spikePeakT   = now;
      spikePeakBid = bid;
      spikePeakAsk = ask;
     }

   // Timeout if spread doesn't collapse quickly
   if((now - spikePeakT) > InpCollapseMaxSec)
     {
      inSpike = false;
      return;
     }

   // Check collapse back to baseline
   if(spPts <= spikeBaseSp + 1.0)
     {
      inSpike = false;
      if(spikeTicks >= InpMinTicksInWin)
        {
         double dBid = (bid - spikeStartBid) / _Point;
         double dAsk = (ask - spikeStartAsk) / _Point;
         int dir = 0;
         if(MathAbs(dBid) > MathAbs(dAsk) && dBid < 0.0) dir = -1;
         else if(MathAbs(dAsk) > MathAbs(dBid) && dAsk > 0.0) dir = 1;
         else if(dBid + dAsk > 0.0) dir = 1;
         else if(dBid + dAsk < 0.0) dir = -1;

         lastEventTime = now;
         for(int i = 0; i < 32; i++)
           {
            if(!pending[i].active)
              {
               pending[i].active    = true;
               pending[i].t0        = now;
               pending[i].mid0      = mid;
               pending[i].basePts   = spikeBaseSp;
               pending[i].peakPts   = spikePeakSp;
               pending[i].nowPts    = spPts;
               pending[i].durSec    = (int)(now - spikeStartT);
               pending[i].ticksWin  = spikeTicks;
               pending[i].strikeDir = dir;
               pending[i].dBidPts   = dBid;
               pending[i].dAskPts   = dAsk;
               pending[i].got30     = false;
               pending[i].got60     = false;
               pending[i].got180    = false;
               pending[i].got300    = false;
               break;
              }
           }
        }
     }
  }
//+------------------------------------------------------------------+
