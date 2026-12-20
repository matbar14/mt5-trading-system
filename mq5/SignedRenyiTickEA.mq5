//+------------------------------------------------------------------+
//|                                           SignedRenyiTickEA.mq5  |
//|   Multi-Instrument Real-Tick Research & Trading Engine           |
//|   Couples Flow-Weighted Signed Renyi (H0.5_w + D0.5_w + Hawkes)  |
//|   with Intra-Bar Tick-Burst Breakout (M5 vs M15 comparison).     |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Scale-free Flow-Weighted Signed Renyi + Tick-Burst Breakout (M5 & M15, Auto 24/7 Crypto)"
#property strict

#include <Trade\Trade.mqh>

enum ENUM_SRT_ENTRY
  {
   SRT_BAR_ONLY     = 0, // Только по закрытию бара (без тикового триггера)
   SRT_TICK_ONLY    = 1, // Только внутрибарный тиковый бурст через пробой
   SRT_TICK_AND_BAR = 2  // Тиковый бурст + закрытие импульсного бара (канон ISF2)
  };

enum ENUM_SRT_GATE
  {
   SRT_GATE_OFF              = 0, // Без фильтра Реньи (контрольный пробой)
   SRT_GATE_CLOSED_SR05      = 1, // Закрытый бар: H0.5_w<=Max + D0.5_w + Hawkes
   SRT_GATE_LIVE_SR05        = 2, // Живой тик: W25 H0.5_w<=Max + D0.5_w + Hawkes
   SRT_GATE_UNSPENT_IGNITION = 3, // Невыгоревший W25 + быстрый вектор D0.5(W7) + Hawkes
   SRT_GATE_ANTI_EXHAUST     = 4  // Чистый термодинамический анти-излёт: Hawkes ШТИЛЬ + отсев истощённого W25
  };

enum ENUM_SRT_EXIT
  {
   SRT_EXIT_STAGE_TRAIL = 0, // Каскадный ATR-трейл + фикс 50% (геометрия ISF2 без переворота)
   SRT_EXIT_FIX50_ST    = 1, // Фикс 50% на +1R + БУ + остаток по SuperTrend
   SRT_EXIT_PURE_ST     = 2, // Полный объём по SuperTrend (без раннего БУ)
   SRT_EXIT_FIX40_ST    = 3  // Фикс 40% на +1.5R БЕЗ удушения в БУ + остаток по SuperTrend
  };

input group           "=== Timeframe & Entry Architecture ==="
input ENUM_TIMEFRAMES InpTF              = PERIOD_M15;          // Рабочий ТФ структуры (M5 или M15)
input ENUM_SRT_ENTRY  InpEntryMode       = SRT_TICK_AND_BAR;    // Режим триггера входа
input ENUM_SRT_GATE   InpRenyiGate       = SRT_GATE_LIVE_SR05;  // Режим фильтра Signed Renyi
input ENUM_SRT_EXIT   InpExitMode        = SRT_EXIT_STAGE_TRAIL;// Режим сопровождения позиции

input group           "=== Tick-Burst & Breakout (Scale-Free) ==="
input int             InpBreakoutBars    = 10;     // Диапазон пробоя N закрытых баров InpTF
input int             InpTickWindowMs    = 1000;   // Окно тикового бурста, мс
input double          InpTickMoveM5ATR   = 0.85;   // Сдвиг цены за окно бурста в единицах ATR(M5)!
input int             InpTickMinTicks    = 3;      // Мин. число тиков в окне бурста
input int             InpVolLookback     = 40;     // Окно логнормального z-score тикового объёма
input double          InpMinImpulseVolZ  = 1.50;   // Мин. zVol для входа по закрытию бара

input group           "=== Flow-Weighted Signed Renyi & Hawkes ==="
input int             InpATRPeriod       = 14;     // Период Wilder ATR
input int             InpPEWindow        = 25;     // Окно ординальных паттернов
input double          InpAlpha           = 0.50;   // Порядок Реньи alpha
input double          InpMaxRenyiH       = 0.92;   // Макс. взвешенная энтропия H0.5_w
input double          InpMinSignedD      = 0.12;   // Мин. поляризация вектора D0.5_w в сторону входа
input double          InpMinNormVar      = 0.35;   // Мин. нормированная дисперсия Var(dC/ATR) (0=выкл)
input int             InpMaxHawkesI      = 12;     // Макс. Hawkes I за 48xM5 (0 = выкл фильтр шторма)
input int             InpHawkesWindow    = 48;     // Окно Hawkes M5 баров (48 = 4ч)
input double          InpHawkesSig       = 2.0;    // Порог крупного бара M5 (x сезонного среднего)

