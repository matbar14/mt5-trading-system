//+------------------------------------------------------------------+
//|                                              MicroProfileFVG.mq5 |
//|     MTF Volume Profile + LogNormal Sigma + FVG + Lock-Link Grid  |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Scalper: MTF Volume Profile (M15/M1 & H1/M5) + LogNormal + FVG + Lock-Link Grid"
#property strict

#include <Trade\Trade.mqh>

//--- Enums
enum ENUM_PROFILE_PRESET
  {
   PRESET_M1_M15 = 0, // M1 exec + M15 micro-profile + H1 macro + M5 FVG
   PRESET_M5_H1  = 1, // M5 exec + H1 micro-profile + H4 macro + M15 FVG
   PRESET_CUSTOM = 2  // Custom TF & windows
  };

enum ENUM_FVG_MODE
  {
   FVG_NONE       = 0, // Baseline: Profile + LogNormal only (no FVG)
   FVG_MAGNET     = 1, // Bounce toward nearest unfilled opposing FVG
   FVG_CONFLUENCE = 2, // Entry only where profile node overlaps unfilled FVG
   FVG_CONFIRM    = 3  // Wait for new/inverted FVG in bounce direction after profile tag
  };

enum ENUM_KNIFE_MODE
  {
   KNIFE_HARD_STOP          = 0, // Hard SL outside zone (benchmark)
   KNIFE_LOCK_OVERWEIGHT    = 1, // Hedge-lock >1x in impulse dir, close full basket in net profit
   KNIFE_LOCK_PARTIAL_OFFSET= 2  // Hedge-lock 1x, profit closes worst grid leg
  };

//--- Inputs: Mode & Timeframes
input group               "=== Mode & Timeframes ==="
input ENUM_PROFILE_PRESET InpPreset             = PRESET_M5_H1;
input ENUM_FVG_MODE       InpFvgMode            = FVG_CONFLUENCE;
input ENUM_KNIFE_MODE     InpKnifeMode          = KNIFE_HARD_STOP;
input ENUM_TIMEFRAMES     InpCustomExecTF       = PERIOD_M1;
input ENUM_TIMEFRAMES     InpCustomFvgTF        = PERIOD_M5;
input int                 InpCustomMicroMin     = 15;
input int                 InpCustomMacroMin     = 60;

//--- Inputs: Volume Profile & LogNormal
input group               "=== Volume Profile & LogNormal ==="
input bool                InpUseTickProfile     = true;    // Use real ticks when available (fallback M1)
input int                 InpMicroBinPoints     = 5;       // Micro profile bin size (points)
input int                 InpMacroBinPoints     = 10;      // Macro profile bin size (points)
input double              InpValueAreaPct       = 70.0;    // Value Area %
input double              InpEntrySigma         = 1.6;     // Min |zPrice| to start grid
input double              InpGridStepSigma      = 0.55;    // Additional |zPrice| step per grid leg
input double              InpKnifeSigma         = 2.9;     // |zPrice| trigger for knife protection
input int                 InpVolLookbackBars    = 60;      // Bars for log-normal tick volume stats
input double              InpMinEntryVolZ       = 0.0;     // Min zVol on entry (-99 disables)
input double              InpKnifeVolZ          = 1.2;     // Min zVol to confirm knife breakout
input double              InpNodeProxATR        = 0.60;    // Max distance to profile node in ATR
input bool                InpRequireMacroAlign  = false;   // Require macro H1/H4 edge alignment too
input double              InpMinH1ER            = 0.25;    // Min H1 Efficiency Ratio (0 disables; 0.25 filters chop)

//--- Inputs: Fair Value Gap (FVG)
input group               "=== Fair Value Gap ==="
input int                 InpFvgScanBars        = 120;     // Bars to scan for unfilled FVGs
input double              InpFvgMinATR          = 0.15;    // Min FVG gap size in ATR(14)
input double              InpFvgFillPct         = 85.0;    // % fill considered mitigated
input double              InpMinMagnetATR       = 0.60;    // FVG_MAGNET: min distance to target FVG (ATR)
input double              InpFvgConfluenceATR   = 0.45;    // FVG_CONFLUENCE: tolerance around FVG zone (ATR)
input int                 InpConfirmWaitBars    = 8;       // FVG_CONFIRM: bars to wait for new FVG after tag

//--- Inputs: Risk, Grid & Lock Profit-Link
input group               "=== Grid & Lock Protection ==="
input double              InpRiskPercent        = 0.80;    // Risk budget (%) per full basket
input double              InpFixedBaseLot       = 0.0;     // >0 overrides dynamic lot
input int                 InpMaxGridLegs        = 3;       // Max grid legs in zone
input double              InpGridLotMult        = 1.15;    // Lot multiplier per leg (soft)
input double              InpMinGridStepATR     = 0.45;    // Min price distance between legs (zone ATR)
input double              InpStopBeyondZoneATR  = 1.10;    // Zone invalidation distance beyond last leg (zone ATR)
input double              InpMinTP_ATR          = 0.70;    // Minimum TP distance (zone ATR)
input double              InpLockMultiplier     = 1.35;    // Hedge-lock volume multiplier vs total grid
input double              InpLockTargetR        = 0.25;    // LOCK_OVERWEIGHT: net close target in R
input double              InpLockStopATR        = 0.90;    // Lock protective SL in zone ATR (anti-whipsaw)
input int                 InpMaxLocksPerBasket  = 1;       // Max lock activations per basket
input int                 InpMaxBasketMinutes   = 180;     // Force close basket after N minutes
input double              InpCommissionPerLot   = 6.0;     // Round-turn commission ($) per 1.00 lot (0 if in spread)

//--- Inputs: Filters & External Data
input group               "=== Session, Spread & External ==="
input bool                InpUseSession         = true;
input int                 InpSessionStartHour   = 8;       // Server hour start (London)
input int                 InpSessionEndHour     = 20;      // Server hour end (NY mid/late)
input string              InpSkipHours          = "";      // Comma-separated server hours to skip, e.g. "11,12"
input bool                InpUseFridayClose     = true;
input int                 InpFridayCloseHour    = 19;
input int                 InpMaxSpreadPoints    = 0;       // Max spread in points (0 = use InpMaxSpreadATR only)
input double              InpMaxSpreadATR       = 0.20;    // Max spread / ATR(execTF)
input int                 InpMaxTradesPerDay    = 12;      // Max baskets per day
input double              InpMaxDailyLossPct    = 3.0;     // Daily equity loss stop (%)
input bool                InpUseExternalFiles   = true;    // Read ExternalMacroEvents.csv / Bias.csv if present
input int                 InpExternalUtcOffsetH = 2;       // Broker server time minus UTC (hours)
input int                 InpNewsBlockBeforeMin = 15;      // Minutes before high-impact news
input int                 InpNewsBlockAfterMin  = 15;      // Minutes after high-impact news
input bool                InpCloseGridPreNews   = true;    // Close open grid before high-impact news
input bool                InpUseOrderflow       = false;   // Use Binance L2/CVD Orderflow filter
input string              InpOrderflowSymbol    = "BTCUSDT"; // Exchange symbol for orderflow CSV
input double              InpBlockContraDeltaZ  = 1.5;     // Tester: block entry if contra bar_delta z >= N
input double              InpBlockContraOBI     = 0.35;    // Live: block entry if contra OBI20 >= N & CVD contra

//--- Inputs: Execution
input group               "=== Execution ==="
input long                InpMagic              = 20261216;
input int                 InpSlippagePoints     = 10;
input bool                InpShowPanel          = true;
input bool                InpJournal            = true;
input string              InpJournalTag         = "";

//--- Data Structures
struct ProfileStats
  {
   bool     valid;
   double   poc;
   double   vah;
   double   val;
   double   hvnUp;
   double   hvnDn;
   double   lvnUp;
   double   lvnDn;
   double   p0;
   double   muLn;
   double   sigmaLn;
   double   zPrice;
   double   upper1;
   double   lower1;
   double   upper2;
   double   lower2;
  };

struct FvgZone
  {
   int      dir;      // +1 bullish (support / up magnet), -1 bearish (resistance / down magnet)
   double   low;
   double   high;
   datetime time;
   int      barShift;
  };

struct ExtNewsEvent
  {
   datetime timeUtc;
   string   currency;
   int      impact;   // 1=low, 2=med, 3=high
  };

struct ExtBiasRow
  {
   datetime timeUtc;
   int      bias;     // +1 bullish EURUSD / risk-on, -1 bearish, 0 neutral
   int      regime;   // 0=balance, 1=trend_up, -1=trend_dn, 2=shock
  };

struct ExtFlowHistRow
  {
   datetime timeUtc;
   double   delta;
   double   zDelta;
   double   cvd3;
  };

//--- Globals
CTrade         trade;
ENUM_TIMEFRAMES gExecTF = PERIOD_M1;
ENUM_TIMEFRAMES gFvgTF  = PERIOD_M5;
int            gMicroMin = 15;
int            gMacroMin = 60;
bool           gIsHedging = true;

int            hATR_Exec = INVALID_HANDLE;
int            hATR_Fvg  = INVALID_HANDLE;
int            journal   = INVALID_HANDLE;
int            diagLog   = INVALID_HANDLE;

datetime       lastExecBar   = 0;
datetime       dayStamp      = 0;
double         dayStartEquity = 0.0;
int            basketsToday  = 0;
bool           dayBlocked    = false;

// Pending FVG_CONFIRM tag memory
int            pendingTagDir  = 0;
datetime       pendingTagTime = 0;
int            pendingTagBars = 0;
double         pendingTagPrice = 0.0;

// Basket runtime state
int            basketDir         = 0;
double         basketAnchorPrice = 0.0;
double         basketTargetPrice = 0.0;
double         basketInvalidPrice= 0.0;
double         basketInitRisk    = 0.0;
double         lastGridEntryPx   = 0.0;
double         lastGridSigma     = 0.0;
datetime       basketOpenTime    = 0;
int            locksUsedInBasket = 0;
double         lockEntryPrice    = 0.0;
double         lockStopPrice     = 0.0;

// Basket entry telemetry (for stop/regime diagnostics)
double         diagEntryZPrice   = 0.0;
double         diagEntryZVol     = 0.0;
double         diagEntryMacroZ   = 0.0;
double         diagEntryATR      = 0.0;
double         diagEntryZoneATR  = 0.0;
double         diagEntrySpread   = 0.0;
double         diagEntryH1ER     = 0.0;
double         diagEntryH1Drift  = 0.0;
int            diagEntryExtBias  = 0;
int            diagEntryExtReg   = 0;
int            diagMaxLegsSeen   = 0;

// Cached profiles & external data
ProfileStats   gMicroProf;
ProfileStats   gMacroProf;
double         gLastZVol = 0.0;
double         gLastATR  = 0.0;
double         gZoneATR  = 0.0;
ExtNewsEvent   gNewsEvents[];
ExtBiasRow     gBiasRows[];
ExtFlowHistRow gFlowHist[];
datetime       gLastExtLoad  = 0;
datetime       gLastFlowLoad = 0;
int            gBiasCursor   = 0;
int            gFlowCursor   = 0;
double         gLiveObi5     = 0.0;
double         gLiveObi20    = 0.0;
double         gLiveCvd1m    = 0.0;
double         gLiveCvd5m    = 0.0;
bool           gLiveFlowOK   = false;

//+------------------------------------------------------------------+
void ResolvePreset()
  {
   if(InpPreset == PRESET_M1_M15)
     {
      gExecTF   = PERIOD_M1;
      gFvgTF    = PERIOD_M5;
      gMicroMin = 15;
      gMacroMin = 60;
     }
   else if(InpPreset == PRESET_M5_H1)
     {
      gExecTF   = PERIOD_M5;
      gFvgTF    = PERIOD_M15;
      gMicroMin = 60;
      gMacroMin = 240;
     }
   else
     {
      gExecTF   = InpCustomExecTF;
      gFvgTF    = InpCustomFvgTF;
      gMicroMin = MathMax(5, InpCustomMicroMin);
      gMacroMin = MathMax(15, InpCustomMacroMin);
     }
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   ResolvePreset();

   long marginMode = AccountInfoInteger(ACCOUNT_MARGIN_MODE);
   gIsHedging = (marginMode == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING);
   if(!gIsHedging && InpKnifeMode != KNIFE_HARD_STOP)
      Print("MicroProfileFVG: Account is NOT hedging! Falling back to HARD_STOP mode.");

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);

   hATR_Exec = iATR(_Symbol, gExecTF, 14);
   hATR_Fvg  = iATR(_Symbol, gFvgTF, 14);
   if(hATR_Exec == INVALID_HANDLE || hATR_Fvg == INVALID_HANDLE)
     {
      Print("MicroProfileFVG: failed to create ATR handles");
      return(INIT_FAILED);
     }

   LoadExternalCSVs();
   InitJournal();
   RebuildDayState();
   SyncBasketFromPositions();
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hATR_Exec != INVALID_HANDLE) IndicatorRelease(hATR_Exec);
   if(hATR_Fvg  != INVALID_HANDLE) IndicatorRelease(hATR_Fvg);
   if(journal != INVALID_HANDLE)
     {
      FileClose(journal);
      journal = INVALID_HANDLE;
     }
   if(diagLog != INVALID_HANDLE)
     {
      FileClose(diagLog);
      diagLog = INVALID_HANDLE;
     }
   Comment("");
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   if(!IsTradeAllowed())
      return;

   RebuildDayState();

   // Periodic external reload in live (every 5 min)
   if(!MQLInfoInteger(MQL_TESTER) && TimeCurrent() - gLastExtLoad >= 300)
      LoadExternalCSVs();

   // Fast tick-level basket management when positions are open
   if(HasBasketPositions())
      ManageBasketTick();

   datetime barTime = iTime(_Symbol, gExecTF, 0);
   if(barTime == lastExecBar)
     {
      if(InpShowPanel && (!MQLInfoInteger(MQL_TESTER) || MQLInfoInteger(MQL_VISUAL_MODE)))
         UpdatePanel();
      return;
     }

   if(lastExecBar == 0)
     {
      lastExecBar = barTime;
      return;
     }
   lastExecBar = barTime;

   // Compute core indicators on closed bar
   double atrBuf[], fvgAtrBuf[];
   ArraySetAsSeries(atrBuf, true);
   ArraySetAsSeries(fvgAtrBuf, true);
   if(CopyBuffer(hATR_Exec, 0, 0, 3, atrBuf) < 3 || atrBuf[1] <= 0.0)
      return;
   gLastATR = atrBuf[1];
   gZoneATR = gLastATR;
   if(CopyBuffer(hATR_Fvg, 0, 0, 2, fvgAtrBuf) >= 2 && fvgAtrBuf[1] > 0.0)
      gZoneATR = fvgAtrBuf[1];

   if(!BuildProfile(gMicroMin, InpMicroBinPoints, InpUseTickProfile, gMicroProf))
      return;
   BuildProfile(gMacroMin, InpMacroBinPoints, false, gMacroProf);
   gLastZVol = ComputeVolZScore(gExecTF, InpVolLookbackBars);

   if(InpShowPanel && (!MQLInfoInteger(MQL_TESTER) || MQLInfoInteger(MQL_VISUAL_MODE)))
      UpdatePanel();

   // Manage open basket on bar close (grid scaling & knife protection)
   if(HasBasketPositions())
     {
      ManageBasketBar();
      return;
     }

   // Reset idle state if no positions
   ResetBasketState();

   if(dayBlocked || !InSession() || basketsToday >= InpMaxTradesPerDay)
      return;
   if(!SpreadOK(gLastATR))
      return;
   if(IsNewsBlackout())
      return;

   int extBias = 0, extRegime = 0;
   GetExternalContext(extBias, extRegime);
   if(extRegime == 2) // macro shock
      return;

   TryOpenBasket(extBias, extRegime);
  }