input group           "=== Exit & Risk Management ==="
input double          InpRiskPercent     = 0.80;   // Риск на сделку, % баланса
input double          InpTrailATR        = 1.60;   // Начальный стоп / трейл в ATR(InpTF)
input double          InpPartialTP_ATR   = 1.80;   // Частичный фикс (StageTrail) в ATR (0=выкл)
input double          InpPartialPct      = 50.0;   // % объёма для частичной фиксации
input double          InpAccelProfitATR  = 1.50;   // Прибыль в ATR для подтяжки Stage-2
input double          InpTightTrailATR   = 0.65;   // Трейл Stage-2 в ATR
input double          InpBigProfitATR    = 2.60;   // Прибыль в ATR для Stage-3
input double          InpSuperTightATR   = 0.40;   // Трейл Stage-3 в ATR
input double          InpSTMult          = 3.50;   // Множитель SuperTrend (для EXIT_FIX50_ST)
input double          InpMaxSpreadATR    = 0.30;   // Макс. спред / ATR(InpTF)
input double          InpMaxDailyLossPct = 3.0;    // Дневной лимит убытка, % (0=выкл)
input int             InpCooldownMinutes = 10;     // Пауза после серии из 2 стопов подряд, мин

input group           "=== Session (Auto 24/7 for BTC/Crypto) ==="
input bool            InpAutoCrypto247   = true;   // Авто 24/7 для BTC/ETH/крипты
input bool            InpUseSession      = true;   // Сессионный фильтр для FX/Металлов
input int             InpSessionStartMsk = 12;     // Старт сессии MSK
input int             InpSessionEndMsk   = 20;     // Конец сессии MSK (не вкл.)
input int             InpServerGmtWinter = 2;      // GMT оффсет сервера зимой
input int             InpServerGmtSummer = 3;      // GMT оффсет сервера летом (US DST)
input bool            InpCloseOutSession = true;   // Закрывать вне сессии (только не-24/7)

input group           "=== Execution ==="
input long            InpMagic           = 20261225;
input int             InpSlippagePoints  = 20;

CTrade   trade;

// --- O(1) circular tick ring buffer ---
#define TKRING 256
long     gTkMsc[TKRING];
double   gTkBid[TKRING];
int      gTkHead  = 0;
int      gTkCount = 0;

// --- Cached bar & regime state (updated ONLY on new bar!) ---
datetime gLastTFBar   = 0;
datetime gLastM5Bar   = 0;
double   gATR_TF      = 0.0;
double   gATR_M5      = 0.0;
double   gHighLvl     = 0.0;
double   gLowLvl      = 0.0;
bool     gArmUp       = true;
bool     gArmDn       = true;

// Precomputed closed-bar Flow-Renyi state + base sums for O(1) live intra-bar evaluation
double   gClosedH05W  = 1.0;
double   gClosedD05W  = 0.0;
double   gClosedVar   = 0.0;
int      gSTDir       = 0;
double   gSTBand      = 0.0;
double   gBaseSumW[6];         // weighted pattern sums of last (W-3) closed triplets
double   gFastBaseSumW[6];     // weighted pattern sums of last 4 closed triplets (for W=7 fast live vector!)
double   gPrevC1      = 0.0;   // close of shift 1
double   gPrevC2      = 0.0;   // close of shift 2
double   gEmaVol      = 1.0;   // EMA50 of tick_volume on closed bars
double   gClosedVolZ  = 0.0;
int      gClosedBrk   = 0;     // +1/-1 if bar 1 closed beyond prior N-bar range

// --- Hawkes M5 seasonal state ---
const int HAWKES_SEED = 5760;
double   gTodMean[24];
bool     gTodSeeded   = false;
double   gHawkesI     = 0.0;
bool     gHawkesValid = false;

// --- Position & risk tracking ---
ulong    gPosTicket   = 0;
int      gPosDir      = 0;
double   gPosEntry    = 0.0;
double   gPosRDist    = 0.0;
double   gBestPrice   = 0.0;
bool     gPartialDone = false;
int      gLossStreak  = 0;
datetime gCooldownEnd = 0;
datetime gDayStamp    = 0;
double   gDayStartEq  = 0.0;
bool     gDayBlocked  = false;
bool     gIs247       = false;

//+------------------------------------------------------------------+
bool DetectCrypto247()
  {
   if(!InpAutoCrypto247) return(false);
   string s = _Symbol;
   StringToUpper(s);
   if(StringFind(s, "BTC") == 0 || StringFind(s, "ETH") == 0 || StringFind(s, "SOL") == 0 ||
      StringFind(s, "XRP") == 0 || StringFind(s, "BNB") == 0 || StringFind(s, "DOGE") == 0 ||
      StringFind(s, "LTC") == 0 || StringFind(s, "ADA") == 0 || StringFind(s, "TON") == 0)
      return(true);
   return(false);
  }

//+------------------------------------------------------------------+
bool IsUsDst(datetime srvTime)
  {
   MqlDateTime dt;
   TimeToStruct(srvTime, dt);
   if(dt.mon < 3 || dt.mon > 11) return(false);
   if(dt.mon > 3 && dt.mon < 11) return(true);
   // Second Sunday in March / First Sunday in November
   int prevSun = dt.day - dt.day_of_week;
   if(dt.mon == 3) return(prevSun >= 8);
   return(prevSun < 1);
  }