//+------------------------------------------------------------------+
bool BuildProfile(int windowMinutes, int binPoints, bool tryTicks, ProfileStats &out)
  {
   out.valid = false;
   if(binPoints <= 0 || _Point <= 0.0)
      return(false);

   datetime now = TimeCurrent();
   datetime fromTime = now - windowMinutes * 60;
   double step = binPoints * _Point;

   double prices[];
   double vols[];
   int count = 0;

   // 1. Try tick-level distribution when enabled & window <= 60 min
   if(tryTicks && windowMinutes <= 60)
     {
      MqlTick ticks[];
      ulong fromMs = (ulong)fromTime * 1000;
      ulong toMs   = (ulong)now * 1000;
      int copied = CopyTicksRange(_Symbol, ticks, COPY_TICKS_ALL, fromMs, toMs);
      if(copied >= 20)
        {
         double minP = DBL_MAX, maxP = -DBL_MAX;
         for(int i = 0; i < copied; i++)
           {
            double p = (ticks[i].last > 0.0) ? ticks[i].last : (ticks[i].bid + ticks[i].ask) * 0.5;
            if(p <= 0.0) continue;
            if(p < minP) minP = p;
            if(p > maxP) maxP = p;
           }
         if(maxP > minP)
           {
            int nBins = (int)MathFloor((maxP - minP) / step) + 1;
            nBins = MathMin(nBins, 600);
            double dynStep = (maxP - minP) / MathMax(1, nBins - 1);
            if(dynStep < step) dynStep = step;
            ArrayResize(prices, nBins);
            ArrayResize(vols, nBins);
            ArrayInitialize(vols, 0.0);
            for(int b = 0; b < nBins; b++)
               prices[b] = minP + (b + 0.5) * dynStep;
            for(int i = 0; i < copied; i++)
              {
               double p = (ticks[i].last > 0.0) ? ticks[i].last : (ticks[i].bid + ticks[i].ask) * 0.5;
               if(p <= 0.0) continue;
               int idx = (int)MathFloor((p - minP) / dynStep);
               idx = MathMax(0, MathMin(nBins - 1, idx));
               double w = (ticks[i].volume_real > 0.0) ? ticks[i].volume_real : 1.0;
               vols[idx] += w;
              }
            count = nBins;
           }
        }
     }

   // 2. Fallback: M1 bars volume distributed smoothly across [Low, High]
   if(count == 0)
     {
      MqlRates m1[];
      ArraySetAsSeries(m1, true);
      int needBars = MathMax(10, windowMinutes + 2);
      int copied = CopyRates(_Symbol, PERIOD_M1, 1, needBars, m1);
      if(copied < 5)
         return(false);

      double minP = DBL_MAX, maxP = -DBL_MAX;
      int used = 0;
      for(int i = 0; i < copied; i++)
        {
         if(m1[i].time < fromTime && used >= 5)
            break;
         if(m1[i].low  < minP) minP = m1[i].low;
         if(m1[i].high > maxP) maxP = m1[i].high;
         used++;
        }
      if(maxP <= minP || used < 3)
         return(false);

      int nBins = (int)MathFloor((maxP - minP) / step) + 1;
      if(nBins > 500) nBins = 500;
      double dynStep = MathMax(step, (maxP - minP) / MathMax(1, nBins - 1));

      ArrayResize(prices, nBins);
      ArrayResize(vols, nBins);
      ArrayInitialize(vols, 0.0);
      for(int b = 0; b < nBins; b++)
         prices[b] = minP + (b + 0.5) * dynStep;

      for(int i = 0; i < used; i++)
        {
         int bLo = (int)MathFloor((m1[i].low  - minP) / dynStep);
         int bHi = (int)MathFloor((m1[i].high - minP) / dynStep);
         bLo = MathMax(0, MathMin(nBins - 1, bLo));
         bHi = MathMax(0, MathMin(nBins - 1, bHi));
         double barVol = (double)MathMax(1, (long)m1[i].tick_volume);
         int span = bHi - bLo + 1;
         double perBin = barVol / span;
         for(int b = bLo; b <= bHi; b++)
            vols[b] += perBin;
        }
      count = nBins;
     }

   if(count < 3)
      return(false);

   // Find POC & Total Volume
   double sumV = 0.0, maxV = -1.0;
   int pocIdx = 0;
   for(int b = 0; b < count; b++)
     {
      sumV += vols[b];
      if(vols[b] > maxV)
        {
         maxV = vols[b];
         pocIdx = b;
        }
     }
   if(sumV <= 0.0)
      return(false);

   out.poc = prices[pocIdx];

   // Value Area expansion around POC
   double targetVA = sumV * (InpValueAreaPct / 100.0);
   double vaSum = vols[pocIdx];
   int lo = pocIdx, hi = pocIdx;
   while(vaSum < targetVA && (lo > 0 || hi < count - 1))
     {
      double vLo = (lo > 0) ? vols[lo - 1] : -1.0;
      double vHi = (hi < count - 1) ? vols[hi + 1] : -1.0;
      if(vHi >= vLo && hi < count - 1)
        {
         hi++;
         vaSum += vols[hi];
        }
      else if(lo > 0)
        {
         lo--;
         vaSum += vols[lo];
        }
      else
         break;
     }
   out.val = prices[lo];
   out.vah = prices[hi];

   // Mean bin volume for HVN / LVN detection
   double meanBinV = sumV / count;
   double curPrice = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   out.hvnUp = 0.0; out.hvnDn = 0.0;
   out.lvnUp = 0.0; out.lvnDn = 0.0;

   for(int b = 1; b < count - 1; b++)
     {
      bool isPeak   = (vols[b] >= vols[b - 1] && vols[b] >= vols[b + 1] && vols[b] >= 1.35 * meanBinV);
      bool isValley = (vols[b] <= vols[b - 1] && vols[b] <= vols[b + 1] && vols[b] <= 0.55 * meanBinV);
      if(isPeak)
        {
         if(prices[b] > curPrice && (out.hvnUp == 0.0 || prices[b] < out.hvnUp)) out.hvnUp = prices[b];
         if(prices[b] < curPrice && (out.hvnDn == 0.0 || prices[b] > out.hvnDn)) out.hvnDn = prices[b];
        }
      if(isValley)
        {
         if(prices[b] > curPrice && (out.lvnUp == 0.0 || prices[b] < out.lvnUp)) out.lvnUp = prices[b];
         if(prices[b] < curPrice && (out.lvnDn == 0.0 || prices[b] > out.lvnDn)) out.lvnDn = prices[b];
        }
     }
   if(out.hvnUp == 0.0) out.hvnUp = out.vah;
   if(out.hvnDn == 0.0) out.hvnDn = out.val;

   // Micro Log-Normal Price Distribution weighted by profile volume
   out.p0 = out.poc;
   if(out.p0 <= 0.0)
      return(false);

   double sumWX = 0.0;
   for(int b = 0; b < count; b++)
     {
      if(vols[b] <= 0.0 || prices[b] <= 0.0) continue;
      sumWX += vols[b] * MathLog(prices[b] / out.p0);
     }
   out.muLn = sumWX / sumV;

   double sumWVar = 0.0;
   for(int b = 0; b < count; b++)
     {
      if(vols[b] <= 0.0 || prices[b] <= 0.0) continue;
      double d = MathLog(prices[b] / out.p0) - out.muLn;
      sumWVar += vols[b] * d * d;
     }
   out.sigmaLn = MathSqrt(MathMax(0.0, sumWVar / sumV));
   if(out.sigmaLn < 1e-7)
      return(false);

   out.zPrice = (MathLog(curPrice / out.p0) - out.muLn) / out.sigmaLn;
   out.upper1 = out.p0 * MathExp(out.muLn + 1.0 * out.sigmaLn);
   out.lower1 = out.p0 * MathExp(out.muLn - 1.0 * out.sigmaLn);
   out.upper2 = out.p0 * MathExp(out.muLn + 2.0 * out.sigmaLn);
   out.lower2 = out.p0 * MathExp(out.muLn - 2.0 * out.sigmaLn);
   out.valid  = true;
   return(true);
  }

//+------------------------------------------------------------------+
double ComputeVolZScore(ENUM_TIMEFRAMES tf, int lookback)
  {
   long vols[];
   ArraySetAsSeries(vols, true);
   int need = MathMax(15, lookback + 2);
   if(CopyTickVolume(_Symbol, tf, 1, need, vols) < 15)
      return(0.0);

   int n = ArraySize(vols);
   double sum = 0.0;
   for(int i = 1; i < n; i++)
      sum += MathLog((double)MathMax(1, vols[i]));
   double mu = sum / (n - 1);

   double var = 0.0;
   for(int i = 1; i < n; i++)
     {
      double d = MathLog((double)MathMax(1, vols[i])) - mu;
      var += d * d;
     }
   double sig = MathSqrt(MathMax(1e-9, var / (n - 1)));
   double cur = MathLog((double)MathMax(1, vols[0]));
   return((cur - mu) / sig);
  }

//+------------------------------------------------------------------+
void ScanUnfilledFVGs(ENUM_TIMEFRAMES tf, int scanBars, double minGapPrice, FvgZone &fvgs[])
  {
   ArrayResize(fvgs, 0);
   MqlRates r[];
   ArraySetAsSeries(r, true);
   int copied = CopyRates(_Symbol, tf, 0, scanBars + 4, r);
   if(copied < 6)
      return;

   double fillFrac = MathMax(0.1, MathMin(1.0, InpFvgFillPct / 100.0));

   // Check closed 3-bar patterns: candle i+2, i+1, i (with i >= 1)
   for(int i = 1; i <= copied - 4; i++)
     {
      // Bullish FVG: r[i].low > r[i+2].high
      if(r[i].low > r[i + 2].high && (r[i].low - r[i + 2].high) >= minGapPrice)
        {
         double gLow  = r[i + 2].high;
         double gHigh = r[i].low;
         double mitLevel = gHigh - (gHigh - gLow) * fillFrac;
         bool filled = false;
         for(int k = i - 1; k >= 0; k--)
           {
            if(r[k].low <= mitLevel)
              {
               filled = true;
               break;
              }
           }
         if(!filled)
           {
            int n = ArraySize(fvgs);
            ArrayResize(fvgs, n + 1);
            fvgs[n].dir      = 1;
            fvgs[n].low      = gLow;
            fvgs[n].high     = gHigh;
            fvgs[n].time     = r[i].time;
            fvgs[n].barShift = i;
           }
        }

      // Bearish FVG: r[i].high < r[i+2].low
      if(r[i].high < r[i + 2].low && (r[i + 2].low - r[i].high) >= minGapPrice)
        {
         double gLow  = r[i].high;
         double gHigh = r[i + 2].low;
         double mitLevel = gLow + (gHigh - gLow) * fillFrac;
         bool filled = false;
         for(int k = i - 1; k >= 0; k--)
           {
            if(r[k].high >= mitLevel)
              {
               filled = true;
               break;
              }
           }
         if(!filled)
           {
            int n = ArraySize(fvgs);
            ArrayResize(fvgs, n + 1);
            fvgs[n].dir      = -1;
            fvgs[n].low      = gLow;
            fvgs[n].high     = gHigh;
            fvgs[n].time     = r[i].time;
            fvgs[n].barShift = i;
           }
        }
     }
  }

//+------------------------------------------------------------------+
bool FindNearestFvgTarget(int dir, double curPrice, const FvgZone &fvgs[], double &targetMid)
  {
   targetMid = 0.0;
   double bestDist = DBL_MAX;
   for(int i = 0; i < ArraySize(fvgs); i++)
     {
      double mid = (fvgs[i].low + fvgs[i].high) * 0.5;
      if(dir > 0 && mid > curPrice)
        {
         double d = mid - curPrice;
         if(d < bestDist)
           {
            bestDist = d;
            targetMid = mid;
           }
        }
      else if(dir < 0 && mid < curPrice)
        {
         double d = curPrice - mid;
         if(d < bestDist)
           {
            bestDist = d;
            targetMid = mid;
           }
        }
     }
   return(targetMid > 0.0);
  }

//+------------------------------------------------------------------+
bool HasFvgConfluence(int dir, double curPrice, double tol, const FvgZone &fvgs[], double &zoneMid)
  {
   zoneMid = 0.0;
   for(int i = 0; i < ArraySize(fvgs); i++)
     {
      if(fvgs[i].dir != dir)
         continue;
      if(curPrice >= fvgs[i].low - tol && curPrice <= fvgs[i].high + tol)
        {
         zoneMid = (fvgs[i].low + fvgs[i].high) * 0.5;
         return(true);
        }
     }
   return(false);
  }