//+------------------------------------------------------------------+
bool InSessionNow(datetime srvTime)
  {
   if(gIs247 || !InpUseSession) return(true);
   MqlDateTime dt;
   TimeToStruct(srvTime, dt);
   if(dt.day_of_week == 0 || dt.day_of_week == 6) return(false);
   int srvGmt = IsUsDst(srvTime) ? InpServerGmtSummer : InpServerGmtWinter;
   int mskHr  = (dt.hour + (3 - srvGmt) + 24) % 24;
   if(InpSessionStartMsk <= InpSessionEndMsk)
      return(mskHr >= InpSessionStartMsk && mskHr < InpSessionEndMsk);
   return(mskHr >= InpSessionStartMsk || mskHr < InpSessionEndMsk);
  }

//+------------------------------------------------------------------+
int TripletPat(double a, double b, double c)
  {
   if(a <= b)
     {
      if(b <= c)      return(0);
      else if(a <= c) return(1);
      else            return(4);
     }
   if(a <= c)         return(2);
   else if(b <= c)    return(3);
   return(5);
  }

//+------------------------------------------------------------------+
void EvalRenyiFromSums(const double &sumW[], double &outH05, double &outD05)
  {
   double tot = 0.0;
   for(int m = 0; m < 6; m++) tot += sumW[m];
   if(tot <= 1e-12) { outH05 = 1.0; outD05 = 0.0; return; }

   double pw[6], sq[6];
   double sumPow = 0.0, hShan = 0.0;
   bool isShan = (MathAbs(InpAlpha - 1.0) < 1e-6);
   for(int m = 0; m < 6; m++)
     {
      pw[m] = sumW[m] / tot;
      sq[m] = (pw[m] > 0.0) ? MathSqrt(pw[m]) : 0.0;
      if(pw[m] > 1e-12)
        {
         hShan -= pw[m] * MathLog(pw[m]);
         if(!isShan) sumPow += MathPow(pw[m], InpAlpha);
        }
     }
   double hMax = MathLog(6.0);
   outH05 = isShan ? (hShan / hMax) : (MathLog(MathMax(1e-12, sumPow)) / (1.0 - InpAlpha)) / hMax;

   int mp[3] = {0, 2, 1};
   int mm[3] = {5, 4, 3};
   double d = 0.0;
   for(int q = 0; q < 3; q++)
     {
      double diff = pw[mp[q]] - pw[mm[q]];
      double sgn  = (diff > 0.0) ? 1.0 : ((diff < 0.0) ? -1.0 : 0.0);
      double ds   = sq[mp[q]] - sq[mm[q]];
      d += sgn * ds * ds;
     }
   outD05 = d;
  }

//+------------------------------------------------------------------+
// O(1) live intra-bar Flow-Weighted Signed Renyi at current Bid!
void EvalLiveRenyi(double bidNow, double &outLiveH05, double &outLiveD05)
  {
   if(gPrevC1 <= 0.0 || gPrevC2 <= 0.0 || gATR_TF <= 0.0)
     {
      outLiveH05 = gClosedH05W;
      outLiveD05 = gClosedD05W;
      return;
     }
   double tmp[6];
   for(int m = 0; m < 6; m++) tmp[m] = gBaseSumW[m];

   int pNow = TripletPat(gPrevC2, gPrevC1, bidNow);
   double tv0  = MathMax((double)iVolume(_Symbol, InpTF, 0), 1.0);
   double vRel = MathMax(0.2, MathMin(5.0, tv0 / MathMax(gEmaVol, 1.0)));
   double amp  = (MathAbs(bidNow - gPrevC1) + MathAbs(gPrevC1 - gPrevC2)) / MathMax(gATR_TF, _Point);
   tmp[pNow]  += amp * vRel + 1e-6;

   EvalRenyiFromSums(tmp, outLiveH05, outLiveD05);
  }

//+------------------------------------------------------------------+
// O(1) fast 7-bar (5-triplet) live intra-bar Signed Renyi vector at breakout tick!
void EvalFastLiveRenyi(double bidNow, double &outFastH05, double &outFastD05)
  {
   if(gPrevC1 <= 0.0 || gPrevC2 <= 0.0 || gATR_TF <= 0.0)
     {
      outFastH05 = 1.0;
      outFastD05 = 0.0;
      return;
     }
   double tmp[6];
   for(int m = 0; m < 6; m++) tmp[m] = gFastBaseSumW[m];

   int pNow = TripletPat(gPrevC2, gPrevC1, bidNow);
   double tv0  = MathMax((double)iVolume(_Symbol, InpTF, 0), 1.0);
   double vRel = MathMax(0.2, MathMin(5.0, tv0 / MathMax(gEmaVol, 1.0)));
   double amp  = (MathAbs(bidNow - gPrevC1) + MathAbs(gPrevC1 - gPrevC2)) / MathMax(gATR_TF, _Point);
   tmp[pNow]  += amp * vRel + 1e-6;

   EvalRenyiFromSums(tmp, outFastH05, outFastD05);
  }