//+------------------------------------------------------------------+
bool CheckFreshConfirmFVG(int dir)
  {
   double minGap = MathMax(_Point * 5.0, gLastATR * InpFvgMinATR * 0.7);
   FvgZone execFvgs[];
   ScanUnfilledFVGs(gExecTF, 10, minGap, execFvgs);
   for(int i = 0; i < ArraySize(execFvgs); i++)
     {
      if(execFvgs[i].dir == dir && execFvgs[i].barShift <= 3)
         return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
bool NearProfileLevel(int dir, double price, const ProfileStats &p, double tol)
  {
   if(!p.valid)
      return(false);
   if(dir > 0)
     {
      if(MathAbs(price - p.val)   <= tol) return(true);
      if(MathAbs(price - p.hvnDn) <= tol) return(true);
      if(MathAbs(price - p.lower2)<= tol) return(true);
      if(price <= p.val)                  return(true);
     }
   else
     {
      if(MathAbs(price - p.vah)   <= tol) return(true);
      if(MathAbs(price - p.hvnUp) <= tol) return(true);
      if(MathAbs(price - p.upper2)<= tol) return(true);
      if(price >= p.vah)                  return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
void TryOpenBasket(int extBias, int extRegime)
  {
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double mid = (bid + ask) * 0.5;
   double spread = ask - bid;

   // Determine candidate direction from Micro Profile LogNormal zPrice
   int candDir = 0;
   if(gMicroProf.zPrice <= -InpEntrySigma)
      candDir = 1;
   else if(gMicroProf.zPrice >= InpEntrySigma)
      candDir = -1;

   // Update FVG_CONFIRM tag tracker
   if(InpFvgMode == FVG_CONFIRM && candDir != 0)
     {
      double nodeTol = gLastATR * InpNodeProxATR;
      if(NearProfileLevel(candDir, mid, gMicroProf, nodeTol))
        {
         pendingTagDir   = candDir;
         pendingTagTime  = TimeCurrent();
         pendingTagBars  = 0;
         pendingTagPrice = mid;
        }
     }

   // In FVG_CONFIRM mode, allow entry even if price already bounced slightly off extreme
   if(InpFvgMode == FVG_CONFIRM && pendingTagDir != 0)
     {
      pendingTagBars++;
      if(pendingTagBars > InpConfirmWaitBars)
        {
         pendingTagDir = 0;
        }
      else
        {
         candDir = pendingTagDir;
        }
     }

   if(candDir == 0)
      return;

   // Macro regime & bias external filter
   if(extRegime == 1 && candDir < 0)  return; // strong macro trend up -> don't short
   if(extRegime == -1 && candDir > 0) return; // strong macro trend down -> don't buy
   if(extBias != 0 && extBias != candDir && MathAbs(gMicroProf.zPrice) < InpEntrySigma + 0.4)
      return;

   // Exchange Orderflow (Binance L2 OBI + real taker delta CVD) filter
   if(!OrderflowAllows(candDir))
      return;

   // Macro profile alignment if required
   if(InpRequireMacroAlign && gMacroProf.valid)
     {
      if(candDir > 0 && gMacroProf.zPrice > -0.8) return;
      if(candDir < 0 && gMacroProf.zPrice < 0.8)  return;
     }

   // H1 Efficiency Ratio filter (avoid dead choppy ranges)
   if(InpMinH1ER > 0.0 && ComputeH1Efficiency(12) < InpMinH1ER)
      return;

   // Volume exhaustion filter
   if(InpMinEntryVolZ > -90.0 && InpFvgMode != FVG_CONFIRM)
     {
      if(gLastZVol < InpMinEntryVolZ)
         return;
     }

   // Profile level proximity check (except FVG_CONFIRM which checked on tag)
   double nodeTol = gLastATR * InpNodeProxATR;
   if(InpFvgMode != FVG_CONFIRM && !NearProfileLevel(candDir, mid, gMicroProf, nodeTol))
      return;

   // Scan FVGs on FVG timeframe
   double fvgAtr = (gZoneATR > 0.0) ? gZoneATR : gLastATR;

   FvgZone fvgs[];
   ScanUnfilledFVGs(gFvgTF, InpFvgScanBars, MathMax(_Point * 5.0, fvgAtr * InpFvgMinATR), fvgs);

   double targetPrice = gMicroProf.poc;
   if(candDir > 0 && targetPrice < mid + fvgAtr * InpMinTP_ATR)
      targetPrice = MathMax(gMicroProf.poc, mid + fvgAtr * InpMinTP_ATR);
   if(candDir < 0 && targetPrice > mid - fvgAtr * InpMinTP_ATR)
      targetPrice = MathMin(gMicroProf.poc, mid - fvgAtr * InpMinTP_ATR);

   // Apply selected FVG pairing variant
   if(InpFvgMode == FVG_MAGNET)
     {
      double magTarget = 0.0;
      if(!FindNearestFvgTarget(candDir, mid, fvgs, magTarget))
         return;
      double dist = MathAbs(magTarget - mid);
      if(dist < fvgAtr * InpMinMagnetATR || dist < spread * 3.0)
         return;
      targetPrice = magTarget;
     }
   else if(InpFvgMode == FVG_CONFLUENCE)
     {
      double fvgMid = 0.0;
      if(!HasFvgConfluence(candDir, mid, fvgAtr * InpFvgConfluenceATR, fvgs, fvgMid))
         return;
     }
   else if(InpFvgMode == FVG_CONFIRM)
     {
      if(!CheckFreshConfirmFVG(candDir))
         return;
      if((candDir > 0 && mid >= gMicroProf.poc) || (candDir < 0 && mid <= gMicroProf.poc))
         return;
      pendingTagDir = 0;
     }

   // Compute zone invalidation & leg 1 lot using gZoneATR (higher TF zone scale)
   double slDist = MathMax(fvgAtr * (InpMinGridStepATR * MathMax(1, InpMaxGridLegs - 1) + InpStopBeyondZoneATR),
                           spread * 5.0);
   double invalidPrice = (candDir > 0) ? (mid - slDist) : (mid + slDist);

   double totalRiskMoney = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0);
   double leg1Lot = ComputeLegLot(totalRiskMoney, slDist);
   if(leg1Lot <= 0.0)
      return;

   double execPrice = (candDir > 0) ? ask : bid;
   bool ok = (candDir > 0)
             ? trade.Buy(leg1Lot, _Symbol, execPrice, 0.0, 0.0, "MPF_GRID_1")
             : trade.Sell(leg1Lot, _Symbol, execPrice, 0.0, 0.0, "MPF_GRID_1");
   if(!ok)
     {
      PrintFormat("MicroProfileFVG: Leg 1 open failed (%d)", trade.ResultRetcode());
      return;
     }

   basketDir          = candDir;
   basketAnchorPrice  = execPrice;
   basketTargetPrice  = targetPrice;
   basketInvalidPrice = invalidPrice;
   basketInitRisk     = totalRiskMoney;
   lastGridEntryPx    = execPrice;
   lastGridSigma      = gMicroProf.zPrice;
   basketOpenTime     = TimeCurrent();
   locksUsedInBasket  = 0;
   lockEntryPrice     = 0.0;
   lockStopPrice      = 0.0;
   basketsToday++;

   diagEntryZPrice    = gMicroProf.zPrice;
   diagEntryZVol      = gLastZVol;
   diagEntryMacroZ    = gMacroProf.valid ? gMacroProf.zPrice : 0.0;
   diagEntryATR       = (_Point > 0.0) ? (gLastATR / _Point) : 0.0;
   diagEntryZoneATR   = (_Point > 0.0) ? (fvgAtr / _Point) : 0.0;
   diagEntrySpread    = (_Point > 0.0) ? (spread / _Point) : 0.0;
   diagEntryH1ER      = ComputeH1Efficiency(12);
   diagEntryH1Drift   = (fvgAtr > 0.0) ? ((iClose(_Symbol, PERIOD_H1, 1) - iClose(_Symbol, PERIOD_H1, 7)) / fvgAtr) : 0.0;
   diagEntryExtBias   = extBias;
   diagEntryExtReg    = extRegime;
   diagMaxLegsSeen    = 1;
  }

//+------------------------------------------------------------------+
double ComputeLegLot(double totalRiskMoney, double slDistPrice)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0.0) stepLot = 0.01;

   if(InpFixedBaseLot > 0.0)
     {
      double l = MathFloor(InpFixedBaseLot / stepLot) * stepLot;
      return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(l, 2))));
     }

   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickVal <= 0.0 || slDistPrice <= 0.0)
      return(minLot);

   // Sum expected lot weight across planned legs so full basket respects totalRiskMoney
   double weightSum = 0.0;
   for(int k = 0; k < MathMax(1, InpMaxGridLegs); k++)
      weightSum += MathPow(InpGridLotMult, k);

   double moneyPerLot = (slDistPrice / tickSize) * tickVal + InpCommissionPerLot;
   if(moneyPerLot <= 0.0)
      return(minLot);

   double rawTotalLot = totalRiskMoney / moneyPerLot;
   double leg1 = rawTotalLot / weightSum;
   leg1 = MathFloor(leg1 / stepLot) * stepLot;
   return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(leg1, 2))));
  }

//+------------------------------------------------------------------+
double NormalizeLot(double lot)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0.0) stepLot = 0.01;
   double l = MathFloor(lot / stepLot) * stepLot;
   return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(l, 2))));
  }

//+------------------------------------------------------------------+
void CollectBasketStats(int &gridCount, double &gridLots, double &gridNet,
                        ulong &worstGridTicket, double &worstGridNet,
                        ulong &lockTicket, double &lockLots, double &lockNet)
  {
   gridCount = 0; gridLots = 0.0; gridNet = 0.0;
   worstGridTicket = 0; worstGridNet = DBL_MAX;
   lockTicket = 0; lockLots = 0.0; lockNet = 0.0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;

      double vol = PositionGetDouble(POSITION_VOLUME);
      double net = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP)
                   - InpCommissionPerLot * vol;
      string cmt = PositionGetString(POSITION_COMMENT);

      if(StringFind(cmt, "MPF_LOCK") >= 0)
        {
         lockTicket = ticket;
         lockLots   = vol;
         lockNet    = net;
        }
      else
        {
         gridCount++;
         gridLots += vol;
         gridNet  += net;
         if(net < worstGridNet)
           {
            worstGridNet    = net;
            worstGridTicket = ticket;
           }
        }
     }
  }

//+------------------------------------------------------------------+
void ManageBasketTick()
  {
   int gridCount = 0;
   double gridLots = 0.0, gridNet = 0.0, worstGridNet = 0.0, lockLots = 0.0, lockNet = 0.0;
   ulong worstGridTicket = 0, lockTicket = 0;
   CollectBasketStats(gridCount, gridLots, gridNet, worstGridTicket, worstGridNet,
                      lockTicket, lockLots, lockNet);

   if(gridCount == 0 && lockTicket == 0)
      return;

   double totalNet = gridNet + lockNet;

   // Daily emergency loss or basket timeout
   if(dayBlocked)
     {
      CloseAllBasket("DAILY_DD");
      return;
     }
   if(basketOpenTime > 0 && TimeCurrent() - basketOpenTime >= InpMaxBasketMinutes * 60)
     {
      CloseAllBasket("TIMEOUT");
      return;
     }

   // Pre-news close safety
   if(InpCloseGridPreNews && IsNewsBlackout() && totalNet >= -basketInitRisk * 0.25)
     {
      CloseAllBasket("NEWS");
      return;
     }

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   // Normal mode (no active lock)
   if(lockTicket == 0)
     {
      // Target TP hit with net profit after commissions
      bool hitTarget = (basketDir > 0 && bid >= basketTargetPrice) ||
                       (basketDir < 0 && ask <= basketTargetPrice);
      double minNet = MathMax(0.5, basketInitRisk * 0.15);
      if((hitTarget && totalNet > 0.0) || totalNet >= basketInitRisk * 0.65)
        {
         CloseAllBasket("TP");
         return;
        }

      // Check hard invalidation on ticks (only after grid has room or extreme blowout)
      bool hitInvalid = (basketDir > 0 && bid <= basketInvalidPrice) ||
                        (basketDir < 0 && ask >= basketInvalidPrice);
      if(hitInvalid && (gridCount >= InpMaxGridLegs || locksUsedInBasket > 0 ||
                        totalNet <= -basketInitRisk * 0.90))
        {
         TriggerKnifeProtection(gridLots);
        }
      return;
     }

   // Active Hedge-Lock management
   if(InpKnifeMode == KNIFE_LOCK_OVERWEIGHT)
     {
      double targetMoney = basketInitRisk * InpLockTargetR;
      if(totalNet >= targetMoney)
        {
         CloseAllBasket("LOCK_TP");
         return;
        }
      // Protective stop on the lock leg itself (if knife reverses sharply)
      bool lockStopped = (basketDir > 0 && ask >= lockStopPrice) ||
                         (basketDir < 0 && bid <= lockStopPrice);
      if(lockStopped && lockStopPrice > 0.0)
        {
         double pad = MathMax(gZoneATR, gLastATR) * 0.6;
         if(basketDir > 0) basketInvalidPrice = MathMin(basketInvalidPrice, lockEntryPrice - pad);
         else              basketInvalidPrice = MathMax(basketInvalidPrice, lockEntryPrice + pad);
         trade.PositionClose(lockTicket, InpSlippagePoints);
         lockEntryPrice = 0.0;
         lockStopPrice  = 0.0;
        }
     }
   else if(InpKnifeMode == KNIFE_LOCK_PARTIAL_OFFSET)
     {
      if(totalNet >= basketInitRisk * 0.10)
        {
         CloseAllBasket("LOCK_OFFSET_TP");
         return;
        }
      // If lock profit covers worst losing grid leg, close both!
      if(worstGridTicket != 0 && lockNet > 0.0 && (lockNet + worstGridNet) >= 0.25)
        {
         double pad = MathMax(gZoneATR, gLastATR) * 0.6;
         if(basketDir > 0) basketInvalidPrice = MathMin(basketInvalidPrice, lockEntryPrice - pad);
         else              basketInvalidPrice = MathMax(basketInvalidPrice, lockEntryPrice + pad);
         trade.PositionClose(lockTicket, InpSlippagePoints);
         trade.PositionClose(worstGridTicket, InpSlippagePoints);
         lockEntryPrice = 0.0;
         lockStopPrice  = 0.0;
         return;
        }
      bool lockStopped = (basketDir > 0 && ask >= lockStopPrice) ||
                         (basketDir < 0 && bid <= lockStopPrice);
      if(lockStopped && lockStopPrice > 0.0)
        {
         double pad = MathMax(gZoneATR, gLastATR) * 0.6;
         if(basketDir > 0) basketInvalidPrice = MathMin(basketInvalidPrice, lockEntryPrice - pad);
         else              basketInvalidPrice = MathMax(basketInvalidPrice, lockEntryPrice + pad);
         trade.PositionClose(lockTicket, InpSlippagePoints);
         lockEntryPrice = 0.0;
         lockStopPrice  = 0.0;
        }
     }
  }

//+------------------------------------------------------------------+
void ManageBasketBar()
  {
   int gridCount = 0;
   double gridLots = 0.0, gridNet = 0.0, worstGridNet = 0.0, lockLots = 0.0, lockNet = 0.0;
   ulong worstGridTicket = 0, lockTicket = 0;
   CollectBasketStats(gridCount, gridLots, gridNet, worstGridTicket, worstGridNet,
                      lockTicket, lockLots, lockNet);

   if(gridCount == 0 && lockTicket == 0)
      return;

   // Refresh dynamic target toward current POC if better
   if(lockTicket == 0 && gMicroProf.valid)
     {
      if(basketDir > 0 && gMicroProf.poc > basketAnchorPrice + gLastATR * 0.3)
         basketTargetPrice = MathMin(basketTargetPrice, gMicroProf.poc);
      if(basketDir < 0 && gMicroProf.poc < basketAnchorPrice - gLastATR * 0.3)
         basketTargetPrice = MathMax(basketTargetPrice, gMicroProf.poc);
     }

   // If lock is active, don't add grid legs
   if(lockTicket != 0)
      return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double mid = (bid + ask) * 0.5;

   // Check sigma/volume knife breakout trigger
   bool sigmaKnife = (basketDir > 0 && gMicroProf.zPrice <= -InpKnifeSigma) ||
                     (basketDir < 0 && gMicroProf.zPrice >= InpKnifeSigma);
   bool lvnBreak = false;
   if(basketDir > 0 && gMicroProf.lvnDn > 0.0 && mid < gMicroProf.lvnDn - gLastATR * 0.25)
      lvnBreak = true;
   if(basketDir < 0 && gMicroProf.lvnUp > 0.0 && mid > gMicroProf.lvnUp + gLastATR * 0.25)
      lvnBreak = true;

   if((sigmaKnife || lvnBreak) && gLastZVol >= InpKnifeVolZ && gridCount >= InpMaxGridLegs)
     {
      TriggerKnifeProtection(gridLots);
      return;
     }

   // Scale next grid leg inside zone using gZoneATR spacing
   double zoneAtr = (gZoneATR > 0.0) ? gZoneATR : gLastATR;
   if(gridCount < InpMaxGridLegs && !IsNewsBlackout() && SpreadOK(gLastATR))
     {
      bool sigmaStepOK = (basketDir > 0 && gMicroProf.zPrice <= lastGridSigma - InpGridStepSigma) ||
                         (basketDir < 0 && gMicroProf.zPrice >= lastGridSigma + InpGridStepSigma);
      bool priceStepOK = (basketDir > 0 && ask <= lastGridEntryPx - zoneAtr * InpMinGridStepATR) ||
                         (basketDir < 0 && bid >= lastGridEntryPx + zoneAtr * InpMinGridStepATR);

      if(sigmaStepOK && priceStepOK)
        {
         double baseLot = ComputeLegLot(basketInitRisk, MathAbs(basketAnchorPrice - basketInvalidPrice));
         double nextLot = NormalizeLot(baseLot * MathPow(InpGridLotMult, gridCount));
         double execPx  = (basketDir > 0) ? ask : bid;
         string cmt     = StringFormat("MPF_GRID_%d", gridCount + 1);
         bool ok = (basketDir > 0)
                   ? trade.Buy(nextLot, _Symbol, execPx, 0.0, 0.0, cmt)
                   : trade.Sell(nextLot, _Symbol, execPx, 0.0, 0.0, cmt);
         if(ok)
           {
            lastGridEntryPx = execPx;
            lastGridSigma   = gMicroProf.zPrice;
            if(gridCount + 1 > diagMaxLegsSeen)
               diagMaxLegsSeen = gridCount + 1;
           }
        }
     }
  }

//+------------------------------------------------------------------+
void TriggerKnifeProtection(double gridLots)
  {
   ENUM_KNIFE_MODE effectiveMode = gIsHedging ? InpKnifeMode : KNIFE_HARD_STOP;
   if(effectiveMode == KNIFE_HARD_STOP || locksUsedInBasket >= InpMaxLocksPerBasket || gridLots <= 0.0)
     {
      CloseAllBasket("HARD_SL");
      return;
     }

   double mult = (effectiveMode == KNIFE_LOCK_OVERWEIGHT) ? InpLockMultiplier : MathMin(1.25, InpLockMultiplier);
   double lockLot = NormalizeLot(gridLots * mult);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   int lockDir = -basketDir;
   double execPx = (lockDir > 0) ? ask : bid;

   bool ok = (lockDir > 0)
             ? trade.Buy(lockLot, _Symbol, execPx, 0.0, 0.0, "MPF_LOCK")
             : trade.Sell(lockLot, _Symbol, execPx, 0.0, 0.0, "MPF_LOCK");
   if(!ok)
     {
      CloseAllBasket("LOCK_FAIL");
      return;
     }

   locksUsedInBasket++;
   lockEntryPrice = execPx;
   double zoneAtr = (gZoneATR > 0.0) ? gZoneATR : gLastATR;
   double slDist = MathMax(zoneAtr * InpLockStopATR, (ask - bid) * 4.0);
   lockStopPrice = (lockDir > 0) ? (execPx - slDist) : (execPx + slDist);
  }

//+------------------------------------------------------------------+
double ComputeH1Efficiency(int bars)
  {
   double c[];
   ArraySetAsSeries(c, true);
   if(CopyClose(_Symbol, PERIOD_H1, 1, bars + 1, c) < bars + 1)
      return(0.0);
   double netMove = MathAbs(c[0] - c[bars]);
   double path = 0.0;
   for(int i = 0; i < bars; i++)
      path += MathAbs(c[i] - c[i + 1]);
   return((path > 0.0) ? (netMove / path) : 0.0);
  }