//+------------------------------------------------------------------+
void FoldTod(datetime t, double absRet)
  {
   MqlDateTime d;
   TimeToStruct(t, d);
   int h = d.hour;
   if(gTodMean[h] <= 0.0) gTodMean[h] = absRet;
   else                   gTodMean[h] = gTodMean[h] * 0.99 + absRet * 0.01;
  }

//+------------------------------------------------------------------+
void UpdateM5Stats()
  {
   datetime b5 = iTime(_Symbol, PERIOD_M5, 1);
   if(b5 == 0 || b5 == gLastM5Bar) return;

   // Wilder ATR(14) on M5 + Hawkes seasonal profile
   int need = (!gTodSeeded) ? MathMax(HAWKES_SEED, InpHawkesWindow + 60) : MathMax(InpHawkesWindow + 60, 120);
   MqlRates r5[];
   ArraySetAsSeries(r5, false);
   int n = CopyRates(_Symbol, PERIOD_M5, 1, need, r5);
   if(n < InpHawkesWindow + 5) return;

   if(!gTodSeeded)
     {
      ArrayInitialize(gTodMean, 0.0);
      for(int i = 1; i < n; i++)
         FoldTod(r5[i].time, MathAbs(r5[i].close - r5[i - 1].close));
      gTodSeeded = true;
     }
   else
     {
      for(int i = 1; i < n; i++)
         if(r5[i].time > gLastM5Bar)
            FoldTod(r5[i].time, MathAbs(r5[i].close - r5[i - 1].close));
     }
   gLastM5Bar = b5;

   // M5 Wilder ATR over tail 80 bars
   int s0 = MathMax(0, n - 80);
   double atr5 = 0.0, trSum = 0.0;
   for(int i = s0; i < n; i++)
     {
      double pc = (i > 0) ? r5[i - 1].close : r5[i].open;
      double tr = MathMax(r5[i].high - r5[i].low, MathMax(MathAbs(r5[i].high - pc), MathAbs(r5[i].low - pc)));
      int k = i - s0;
      if(k < InpATRPeriod) { trSum += tr; atr5 = trSum / (double)(k + 1); }
      else                 atr5 = (atr5 * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;
     }
   gATR_M5 = atr5;

   int cnt = 0, valid = 0;
   for(int i = n - InpHawkesWindow; i < n; i++)
     {
      if(i < 1) continue;
      MqlDateTime d;
      TimeToStruct(r5[i].time, d);
      double sk = gTodMean[d.hour];
      if(sk <= 0.0) continue;
      valid++;
      if(MathAbs(r5[i].close - r5[i - 1].close) / sk >= InpHawkesSig) cnt++;
     }
   gHawkesI     = (double)cnt;
   gHawkesValid = (valid >= (InpHawkesWindow * 3) / 4);
  }

//+------------------------------------------------------------------+
void UpdateWorkingTFBar()
  {
   int need = MathMax(260, InpPEWindow + InpATRPeriod + InpVolLookback + InpBreakoutBars + 40);
   MqlRates r[];
   ArraySetAsSeries(r, false); // r[n-1] = latest CLOSED bar (shift 1)
   int n = CopyRates(_Symbol, InpTF, 1, need, r);
   if(n < InpPEWindow + InpBreakoutBars + 20) return;

   double atr[];
   ArrayResize(atr, n);
   double trSum = 0.0, upper = 0.0, lower = 0.0;
   int    dir   = 1;
   double emaV  = MathMax((double)r[0].tick_volume, 1.0);
   double aV    = 2.0 / 51.0;

   for(int i = 0; i < n; i++)
     {
      double pc = (i > 0) ? r[i - 1].close : r[i].open;
      double tr = MathMax(r[i].high - r[i].low, MathMax(MathAbs(r[i].high - pc), MathAbs(r[i].low - pc)));
      if(i < InpATRPeriod) { trSum += tr; atr[i] = trSum / (double)(i + 1); }
      else                 atr[i] = (atr[i - 1] * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;

      double tv = MathMax((double)r[i].tick_volume, 1.0);
      emaV = (i == 0) ? tv : (emaV * (1.0 - aV) + tv * aV);

      double hl   = 0.5 * (r[i].high + r[i].low);
      double rawU = hl + InpSTMult * atr[i];
      double rawL = hl - InpSTMult * atr[i];
      if(i < InpATRPeriod)
        {
         upper = rawU; lower = rawL;
         dir   = (r[i].close >= hl) ? 1 : -1;
         continue;
        }
      double prevU = upper, prevL = lower;
      int    prevD = dir;
      upper = (r[i - 1].close <= prevU) ? MathMin(rawU, prevU) : rawU;
      lower = (r[i - 1].close >= prevL) ? MathMax(rawL, prevL) : rawL;
      if(prevD == 1 && r[i].close < lower)       dir = -1;
      else if(prevD == -1 && r[i].close > upper) dir = 1;
     }

   int last = n - 1; // shift 1 closed bar
   gATR_TF  = atr[last];
   gSTDir   = dir;
   gSTBand  = (dir > 0) ? lower : upper;
   gEmaVol  = emaV;
   gPrevC1  = r[last].close;
   gPrevC2  = r[last - 1].close;

   // Breakout box for NEXT (current forming) bar: last InpBreakoutBars closed bars [last-B+1 .. last]
   double hi = r[last].high, lo = r[last].low;
   for(int k = last - InpBreakoutBars + 1; k < last; k++)
     {
      if(r[k].high > hi) hi = r[k].high;
      if(r[k].low  < lo) lo = r[k].low;
     }
   gHighLvl = hi;
   gLowLvl  = lo;

   // Did bar `last` itself close beyond the PRIOR InpBreakoutBars box [last-B .. last-1]?
   double pHi = r[last - 1].high, pLo = r[last - 1].low;
   for(int k = last - InpBreakoutBars; k < last - 1; k++)
     {
      if(r[k].high > pHi) pHi = r[k].high;
      if(r[k].low  < pLo) pLo = r[k].low;
     }
   gClosedBrk = (r[last].close > pHi) ? 1 : ((r[last].close < pLo) ? -1 : 0);

   // Log-normal tick volume z-score of bar `last` against [last-InpVolLookback .. last-1]
   double sLV = 0.0, sLV2 = 0.0;
   for(int k = last - InpVolLookback; k < last; k++)
     {
      double lv = MathLog(MathMax((double)r[k].tick_volume, 1.0));
      sLV  += lv;
      sLV2 += lv * lv;
     }
   double muLV = sLV / (double)InpVolLookback;
   double sdLV = MathSqrt(MathMax(1e-9, sLV2 / (double)InpVolLookback - muLV * muLV));
   gClosedVolZ = (MathLog(MathMax((double)r[last].tick_volume, 1.0)) - muLV) / sdLV;

   // Flow-weighted ordinal sums on closed window ending at `last` (nTrip = InpPEWindow - 2)
   int nTrip = InpPEWindow - 2;
   int firstTrip = last - nTrip + 1;
   double fullSumW[6];
   ArrayInitialize(fullSumW, 0.0);
   ArrayInitialize(gBaseSumW, 0.0);
   ArrayInitialize(gFastBaseSumW, 0.0);

   // Rebuild local emaV for exact causal weights across the window
   double locEma = MathMax((double)r[0].tick_volume, 1.0);
   for(int i = 0; i <= last; i++)
     {
      double tv = MathMax((double)r[i].tick_volume, 1.0);
      locEma = (i == 0) ? tv : (locEma * (1.0 - aV) + tv * aV);
      if(i < firstTrip) continue;
      int p = TripletPat(r[i - 2].close, r[i - 1].close, r[i].close);
      double vRel = MathMax(0.2, MathMin(5.0, tv / MathMax(locEma, 1.0)));
      double amp  = (MathAbs(r[i].close - r[i - 1].close) + MathAbs(r[i - 1].close - r[i - 2].close))
                    / MathMax(atr[i], _Point);
      double wk   = amp * vRel + 1e-6;
      fullSumW[p] += wk;
      // gBaseSumW keeps the newest (nTrip - 1) closed triplets [firstTrip+1 .. last] for O(1) live bar 0!
      if(i >= firstTrip + 1)
         gBaseSumW[p] += wk;
      // gFastBaseSumW keeps the newest 4 closed triplets [last-3 .. last] -> +1 live = 5 triplets (7 bars)
      if(i >= last - 3)
         gFastBaseSumW[p] += wk;
     }

   EvalRenyiFromSums(fullSumW, gClosedH05W, gClosedD05W);

   // Normalized return variance over InpPEWindow
   int nRets = InpPEWindow - 1;
   double sR = 0.0, sR2 = 0.0;
   for(int i = last - nRets + 1; i <= last; i++)
     {
      double rt = (r[i].close - r[i - 1].close) / MathMax(atr[i], _Point);
      sR  += rt;
      sR2 += rt * rt;
     }
   double muR = sR / (double)nRets;
   gClosedVar = MathMax(0.0, sR2 / (double)nRets - muR * muR);
  }

//+------------------------------------------------------------------+
void PushTickRing(long msc, double bid)
  {
   gTkMsc[gTkHead] = msc;
   gTkBid[gTkHead] = bid;
   gTkHead = (gTkHead + 1) & (TKRING - 1);
   if(gTkCount < TKRING) gTkCount++;
  }

//+------------------------------------------------------------------+
int EvalTickBurst()
  {
   double yard = (gATR_M5 > 0.0) ? gATR_M5 : gATR_TF;
   if(gTkCount < InpTickMinTicks || yard <= 0.0) return(0);

   int newest = (gTkHead - 1 + TKRING) & (TKRING - 1);
   long nowMsc = gTkMsc[newest];
   double bidNow = gTkBid[newest];

   int steps = 0;
   int oldest = newest;
   while(steps < gTkCount - 1)
     {
      int prev = (oldest - 1 + TKRING) & (TKRING - 1);
      if(nowMsc - gTkMsc[prev] > (long)InpTickWindowMs) break;
      oldest = prev;
      steps++;
     }
   if(steps + 1 < InpTickMinTicks) return(0);

   double move = bidNow - gTkBid[oldest];
   double thr  = yard * InpTickMoveM5ATR;
   if(move >=  thr) return(1);
   if(move <= -thr) return(-1);
   return(0);
  }

//+------------------------------------------------------------------+
bool PassRenyiGate(int dir, bool isLiveTick, double bidNow)
  {
   if(InpRenyiGate == SRT_GATE_OFF) return(true);

   if(InpMaxHawkesI > 0 && gHawkesValid && gHawkesI >= (double)InpMaxHawkesI)
      return(false);

   if(InpRenyiGate == SRT_GATE_ANTI_EXHAUST)
     {
      // Pure anti-climax: block breakouts when 25-bar window ALREADY spent energy in `dir`
      if(gClosedH05W <= InpMaxRenyiH && dir * gClosedD05W >= InpMinSignedD)
         return(false);
      return(true);
     }

   if(InpRenyiGate == SRT_GATE_UNSPENT_IGNITION)
     {
      // 1) Reject climax/exhausted breakouts where 25-bar entropy is ALREADY spent (H0.5_w <= InpMaxRenyiH)
      //    in the same direction! Breakouts need unspent equilibrium/compression potential!
      if(gClosedH05W <= InpMaxRenyiH && dir * gClosedD05W >= 0.12)
         return(false);
      // 2) Require immediate fast 7-bar Signed Renyi polarization in the breakout direction!
      double fH = 1.0, fD = 0.0;
      double evalPrice = isLiveTick ? bidNow : gPrevC1;
      EvalFastLiveRenyi(evalPrice, fH, fD);
      if(dir > 0 && fD <  InpMinSignedD) return(false);
      if(dir < 0 && fD > -InpMinSignedD) return(false);
      return(true);
     }

   if(InpMinNormVar > 0.0 && gClosedVar < InpMinNormVar)
      return(false);

   double h05 = gClosedH05W;
   double d05 = gClosedD05W;
   if(InpRenyiGate == SRT_GATE_LIVE_SR05 && isLiveTick)
      EvalLiveRenyi(bidNow, h05, d05);

   if(h05 > InpMaxRenyiH) return(false);
   if(dir > 0 && d05 <  InpMinSignedD) return(false);
   if(dir < 0 && d05 > -InpMinSignedD) return(false);
   return(true);
  }

//+------------------------------------------------------------------+
double CalcRiskLot(double stopDistPrice)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0.0) stepLot = 0.01;

   double tickSz  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tickVal <= 0.0) tickVal = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSz <= 0.0 || tickVal <= 0.0 || stopDistPrice <= 0.0) return(0.0);

   double riskUsd = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0);
   double perLot  = (stopDistPrice / tickSz) * tickVal;
   if(perLot <= 0.0) return(0.0);

   double raw = MathFloor((riskUsd / perLot) / stepLot) * stepLot;
   if(raw < minLot) return(minLot);
   return(MathMin(maxLot, NormalizeDouble(raw, 2)));
  }