//+------------------------------------------------------------------+
void CloseAllBasket(const string reason = "CLOSE")
  {
   int gridCount = 0;
   double gridLots = 0.0, gridNet = 0.0, worstGridNet = 0.0, lockLots = 0.0, lockNet = 0.0;
   ulong worstGridTicket = 0, lockTicket = 0;
   CollectBasketStats(gridCount, gridLots, gridNet, worstGridTicket, worstGridNet,
                      lockTicket, lockLots, lockNet);
   double netBasket = gridNet + lockNet;
   datetime entryT  = basketOpenTime;
   int dirSave      = basketDir;
   int legsSave     = MathMax(diagMaxLegsSeen, gridCount);

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      trade.PositionClose(ticket, InpSlippagePoints);
     }

   if(diagLog != INVALID_HANDLE && entryT > 0)
     {
      MqlDateTime et;
      TimeToStruct(entryT, et);
      long holdMin = (long)((TimeCurrent() - entryT) / 60);
      FileWrite(diagLog,
                TimeToString(entryT, TIME_DATE | TIME_SECONDS),
                TimeToString(TimeCurrent(), TIME_DATE | TIME_SECONDS),
                IntegerToString(et.hour),
                IntegerToString(dirSave),
                IntegerToString(legsSave),
                IntegerToString((int)holdMin),
                DoubleToString(netBasket, 2),
                reason,
                DoubleToString(diagEntryZPrice, 3),
                DoubleToString(diagEntryZVol, 3),
                DoubleToString(diagEntryMacroZ, 3),
                DoubleToString(diagEntryATR, 1),
                DoubleToString(diagEntryZoneATR, 1),
                DoubleToString(diagEntrySpread, 1),
                DoubleToString(diagEntryH1ER, 3),
                DoubleToString(diagEntryH1Drift, 3),
                IntegerToString(diagEntryExtBias),
                IntegerToString(diagEntryExtReg),
                DoubleToString(gMicroProf.zPrice, 3),
                DoubleToString(gLastZVol, 3));
      FileFlush(diagLog);
     }
   ResetBasketState();
  }

//+------------------------------------------------------------------+
void ResetBasketState()
  {
   basketDir          = 0;
   basketAnchorPrice  = 0.0;
   basketTargetPrice  = 0.0;
   basketInvalidPrice = 0.0;
   basketInitRisk     = 0.0;
   lastGridEntryPx    = 0.0;
   lastGridSigma      = 0.0;
   basketOpenTime     = 0;
   locksUsedInBasket  = 0;
   lockEntryPrice     = 0.0;
   lockStopPrice      = 0.0;
  }

//+------------------------------------------------------------------+
void SyncBasketFromPositions()
  {
   ResetBasketState();
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;

      string cmt = PositionGetString(POSITION_COMMENT);
      long ptype = PositionGetInteger(POSITION_TYPE);
      if(StringFind(cmt, "MPF_LOCK") >= 0)
        {
         lockEntryPrice = PositionGetDouble(POSITION_PRICE_OPEN);
         locksUsedInBasket = 1;
         continue;
        }
      basketDir = (ptype == POSITION_TYPE_BUY) ? 1 : -1;
      lastGridEntryPx = PositionGetDouble(POSITION_PRICE_OPEN);
      if(basketAnchorPrice == 0.0)
        {
         basketAnchorPrice = lastGridEntryPx;
         basketOpenTime    = (datetime)PositionGetInteger(POSITION_TIME);
        }
     }
   if(basketDir != 0)
      basketInitRisk = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0);
  }

//+------------------------------------------------------------------+
bool HasBasketPositions()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
void LoadExternalCSVs()
  {
   gLastExtLoad = TimeCurrent();
   if(!InpUseExternalFiles)
      return;

   ArrayResize(gNewsEvents, 0);
   int fh = FileOpen("ExternalMacroEvents.csv", FILE_READ | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fh != INVALID_HANDLE)
     {
      while(!FileIsEnding(fh))
        {
         string tStr = FileReadString(fh);
         if(tStr == "" || tStr == "time_utc")
           {
            while(!FileIsLineEnding(fh) && !FileIsEnding(fh)) FileReadString(fh);
            continue;
           }
         string cur = FileReadString(fh);
         int imp = (int)StringToInteger(FileReadString(fh));
         while(!FileIsLineEnding(fh) && !FileIsEnding(fh)) FileReadString(fh);
         int n = ArraySize(gNewsEvents);
         ArrayResize(gNewsEvents, n + 1);
         gNewsEvents[n].timeUtc  = StringToTime(tStr);
         gNewsEvents[n].currency = cur;
         gNewsEvents[n].impact   = imp;
        }
      FileClose(fh);
     }

   ArrayResize(gBiasRows, 0);
   gBiasCursor = 0;
   int fb = FileOpen("ExternalMacroBias.csv", FILE_READ | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fb != INVALID_HANDLE)
     {
      while(!FileIsEnding(fb))
        {
         string tStr = FileReadString(fb);
         if(tStr == "" || tStr == "time_utc")
           {
            while(!FileIsLineEnding(fb) && !FileIsEnding(fb)) FileReadString(fb);
            continue;
           }
         int bias   = (int)StringToInteger(FileReadString(fb));
         int regime = (int)StringToInteger(FileReadString(fb));
         while(!FileIsLineEnding(fb) && !FileIsEnding(fb)) FileReadString(fb);
         int n = ArraySize(gBiasRows);
         ArrayResize(gBiasRows, n + 1);
         gBiasRows[n].timeUtc = StringToTime(tStr);
         gBiasRows[n].bias    = bias;
         gBiasRows[n].regime  = regime;
        }
      FileClose(fb);
     }

   // Load historical exchange orderflow (bar_delta -> zDelta, cvd3) if enabled
   ArrayResize(gFlowHist, 0);
   gFlowCursor = 0;
   if(InpUseOrderflow && InpOrderflowSymbol != "")
     {
      string fhist = StringFormat("ExternalOrderflowHist_%s_5m.csv", InpOrderflowSymbol);
      int ff = FileOpen(fhist, FILE_READ | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
      if(ff != INVALID_HANDLE)
        {
         while(!FileIsEnding(ff))
           {
            string tStr = FileReadString(ff);
            if(tStr == "" || tStr == "time_utc")
              {
               while(!FileIsLineEnding(ff) && !FileIsEnding(ff)) FileReadString(ff);
               continue;
              }
            FileReadString(ff); // open
            FileReadString(ff); // high
            FileReadString(ff); // low
            FileReadString(ff); // close
            FileReadString(ff); // volume
            FileReadString(ff); // taker_buy_vol
            double dlt = StringToDouble(FileReadString(ff));
            while(!FileIsLineEnding(ff) && !FileIsEnding(ff)) FileReadString(ff);
            int n = ArraySize(gFlowHist);
            ArrayResize(gFlowHist, n + 1);
            gFlowHist[n].timeUtc = StringToTime(tStr);
            gFlowHist[n].delta   = dlt;
            gFlowHist[n].zDelta  = 0.0;
            gFlowHist[n].cvd3    = dlt;
           }
         FileClose(ff);

         int tot = ArraySize(gFlowHist);
         for(int i = 60; i < tot; i++)
           {
            double s = 0.0, s2 = 0.0;
            for(int k = i - 60; k < i; k++)
              {
               s  += gFlowHist[k].delta;
               s2 += gFlowHist[k].delta * gFlowHist[k].delta;
              }
            double mean = s / 60.0;
            double var  = MathMax(1e-9, s2 / 60.0 - mean * mean);
            gFlowHist[i].zDelta = (gFlowHist[i].delta - mean) / MathSqrt(var);
            gFlowHist[i].cvd3   = gFlowHist[i].delta + gFlowHist[i - 1].delta + gFlowHist[i - 2].delta;
           }
        }
     }
  }

//+------------------------------------------------------------------+
void RefreshLiveOrderflow()
  {
   gLiveFlowOK = false;
   if(!InpUseOrderflow || MQLInfoInteger(MQL_TESTER))
      return;
   if(TimeCurrent() - gLastFlowLoad < 2 && gLastFlowLoad > 0)
     {
      gLiveFlowOK = (gLastFlowLoad > 0);
      return;
     }
   int fh = FileOpen("ExternalOrderflow.csv", FILE_READ | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fh == INVALID_HANDLE)
      return;
   while(!FileIsEnding(fh))
     {
      string sym = FileReadString(fh);
      if(sym == "" || sym == "symbol")
        {
         while(!FileIsLineEnding(fh) && !FileIsEnding(fh)) FileReadString(fh);
         continue;
        }
      string tStr = FileReadString(fh);
      FileReadString(fh); // bid
      FileReadString(fh); // ask
      FileReadString(fh); // spread
      double obi5  = StringToDouble(FileReadString(fh));
      double obi20 = StringToDouble(FileReadString(fh));
      double cvd1m = StringToDouble(FileReadString(fh));
      double cvd5m = StringToDouble(FileReadString(fh));
      while(!FileIsLineEnding(fh) && !FileIsEnding(fh)) FileReadString(fh);
      if(sym == InpOrderflowSymbol)
        {
         gLiveObi5     = obi5;
         gLiveObi20    = obi20;
         gLiveCvd1m    = cvd1m;
         gLiveCvd5m    = cvd5m;
         gLiveFlowOK   = true;
         gLastFlowLoad = TimeCurrent();
         break;
        }
     }
   FileClose(fh);
  }

//+------------------------------------------------------------------+
bool OrderflowAllows(int candDir)
  {
   if(!InpUseOrderflow)
      return(true);

   if(!MQLInfoInteger(MQL_TESTER))
     {
      RefreshLiveOrderflow();
      if(!gLiveFlowOK)
         return(true);
      if(candDir > 0 && gLiveObi20 <= -InpBlockContraOBI && gLiveCvd1m < 0.0)
         return(false);
      if(candDir < 0 && gLiveObi20 >= InpBlockContraOBI && gLiveCvd1m > 0.0)
         return(false);
      return(true);
     }

   int total = ArraySize(gFlowHist);
   if(total == 0)
      return(true);

   datetime nowUtc = TimeCurrent() - InpExternalUtcOffsetH * 3600;
   if(gFlowCursor >= total || (gFlowCursor > 0 && gFlowHist[gFlowCursor].timeUtc > nowUtc))
      gFlowCursor = 0;
   while(gFlowCursor + 1 < total && gFlowHist[gFlowCursor + 1].timeUtc <= nowUtc)
      gFlowCursor++;

   if(gFlowHist[gFlowCursor].timeUtc <= nowUtc && (nowUtc - gFlowHist[gFlowCursor].timeUtc) <= 900)
     {
      double zd = gFlowHist[gFlowCursor].zDelta;
      double c3 = gFlowHist[gFlowCursor].cvd3;
      if(candDir > 0 && zd <= -InpBlockContraDeltaZ && c3 < 0.0)
         return(false);
      if(candDir < 0 && zd >= InpBlockContraDeltaZ && c3 > 0.0)
         return(false);
     }
   return(true);
  }

//+------------------------------------------------------------------+
bool IsNewsBlackout()
  {
   if(!InpUseExternalFiles || ArraySize(gNewsEvents) == 0)
      return(false);

   datetime nowUtc = TimeCurrent() - InpExternalUtcOffsetH * 3600;
   string base = SymbolInfoString(_Symbol, SYMBOL_CURRENCY_BASE);
   string prof = SymbolInfoString(_Symbol, SYMBOL_CURRENCY_PROFIT);

   for(int i = 0; i < ArraySize(gNewsEvents); i++)
     {
      if(gNewsEvents[i].impact < 3) continue;
      if(gNewsEvents[i].currency != base && gNewsEvents[i].currency != prof && gNewsEvents[i].currency != "ALL")
         continue;
      long diff = (long)(nowUtc - gNewsEvents[i].timeUtc);
      if(diff >= -InpNewsBlockBeforeMin * 60 && diff <= InpNewsBlockAfterMin * 60)
         return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
void GetExternalContext(int &bias, int &regime)
  {
   bias = 0; regime = 0;
   int total = ArraySize(gBiasRows);
   if(!InpUseExternalFiles || total == 0)
      return;

   datetime nowUtc = TimeCurrent() - InpExternalUtcOffsetH * 3600;
   if(gBiasCursor >= total || (gBiasCursor > 0 && gBiasRows[gBiasCursor].timeUtc > nowUtc))
      gBiasCursor = 0;

   while(gBiasCursor + 1 < total && gBiasRows[gBiasCursor + 1].timeUtc <= nowUtc)
      gBiasCursor++;

   if(gBiasRows[gBiasCursor].timeUtc <= nowUtc)
     {
      bias   = gBiasRows[gBiasCursor].bias;
      regime = gBiasRows[gBiasCursor].regime;
     }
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
      dayStamp       = today;
      dayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
      basketsToday   = 0;
      dayBlocked     = false;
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
bool InSession()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   if(InpUseFridayClose && t.day_of_week == FRIDAY && t.hour >= InpFridayCloseHour)
      return(false);
   if(t.day_of_week == SATURDAY || t.day_of_week == SUNDAY)
      return(false);
   if(InpSkipHours != "")
     {
      string parts[];
      int cnt = StringSplit(InpSkipHours, ',', parts);
      for(int i = 0; i < cnt; i++)
        {
         StringTrimLeft(parts[i]);
         StringTrimRight(parts[i]);
         if(parts[i] != "" && (int)StringToInteger(parts[i]) == t.hour)
            return(false);
        }
     }
   if(!InpUseSession)
      return(true);
   if(InpSessionStartHour <= InpSessionEndHour)
      return(t.hour >= InpSessionStartHour && t.hour < InpSessionEndHour);
   return(t.hour >= InpSessionStartHour || t.hour < InpSessionEndHour);
  }

//+------------------------------------------------------------------+
bool SpreadOK(double atr)
  {
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double spPrice = ask - bid;
   double spPts = (_Point > 0.0) ? spPrice / _Point : 0.0;
   if(InpMaxSpreadPoints > 0 && spPts > InpMaxSpreadPoints)
      return(false);
   if(atr > 0.0 && InpMaxSpreadATR > 0.0 && (spPrice / atr) > InpMaxSpreadATR)
      return(false);
   return(true);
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
void InitJournal()
  {
   if(!InpJournal)
      return;
   string tag = (InpJournalTag == "") ? "" : "_" + InpJournalTag;
   string fname = StringFormat("MicroProfileFVG_%s_%I64d%s.csv", _Symbol, InpMagic, tag);
   journal = FileOpen(fname, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(journal != INVALID_HANDLE)
     {
      FileWrite(journal, "time", "position_id", "deal", "entry", "type", "volume",
                "price", "profit", "commission", "swap", "comment");
      FileFlush(journal);
     }
   string dname = StringFormat("MicroProfileFVG_Diag_%s_%I64d%s.csv", _Symbol, InpMagic, tag);
   diagLog = FileOpen(dname, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(diagLog != INVALID_HANDLE)
     {
      FileWrite(diagLog, "entry_time", "exit_time", "hour", "dir", "legs", "hold_min",
                "net_profit", "exit_reason", "entry_zPrice", "entry_zVol", "entry_macro_z",
                "entry_atr_pts", "entry_zone_atr_pts", "entry_spread_pts", "entry_h1_er",
                "entry_h1_drift", "ext_bias", "ext_regime", "exit_zPrice", "exit_zVol");
      FileFlush(diagLog);
     }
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
   if(HistoryDealGetInteger(trans.deal, DEAL_MAGIC) != InpMagic)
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
void UpdatePanel()
  {
   string fvgStr = (InpFvgMode == FVG_NONE) ? "NONE"
                   : (InpFvgMode == FVG_MAGNET) ? "MAGNET"
                   : (InpFvgMode == FVG_CONFLUENCE) ? "CONFLUENCE" : "CONFIRM";
   string knfStr = (InpKnifeMode == KNIFE_HARD_STOP) ? "HARD_SL"
                   : (InpKnifeMode == KNIFE_LOCK_OVERWEIGHT) ? "LOCK_OVER" : "LOCK_OFFSET";

   Comment(StringFormat(
      "MicroProfileFVG [%s] FVG=%s KNIFE=%s\n"
      "zPrice=%.2f sigma | zVol=%.2f | POC=%.5f VAH=%.5f VAL=%.5f\n"
      "BasketDir=%d | Locks=%d | Today=%d/%d | Blocked=%s",
      EnumToString(gExecTF), fvgStr, knfStr,
      gMicroProf.zPrice, gLastZVol, gMicroProf.poc, gMicroProf.vah, gMicroProf.val,
      basketDir, locksUsedInBasket, basketsToday, InpMaxTradesPerDay,
      dayBlocked ? "YES" : "NO"));
  }
//+------------------------------------------------------------------+