//+------------------------------------------------------------------+
bool FindOpenPosition(ulong &outTk, int &outDir, double &outOpen, double &outVol, double &outSL)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      outTk   = tk;
      outDir  = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
      outOpen = PositionGetDouble(POSITION_PRICE_OPEN);
      outVol  = PositionGetDouble(POSITION_VOLUME);
      outSL   = PositionGetDouble(POSITION_SL);
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
void OpenTrade(int dir, string tag)
  {
   if(gATR_TF <= _Point) return;
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double sp  = ask - bid;
   if(InpMaxSpreadATR > 0.0 && sp > gATR_TF * InpMaxSpreadATR) return;

   double slDist = MathMax(gATR_TF * InpTrailATR, sp * 2.5);
   double lot    = CalcRiskLot(slDist);
   if(lot <= 0.0) return;

   double entry = (dir > 0) ? ask : bid;
   double sl    = NormalizeDouble((dir > 0) ? (entry - slDist) : (entry + slDist), _Digits);

   bool ok = (dir > 0) ? trade.Buy(lot, _Symbol, 0.0, sl, 0.0, tag)
                       : trade.Sell(lot, _Symbol, 0.0, sl, 0.0, tag);
   uint rc = trade.ResultRetcode();
   if(ok && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_DONE_PARTIAL))
     {
      ulong tk = 0; int d = 0; double op = 0, vl = 0, csl = 0;
      if(FindOpenPosition(tk, d, op, vl, csl))
        {
         gPosTicket   = tk;
         gPosDir      = d;
         gPosEntry    = op;
         gPosRDist    = slDist;
         gBestPrice   = (d > 0) ? bid : ask;
         gPartialDone = false;
        }
     }
  }

//+------------------------------------------------------------------+
void ManageOpenPosition()
  {
   ulong tk = 0; int dir = 0; double entry = 0, vol = 0, curSL = 0;
   if(!FindOpenPosition(tk, dir, entry, vol, curSL))
     {
      if(gPosTicket != 0)
        {
         // Inspect last closed deal profit to track consecutive-loss cooldown
         if(HistorySelect(TimeCurrent() - 86400, TimeCurrent() + 60))
           {
            for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
              {
               ulong dtk = HistoryDealGetTicket(i);
               if(dtk == 0) continue;
               if(HistoryDealGetInteger(dtk, DEAL_MAGIC) != InpMagic) continue;
               if(HistoryDealGetInteger(dtk, DEAL_ENTRY) != DEAL_ENTRY_OUT) continue;
               double pnl = HistoryDealGetDouble(dtk, DEAL_PROFIT)
                            + HistoryDealGetDouble(dtk, DEAL_COMMISSION)
                            + HistoryDealGetDouble(dtk, DEAL_SWAP);
               if(pnl < 0.0)
                 {
                  gLossStreak++;
                  if(gLossStreak >= 2 && InpCooldownMinutes > 0)
                    {
                     gCooldownEnd = TimeCurrent() + InpCooldownMinutes * 60;
                     gLossStreak  = 0;
                    }
                 }
               else gLossStreak = 0;
               break;
              }
           }
         gPosTicket = 0;
         gPosDir    = 0;
        }
      return;
     }

   gPosTicket = tk;
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double sp  = MathMax(0.0, ask - bid);

   if(dir > 0 && bid > gBestPrice) gBestPrice = bid;
   if(dir < 0 && ask < gBestPrice) gBestPrice = ask;

   double favMove = (dir > 0) ? (bid - entry) : (entry - ask);
   double minStop = MathMax((double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                            (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point + 2.0 * _Point;

   // --- Partial profit taking ---
   double partPct  = (InpExitMode == SRT_EXIT_PURE_ST) ? 0.0 : ((InpExitMode == SRT_EXIT_FIX40_ST) ? 40.0 : InpPartialPct);
   double partTrig = (InpExitMode == SRT_EXIT_STAGE_TRAIL) ? (InpPartialTP_ATR * gATR_TF)
                     : ((InpExitMode == SRT_EXIT_FIX40_ST) ? (1.5 * gPosRDist) : gPosRDist);
   if(!gPartialDone && partPct > 0.0 && partTrig > 0.0 && favMove >= partTrig)
     {
      double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
      double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
      if(stepLot <= 0.0) stepLot = 0.01;
      double closeVol = NormalizeDouble(MathFloor((vol * partPct / 100.0) / stepLot) * stepLot, 2);
      if(closeVol >= minLot && (vol - closeVol) >= minLot)
        {
         if(trade.PositionClosePartial(tk, closeVol, InpSlippagePoints))
            gPartialDone = true;
        }
      else
         gPartialDone = true; // min lot cannot be split; still activate BE / Stage-2
     }

   // --- Compute target trailing SL ---
   double newSL = curSL;
   if(InpExitMode == SRT_EXIT_STAGE_TRAIL)
     {
      double bestMove = (dir > 0) ? (gBestPrice - entry) : (entry - gBestPrice);
      double trMult   = InpTrailATR;
      if(InpSuperTightATR > 0.0 && bestMove >= InpBigProfitATR * gATR_TF)
         trMult = InpSuperTightATR;
      else if(InpTightTrailATR > 0.0 && bestMove >= InpAccelProfitATR * gATR_TF)
         trMult = InpTightTrailATR;

      double dist = MathMax(trMult * gATR_TF, sp * 2.5);
      newSL = (dir > 0) ? (gBestPrice - dist) : (gBestPrice + dist);
     }
   else
     {
      // EXIT_FIX50_ST (1) or EXIT_PURE_ST (2): SuperTrend trail (with BE only in mode 1)
      if(InpExitMode == SRT_EXIT_FIX50_ST && gPartialDone)
        {
         double beSL = (dir > 0) ? (entry + sp * 0.5) : (entry - sp * 0.5);
         if(dir > 0 && beSL > newSL) newSL = beSL;
         if(dir < 0 && (newSL <= 0.0 || beSL < newSL)) newSL = beSL;
        }
      if(dir > 0 && gSTDir > 0 && gSTBand > newSL)
         newSL = gSTBand;
      else if(dir < 0 && gSTDir < 0 && (gSTBand + sp) < newSL)
         newSL = gSTBand + sp;
     }

   newSL = NormalizeDouble(newSL, _Digits);
   double stepMin = MathMax(0.12 * gATR_TF, 3.0 * _Point);

   if(dir > 0 && newSL > curSL + stepMin && newSL < bid - minStop)
      trade.PositionModify(tk, newSL, 0.0);
   else if(dir < 0 && (curSL <= 0.0 || newSL < curSL - stepMin) && newSL > ask + minStop)
      trade.PositionModify(tk, newSL, 0.0);
  }

//+------------------------------------------------------------------+
void CheckDailyReset(datetime now)
  {
   MqlDateTime dt;
   TimeToStruct(now, dt);
   dt.hour = 0; dt.min = 0; dt.sec = 0;
   datetime day0 = StructToTime(dt);
   if(day0 != gDayStamp)
     {
      gDayStamp   = day0;
      gDayStartEq = AccountInfoDouble(ACCOUNT_EQUITY);
      gDayBlocked = false;
     }
   if(!gDayBlocked && InpMaxDailyLossPct > 0.0 && gDayStartEq > 0.0)
     {
      double eq = AccountInfoDouble(ACCOUNT_EQUITY);
      if((gDayStartEq - eq) / gDayStartEq * 100.0 >= InpMaxDailyLossPct)
         gDayBlocked = true;
     }
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpATRPeriod < 2 || InpPEWindow < 6 || InpBreakoutBars < 2)
      return(INIT_PARAMETERS_INCORRECT);

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);

   gIs247      = DetectCrypto247();
   gTodSeeded  = false;
   gLastM5Bar  = 0;
   gLastTFBar  = 0;
   gTkHead     = 0;
   gTkCount    = 0;
   ArrayInitialize(gTodMean, 0.0);
   ArrayInitialize(gBaseSumW, 0.0);

   UpdateM5Stats();
   UpdateWorkingTFBar();
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   datetime now = TimeCurrent();
   CheckDailyReset(now);
   UpdateM5Stats();

   bool inSess = InSessionNow(now);
   if((gDayBlocked || (!gIs247 && InpCloseOutSession && !inSess)) && gPosTicket != 0)
     {
      ulong tk = 0; int d = 0; double op = 0, vl = 0, sl = 0;
      if(FindOpenPosition(tk, d, op, vl, sl))
         trade.PositionClose(tk, InpSlippagePoints);
      ManageOpenPosition();
      return;
     }

   ManageOpenPosition();

   datetime tfBar = iTime(_Symbol, InpTF, 0);
   bool isNewBar  = (tfBar != 0 && tfBar != gLastTFBar);
   bool wasFirst  = (gLastTFBar == 0);
   if(isNewBar)
     {
      gLastTFBar = tfBar;
      UpdateWorkingTFBar();
     }

   if(gATR_TF <= _Point) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double sp  = ask - bid;
   PushTickRing(SymbolInfoInteger(_Symbol, SYMBOL_TIME_MSC), bid);

   // Re-arm breakout levels only when price retreats inside box
   double armBuf = gATR_TF * 0.10;
   if(gHighLvl > 0.0 && bid < gHighLvl - armBuf) gArmUp = true;
   if(gLowLvl  > 0.0 && bid > gLowLvl  + armBuf) gArmDn = true;

   if(gPosTicket != 0 || gDayBlocked || !inSess || now < gCooldownEnd)
      return;
   if(InpMaxSpreadATR > 0.0 && sp > gATR_TF * InpMaxSpreadATR)
      return;

   // --- 1. Intra-bar Tick-Burst Entry ---
   if(InpEntryMode == SRT_TICK_ONLY || InpEntryMode == SRT_TICK_AND_BAR)
     {
      int bDir = EvalTickBurst();
      int tSig = 0;
      if(bDir > 0 && gArmUp && gHighLvl > 0.0 && ask > gHighLvl) { tSig = 1;  gArmUp = false; }
      if(bDir < 0 && gArmDn && gLowLvl  > 0.0 && bid < gLowLvl)  { tSig = -1; gArmDn = false; }

      if(tSig != 0 && PassRenyiGate(tSig, true, bid))
        {
         OpenTrade(tSig, "SRT_TICK");
         return;
        }
     }

   // --- 2. Bar-Close Entry (on new bar only) ---
   if(!isNewBar || wasFirst) return;
   if(InpEntryMode == SRT_BAR_ONLY || InpEntryMode == SRT_TICK_AND_BAR)
     {
      int bSig = 0;
      if(InpEntryMode == SRT_BAR_ONLY && InpRenyiGate != SRT_GATE_OFF)
        {
         // Pure closed-bar Signed Renyi ignition + breakout or momentum close
         if(gClosedBrk != 0 && PassRenyiGate(gClosedBrk, false, bid))
            bSig = gClosedBrk;
        }
      else
        {
         // Canon scale-free volume-explosion breakout close
         if(gClosedBrk != 0 && gClosedVolZ >= InpMinImpulseVolZ && PassRenyiGate(gClosedBrk, false, bid))
            bSig = gClosedBrk;
        }
      if(bSig != 0)
         OpenTrade(bSig, "SRT_BAR");
     }
  }
//+------------------------------------------------------------------+
