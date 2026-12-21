//+------------------------------------------------------------------+
//|                                          ManualRenyiAdvisor.mq5  |
//|   Multi-Instrument Read-Only Predictive Manual Advisor v2.2      |
//|   - Flow-Weighted Renyi H_0.5 + Signed Vector D_0.5 (W25 & W10)  |
//|   - Causal EDE-Flow 15-State Conditional Drift & t-stat Engine   |
//|   - Calibrated Pre-Breakout Box Probability & Absorption Radar   |
//|   - Asymmetric Trap Filter + Real-Tick Burst + Quantile Cone     |
//|   Never opens trades automatically.                              |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "2.59"
#property description "Predictive manual advisor v2.58: Live ticking Binance BTC tape (open 1h Whale/Delta/Spot/Vol) + closed H1 reference"
#property strict

enum ENUM_SIGN_MODE
  {
   MODE_TREND_ONLY = 0, // Только по вектору неэффективности D_0.5 (Trend)
   MODE_DUAL_AUTO  = 1  // Двухрежимный: D_0.5 Trend + возврат на высокой H (Fade)
  };

input group "=== Flow-Weighted Renyi & Signed Vector ==="
input bool           InpAutoTFSettings   = true;           // Auto-tune M5 (4.5 / 0.90) vs M15+ (3.5 / 0.92)
input ENUM_SIGN_MODE InpSignMode         = MODE_DUAL_AUTO; // Режим определения стороны движения
input int            InpATRPeriod        = 14;             // ATR period (Wilder)
input double         InpSTMult           = 3.50;           // Manual SuperTrend ATR mult (if AutoTF=false)
input int            InpPEWindow         = 25;             // Ordinal window length (bars)
input double         InpAlpha            = 0.50;           // Renyi order alpha (0.50 = Hellinger/tail sensitive)
input double         InpHighUtilRenyi    = 0.92;           // Max flow-weighted H_alpha for Trend regime
input double         InpBaseShannon      = 0.92;           // Max unweighted H_1 Shannon fallback
input double         InpMinNormVar       = 0.47;           // Min normalized return variance Var(ret/ATR)
input double         InpMinSignedRenyi   = 0.14;           // Min |D_0.5| polarization in [-1..+1] for Trend side
input double         InpFadeMinRenyi     = 0.91;           // Min H_alpha for Equilibrium Stretch Fade
input double         InpFadeZStretch     = 1.80;           // Min |Close - EMA24| / ATR for Stretch Fade

input group "=== Causal E[R] Calibration & Risk Sizing ==="
input int            InpCalibBars        = 3500;           // Closed bars for causal E[R] self-calibration
input double         InpMinExpectedR     = 0.02;           // Min posterior E[R] (net of spread) to allow entry
input double         InpTier2ExpectedR   = 0.12;           // Posterior E[R] for Tier 2 (High Utility)
input double         InpBaseRiskPct      = 1.00;           // Target risk % in Tier 1 (Base Utility)
input double         InpTier2Mult        = 1.75;           // Risk multiplier in Tier 2 (High Utility)
input double         InpMaxSpreadATR     = 0.35;           // Warn/skip if Spread / ATR exceeds this ratio

input group "=== Session Filter (Auto 24/7 for BTC/Crypto) ==="
input bool           InpAutoCrypto247    = true;           // Auto 24/7 session (no FX hours/rollover) on BTC/Crypto
input bool           InpUseSession       = true;           // Active session gate for FX/Metals
input int            InpSessionStartHour = 7;              // Session start hour (Server / UTC)
input int            InpSessionEndHour   = 17;             // Session end hour (exclusive)
input int            InpFlattenHour      = 0;              // Optional EOD exit reminder hour (0 = hold by stop)
input bool           InpSkipRollover     = true;           // Skip 21:00..22:59 server hours on FX/Metals

input group "=== Visuals, Hawkes & Alerts ==="
input ENUM_BASE_CORNER InpCorner         = CORNER_LEFT_UPPER; // HUD corner
input int            InpOffsetX          = 10;             // Panel X offset
input int            InpOffsetY          = 94;             // Panel Y offset (94 clears One-Click buttons)
input int            InpHistoryBars      = 160;            // Bars of SuperTrend shelves & arrows to draw
input bool           InpDrawChartOverlay = true;           // Draw SuperTrend shelves, arrows & SL line
input bool           InpAlertSignals     = true;           // Popup alert on entry signal or EXIT warning
input bool           InpSoundAlert       = true;           // Play sound on alert
input bool           InpShowTechFooter   = false;          // Показывать тех. строку формул внизу панели
input bool           InpOneArrowAtATime    = true;         // Не спамить стрелками пока открыта позиция (1:1 с тестом)
input bool           InpDrawSuperTrend     = false;        // Рисовать линию SuperTrend (выкл. = чистый график)
input bool           InpDrawEntropyChannel = true;         // Рисовать Канал энтропии (EMA24 +/- BV14, цвет = H_0.5/D_0.5)
input double         InpEntropyChanMult    = 1.80;         // Ширина Канала энтропии в единицах BV14
input int            InpHawkesWindow     = 48;             // Hawkes intensity window, M5 bars (48 = 4h)
input double         InpHawkesSig        = 2.0;            // "Big" return threshold (x seasonal mean |dClose|)
input double         InpHawkesStorm      = 12.0;           // Intensity >= this => ШТОРМ regime

input group "=== Calm Non-Breakout Entries (H1 Verified) ==="
input bool           InpEnableCalmEntries = true;          // Включить спокойные входы БЕЗ пробоя коробки
input bool           InpUseHTFGate        = true;          // Мягкий MTF-фильтр по старшему ТФ (D_0.5)
input bool           InpUseBipowerVol     = true;          // Bipower Variation (BV14) вместо ATR для стопов (анти-шпилька)
input bool           InpUseDailyVWAPPull  = true;          // Откат к VWAP дня на FX/Металлах (на 24/7 крипте — EMA14)
input double         InpCalmFlowThr       = 0.28;          // Порог скрытого потока внутри бокса (0.55*CLV + 0.45*D10)
input double         InpPullbackTouchATR  = 0.25;          // Допуск касания уровня (VWAP/EMA14) для отката, в ATR
input bool           InpUseBinanceFlow    = true;          // Живой поток Binance (Whale/Delta) для BTC
input double         InpMinBinanceWhale   = 1.20;          // Порог Whale Size (avg_trade_sz / EMA100)
input bool           InpGateByWhale       = false;         // Блокировать входы BTC без кита (выкл.=только в HUD)

input group "=== Intra-Bar Tick-Burst & Box Breakout ==="
input bool           InpEnableTickBurst  = true;           // Тиковый пробой коробки (выкл. = только спокойные входы)
input int            InpBreakoutBars     = 10;             // Structural breakout box (closed bars)
input int            InpTickWindowMs     = 1000;           // Tick burst window, ms
input double         InpTickMoveM5ATR    = 0.85;           // Min directional burst in M5 ATR units
input int            InpTickMinTicks     = 3;              // Min ticks inside burst window

string   PREFIX_OBJ = "MRA_";
datetime gLastBar   = 0;
datetime gLastAlert = 0;

// --- Hawkes M5 intensity state ---
const int HAWKES_SEED_BARS = 5760;  // ~20 trading days of M5
double   gTodMean[24];
datetime gTodBar      = 0;
bool     gTodSeeded   = false;
double   gHawkesI     = 0.0;
bool     gHawkesValid = false;
double   gATRM5       = 0.0;    // M5 Wilder ATR(14) for timeframe-invariant 1s tick-burst scaling

// --- O(1) Circular Tick-Burst Ring Buffer & 10-bar Box ---
#define TKRING 256
long     gTkMsc[TKRING];
double   gTkBid[TKRING];
int      gTkHead       = 0;
int      gTkCount      = 0;
double   gBoxHigh      = 0.0;
double   gBoxLow       = 0.0;
bool     gBoxArmUp     = true;
bool     gBoxArmDn     = true;
int      gLiveTickSig  = 0;     // +1 / -1 when a valid unspent tick-burst breakout fired on current bar
datetime gLiveTickBar  = 0;
datetime gLastTickAlrt = 0;
bool     gW25Exhausted = false; // true when W25 entropy is already spent in either side
bool     gUpExhausted  = false; // true when UP breakout is a late climax trap
bool     gDnExhausted  = false; // true when DOWN breakout is a late climax trap

// --- Cached closed-bar analysis & predictive state ---
int      gSTDir        = 0;     // SuperTrend structural regime (+1 / -1)
double   gSTBand       = 0.0;   // Raw SuperTrend line (Bid)
double   gATR          = 0.0;
double   gClosedClose  = 0.0;   // Latest closed bar Close (Bid)
double   gClosedRenyiW = 1.0;   // Flow-weighted H_alpha
double   gClosedRenyiU = 1.0;   // Classic unweighted H_alpha
double   gClosedShanU  = 1.0;   // Classic unweighted H_1
double   gClosedVar    = 0.0;
double   gSignedD05    = 0.0;   // Signed Renyi-0.5 vector in [-1..+1]
double   gJTrend       = 0.0;   // (p0 - p5) + (p1 - p3): monotone + flag persistence
double   gJRev         = 0.0;   // (p2 - p4): V-dip absorption vs bull-trap rejection
double   gZStretch     = 0.0;   // (Close - EMA24) / ATR
double   gCLV          = 0.0;   // Close Location Value in [-1..+1]
int      gOrdinalPat   = -1;

// --- Causal EDE-Flow 15-State Conditional Drift (6-bar forward expectation & t-stat) ---
bool     gEdeReady     = false;
double   gEdeEffN      = 0.0;
double   gEdeMuATR     = 0.0;   // E[(C_{t+6} - C_t)/ATR_t | (q4, Flow-H0.5)]
double   gEdeTStat     = 0.0;   // Statistical reliability t-stat of conditional drift
double   gEdeProbUp    = 0.5;   // Shrunk empirical P(C_{t+6} > C_t | state)

// --- Pre-Breakout Hidden Absorption & Fast Flow inside 10-bar Corridor ---
double   gFlowCLV10    = 0.0;   // Volume-weighted CLV pressure over box [-1..+1]
double   gZVWAP10      = 0.0;   // (Close - BoxVWAP) / ATR
double   gFastD10      = 0.0;   // Fast 10-bar Flow-Weighted Signed Renyi D_0.5
double   gFastJRev10   = 0.0;   // Fast 10-bar dip-buy (102) vs rally-sell (120) absorption
double   gFlowScore    = 0.0;   // Composite hidden absorption pressure [-1..+1]
double   gCalmFlow10   = 0.0;   // Verified H1 early-box score: 0.55*FlowCLV10 + 0.45*FastD10
double   gEMA14        = 0.0;   // Current EMA14 price level for pullback entries
double   gDailyVWAP    = 0.0;   // Anchored Daily VWAP (reset 00:00 server time)
double   gBV14         = 0.0;   // Bipower Variation (BV14) jump-resistant volatility in price units
double   gVolUnit      = 0.0;   // Active risk/stop volatility unit (BV14 or ATR14)
bool     gInPrevBox    = false; // True if latest closed bar sits inside previous 10-bar box
bool     gUseVWAPNow   = false; // True when VWAP_Day is the active pullback level (FX/Metals)

// --- Closed HTF (H4) Flow-Weighted Signed Renyi Context (zero lookahead!) ---
bool     gHtfReady     = false;
double   gHtfD05       = 0.0;   // Closed H4 Flow-Weighted Signed Renyi D_0.5
double   gHtfH05       = 1.0;   // Closed H4 Flow-Weighted entropy H_0.5
int      gHtfEmaDir    = 0;     // Closed H4 Close vs EMA20 (+1 / -1)
string   gHtfLabel     = "H4";

// --- Live Binance Futures+Spot BTCUSDT Order-Flow (via scripts/binance_live_btc.py) ---
bool     gBnValid      = false;
double   gBnWhale      = 0.0;
double   gBnDelta6     = 0.0;
double   gBnDelta12    = 0.0;
double   gBnSpotDelta6 = 0.0;
double   gBnVolRel     = 0.0;
int      gBnHeat       = 0;
double   gBnLiveWhale  = 0.0;
double   gBnLiveDelta  = 0.0;
double   gBnLiveSpot   = 0.0;
double   gBnLiveVol    = 0.0;
int      gBnLiveTrades = 0;
datetime gBnUpdated    = 0;
datetime gBnLastRead   = 0;

bool IsBTCSymbol()
  {
   string s = _Symbol;
   StringToUpper(s);
   return(StringFind(s, "BTC") >= 0);
  }

void RefreshBinanceFlow()
  {
   gBnValid = false;
   if(!InpUseBinanceFlow || !IsBTCSymbol()) return;
   datetime now = TimeGMT();
   if(now == gBnLastRead && gBnUpdated > 0 && (now - gBnUpdated) <= 300)
     { gBnValid = true; return; }
   gBnLastRead = now;
   int fh = FileOpen("binance_btc_flow.txt", FILE_READ | FILE_TXT | FILE_ANSI | FILE_SHARE_READ);
   if(fh == INVALID_HANDLE) return;
   while(!FileIsEnding(fh))
     {
      string line = FileReadString(fh);
      int eq = StringFind(line, "=");
      if(eq <= 0) continue;
      string k = StringSubstr(line, 0, eq);
      string v = StringSubstr(line, eq + 1);
      if(k == "whale_ratio")       gBnWhale      = StringToDouble(v);
      else if(k == "delta6")       gBnDelta6     = StringToDouble(v);
      else if(k == "delta12")      gBnDelta12    = StringToDouble(v);
      else if(k == "spot_delta6")  gBnSpotDelta6 = StringToDouble(v);
      else if(k == "vol_rel")      gBnVolRel     = StringToDouble(v);
      else if(k == "thermo_heat")  gBnHeat       = (int)StringToInteger(v);
      else if(k == "live_whale")   gBnLiveWhale  = StringToDouble(v);
      else if(k == "live_delta")   gBnLiveDelta  = StringToDouble(v);
      else if(k == "live_spot_delta") gBnLiveSpot = StringToDouble(v);
      else if(k == "live_vol")     gBnLiveVol    = StringToDouble(v);
      else if(k == "live_trades")  gBnLiveTrades = (int)StringToInteger(v);
      else if(k == "updated_utc")  gBnUpdated    = (datetime)StringToInteger(v);
     }
   FileClose(fh);
   if(gBnUpdated > 0 && MathAbs((long)(now - gBnUpdated)) <= 300)
      gBnValid = true;
  }

// --- Causal Non-Overlapping Episode Expectancy state ---
double   gTrEffN       = 0.0;
double   gTrWinPct     = 0.0;
double   gTrPostER     = 0.0;   // Posterior E[R] for Trend mode (net of live spread)
double   gFdEffN       = 0.0;
double   gFdWinPct     = 0.0;
double   gFdPostER     = 0.0;   // Posterior E[R] for Fade mode (net of live spread)
double   gEarlyEffN    = 0.0;
double   gEarlyWinPct  = 0.0;
double   gEarlyPostER  = 0.0;   // Posterior E[R] for Mode 4 (Early Inside-Box Flow)
double   gPullEffN     = 0.0;
double   gPullWinPct   = 0.0;
double   gPullPostER   = 0.0;   // Posterior E[R] for Mode 5 (EMA14 Trend Pullback)

// --- Active advisor recommendation on closed bar ---
int      gPredSide     = 0;     // +1 BUY, -1 SELL, 0 WAIT
int      gPredMode     = 0;     // 1=TREND, 2=FADE, 3=TICK BURST, 4=EARLY BOX, 5=EMA14 PULLBACK, 0=NONE
int      gClosedTier   = 0;     // 0 = skip, 1 = base utility, 2 = high utility
double   gPredER       = 0.0;   // Active mode E[R]
double   gPredWR       = 0.0;   // Active mode shrunk win rate %
double   gActiveStop   = 0.0;   // Recommended protective SL (Ask-buffered for SELL)
double   gActiveTP     = 0.0;   // Reference 2R / Fade target

// --- Live intrabar preview ---
double   gLiveRenyiW   = 1.0;
double   gLiveSignedD  = 0.0;

// --- Last discrete ignition signal ---
int      gLastSigDir   = 0;
int      gLastSigTier  = 0;
int      gLastSigMode  = 0;
datetime gLastSigTime  = 0;

//+------------------------------------------------------------------+
double SafeTanh(double x)
  {
   if(x >  20.0) return(1.0);
   if(x < -20.0) return(-1.0);
   double e2 = MathExp(2.0 * x);
   return((e2 - 1.0) / (e2 + 1.0));
  }

//+------------------------------------------------------------------+
// 15-cell Flow-Weighted Entropy x Displacement state (OOS verified on M15)
int EDECell(double q4, double hFlowW)
  {
   int db = 2;
   if(q4 <= -2.0)      db = 0;
   else if(q4 <= -1.0) db = 1;
   else if(q4 <   1.0) db = 2;
   else if(q4 <   2.0) db = 3;
   else                db = 4;

   int hb = 2;
   if(hFlowW <= 0.88)      hb = 0;
   else if(hFlowW <= 0.94) hb = 1;
   return(db * 3 + hb);
  }

//+------------------------------------------------------------------+
string FormatHorizonKeyRu(int bars)
  {
   int mins = (bars * MathMax(60, PeriodSeconds(_Period))) / 60;
   if(mins < 60)
      return(StringFormat("%d М", mins));
   if(mins % 60 == 0)
      return(StringFormat("%d Ч", mins / 60));
   return(StringFormat("%.1f Ч", (double)mins / 60.0));
  }

//+------------------------------------------------------------------+
string FormatHorizonProseRu(int bars)
  {
   int mins = (bars * MathMax(60, PeriodSeconds(_Period))) / 60;
   if(mins < 60)
      return(StringFormat("%d мин", mins));
   if(mins % 60 == 0)
      return(StringFormat("%d ч", mins / 60));
   return(StringFormat("%.1f ч", (double)mins / 60.0));
  }

//+------------------------------------------------------------------+
string MakeProbBar10(double pUp)
  {
   int fill = (int)MathRound(MathMax(0.0, MathMin(1.0, pUp)) * 10.0);
   fill = MathMax(1, MathMin(9, fill));
   string s = "[";
   for(int k = 0; k < 10; k++)
      s += (k < fill) ? "■" : "□";
   s += "]";
   return(s);
  }

//+------------------------------------------------------------------+
bool IsCrypto247()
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
void GetActiveParams(double &stMult, double &highRenyi, double &baseShan)
  {
   if(InpAutoTFSettings)
     {
      if(_Period <= PERIOD_M5)
        {
         stMult    = 4.50;
         highRenyi = 0.90;
         baseShan  = 0.90;
         return;
        }
      stMult    = 3.50;
      highRenyi = 0.92;
      baseShan  = 0.92;
      return;
     }
   stMult    = InpSTMult;
   highRenyi = InpHighUtilRenyi;
   baseShan  = InpBaseShannon;
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpATRPeriod < 2 || InpPEWindow < 6 || InpAlpha <= 0.0 ||
      InpHawkesWindow < 4 || InpHawkesSig <= 0.0 || InpMinSignedRenyi <= 0.0)
      return(INIT_PARAMETERS_INCORRECT);

   ArrayInitialize(gTodMean, 0.0);
   gTodSeeded   = false;
   gTodBar      = 0;
   gHawkesI     = 0.0;
   gHawkesValid = false;
   gATRM5       = 0.0;
   gTkHead      = 0;
   gTkCount     = 0;
   gLiveTickSig = 0;
   gLiveTickBar = 0;
   UpdateHawkes();

   ObjectsDeleteAll(0, PREFIX_OBJ + "HUD_");
   RecomputeChart();
   UpdateHUD();
   EventSetTimer(1);
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   EventKillTimer();
   ObjectsDeleteAll(0, PREFIX_OBJ);
   ChartRedraw(0);
  }

//+------------------------------------------------------------------+
bool IsSpikyMetal()
  {
   string s = _Symbol;
   StringToUpper(s);
   return(StringFind(s, "XAU") == 0 || StringFind(s, "GOLD") == 0 || StringFind(s, "XAG") == 0);
  }

//+------------------------------------------------------------------+
bool UseDollarDelta()
  {
   string prof = SymbolInfoString(_Symbol, SYMBOL_CURRENCY_PROFIT);
   StringToUpper(prof);
   if(prof != "USD") return(false);
   return(IsCrypto247() || IsSpikyMetal());
  }

//+------------------------------------------------------------------+
string FormatSignedDelta(double signedPriceDelta, double pipSz)
  {
   if(UseDollarDelta())
     {
      double a   = MathAbs(signedPriceDelta);
      string sgn = (signedPriceDelta >= 0.0) ? "+" : "-";
      if(a >= 100.0) return(StringFormat("%s$%.0f", sgn, a));
      if(a >= 1.0)   return(StringFormat("%s$%.1f", sgn, a));
      return(StringFormat("%s$%.2f", sgn, a));
     }
   double pips = (pipSz > 0.0) ? (signedPriceDelta / pipSz) : 0.0;
   return(StringFormat("%+.0f п.", pips));
  }

//+------------------------------------------------------------------+
string FormatAbsDelta(double absPriceDelta, double pipSz)
  {
   double d = MathAbs(absPriceDelta);
   if(UseDollarDelta())
     {
      if(d >= 100.0) return(StringFormat("$%.0f", d));
      if(d >= 1.0)   return(StringFormat("$%.1f", d));
      return(StringFormat("$%.2f", d));
     }
   double pips = (pipSz > 0.0) ? (d / pipSz) : 0.0;
   return((pips < 10.0) ? StringFormat("%.1f п.", pips) : StringFormat("%.0f п.", pips));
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
int EvalTickBurstDir()
  {
   double yard = (gATRM5 > 0.0) ? gATRM5 : gATR;
   if(!InpEnableTickBurst || gTkCount < InpTickMinTicks || yard <= 0.0) return(0);

   int    newest = (gTkHead - 1 + TKRING) & (TKRING - 1);
   long   nowMsc = gTkMsc[newest];
   double bidNow = gTkBid[newest];
   int    steps  = 0;
   int    oldest = newest;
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
void CheckLiveTickBreakout()
  {
   if(!InpEnableTickBurst || gATR <= _Point || gBoxHigh <= 0.0 || gBoxLow <= 0.0) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double sp  = MathMax(0.0, ask - bid);
   PushTickRing(SymbolInfoInteger(_Symbol, SYMBOL_TIME_MSC), bid);

   double armBuf = gATR * 0.10;
   if(bid < gBoxHigh - armBuf) gBoxArmUp = true;
   if(bid > gBoxLow  + armBuf) gBoxArmDn = true;

   datetime curBar = iTime(_Symbol, _Period, 0);
   if(curBar != gLiveTickBar)
     {
      gLiveTickSig = 0;
      gLiveTickBar = curBar;
     }

   if(!AllowSessionBar(TimeCurrent())) return;
   if(InpMaxSpreadATR > 0.0 && sp > gATR * InpMaxSpreadATR) return;
   if(gHawkesValid && gHawkesI >= InpHawkesStorm) return;

   int bDir = EvalTickBurstDir();
   int tSig = 0;
   if(bDir > 0 && gBoxArmUp && ask > gBoxHigh) { tSig = 1;  gBoxArmUp = false; }
   if(bDir < 0 && gBoxArmDn && bid < gBoxLow)  { tSig = -1; gBoxArmDn = false; }
   if(tSig == 0) return;

   double stMult = 3.5, highRenyi = 0.92, baseShan = 0.92;
   GetActiveParams(stMult, highRenyi, baseShan);

   // Thermodynamic Anti-Exhaustion check (verified on MODEL=4 real ticks):
   // Block late climax breakouts when W25 entropy is ALREADY spent in the breakout direction!
   if(gClosedRenyiW <= highRenyi && tSig * gSignedD05 >= 0.12)
      return;

   gLiveTickSig = tSig;
   gLiveTickBar = curBar;

   if(InpAlertSignals && curBar != gLastTickAlrt)
     {
      gLastTickAlrt = curBar;
      double slDist = MathMax((IsSpikyMetal() ? 1.6 : 2.0) * gATR, sp * 2.5);
      double lot    = CalcSuggestedLot(slDist, InpBaseRiskPct);
      double bal    = AccountInfoDouble(ACCOUNT_BALANCE);
      double rUsd   = RiskMoneyForLot(lot, slDist);
      double entry  = (tSig > 0) ? ask : bid;
      double slP    = NormalizeDouble((tSig > 0) ? (entry - slDist) : (entry + slDist), _Digits);
      double tpP    = NormalizeDouble((tSig > 0) ? (entry + 2.0 * slDist) : (entry - 2.0 * slDist), _Digits);
      string sideRu = (tSig > 0) ? "ПОКУПКА (BUY)" : "ПРОДАЖА (SELL)";
      Alert(StringFormat("[Советник] %s %s: %s — ИМПУЛЬСНЫЙ ПРОБОЙ! Лот: %.2f (риск $%.0f) | Стоп: %s | Цель: %s",
                         _Symbol, CleanTFName(), sideRu, lot, (bal > 0.0 ? rUsd : 0.0),
                         DoubleToString(slP, _Digits), DoubleToString(tpP, _Digits)));
      if(InpSoundAlert) PlaySound("alert.wav");
     }
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   UpdateHawkes();
   datetime bt = iTime(_Symbol, _Period, 0);
   if(bt != 0 && bt != gLastBar)
     {
      gLastBar = bt;
      RecomputeChart();
      CheckBarAlerts();
     }
   else
     {
      UpdateLiveStats();
     }
   CheckLiveTickBreakout();
   UpdateHUD();
  }

//+------------------------------------------------------------------+
void OnTimer()
  {
   UpdateHawkes();
   UpdateHUD();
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
bool SeedHawkesProfile()
  {
   int need = MathMax(HAWKES_SEED_BARS, InpHawkesWindow + 2);
   double   cl[];
   datetime tm[];
   ArraySetAsSeries(cl, false);
   ArraySetAsSeries(tm, false);
   int n1 = CopyClose(_Symbol, PERIOD_M5, 1, need, cl);
   int n2 = CopyTime(_Symbol, PERIOD_M5, 1, need, tm);
   if(n1 <= 0 || n1 != n2 || n1 < InpHawkesWindow + 2)
      return(false);

   ArrayInitialize(gTodMean, 0.0);
   for(int i = 1; i < n1; i++)
     {
      if(cl[i] <= 0.0 || cl[i - 1] <= 0.0) continue;
      FoldTod(tm[i], MathAbs(cl[i] - cl[i - 1]));
     }
   gTodBar = tm[n1 - 1];
   PrintFormat("RenyiAdvisor v2: Hawkes seasonal profile seeded from %d M5 bars (%s)", n1, _Symbol);
   return(true);
  }

//+------------------------------------------------------------------+
void UpdateHawkes()
  {
   datetime b1 = iTime(_Symbol, PERIOD_M5, 1);
   if(b1 == 0 || b1 == gTodBar) return;

   if(!gTodSeeded)
     {
      gTodSeeded = SeedHawkesProfile();
      if(!gTodSeeded) return;
     }
   else
     {
      int s0 = iBarShift(_Symbol, PERIOD_M5, gTodBar, true);
      if(s0 < 1 || s0 > 2000)
        {
         gTodSeeded = SeedHawkesProfile();
         if(!gTodSeeded) return;
        }
      else
        {
         for(int s = s0 - 1; s >= 1; s--)
           {
            double   c = iClose(_Symbol, PERIOD_M5, s);
            double   p = iClose(_Symbol, PERIOD_M5, s + 1);
            datetime t = iTime(_Symbol, PERIOD_M5, s);
            if(c <= 0.0 || p <= 0.0 || t == 0) continue;
            FoldTod(t, MathAbs(c - p));
           }
         gTodBar = b1;
        }
     }

   int cnt = 0, valid = 0;
   for(int k = 1; k <= InpHawkesWindow; k++)
     {
      double   ck = iClose(_Symbol, PERIOD_M5, k);
      double   pk = iClose(_Symbol, PERIOD_M5, k + 1);
      datetime tk = iTime(_Symbol, PERIOD_M5, k);
      if(ck <= 0.0 || pk <= 0.0 || tk == 0) continue;
      MqlDateTime d;
      TimeToStruct(tk, d);
      double sk = gTodMean[d.hour];
      if(sk <= 0.0) continue;
      valid++;
      if(MathAbs(ck - pk) / sk >= InpHawkesSig) cnt++;
     }
   gHawkesI     = (double)cnt;
   gHawkesValid = (valid >= (InpHawkesWindow * 3) / 4);

   // Compute Wilder ATR(14) on closed M5 bars for timeframe-invariant 1s tick-burst yardstick
   MqlRates r5[];
   ArraySetAsSeries(r5, false);
   int n5 = CopyRates(_Symbol, PERIOD_M5, 1, 80, r5);
   if(n5 >= InpATRPeriod + 2)
     {
      double a5 = 0.0, trS = 0.0;
      for(int i = 0; i < n5; i++)
        {
         double pc = (i > 0) ? r5[i - 1].close : r5[i].open;
         double tr = MathMax(r5[i].high - r5[i].low, MathMax(MathAbs(r5[i].high - pc), MathAbs(r5[i].low - pc)));
         if(i < InpATRPeriod) { trS += tr; a5 = trS / (double)(i + 1); }
         else                 a5 = (a5 * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;
        }
      gATRM5 = a5;
     }
  }

//+------------------------------------------------------------------+
// Ordinal triplet mapping of chronological (a, b, c) = (C[k-2], C[k-1], C[k]):
//   Net UP (c >= a): 0=(012 monotone ++), 1=(021 bull flag +-), 2=(102 V-dip buy -+)
//   Net DN (c <  a): 5=(210 monotone --), 3=(201 bear flag -+), 4=(120 bull-trap +-)
//   Mirror pairs under C -> -C: (0 <-> 5), (2 <-> 4), (1 <-> 3)
int TripletPattern(double a, double b, double c)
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
// Computes both unweighted (H_alpha, H_1) and Flow-Weighted Signed Renyi Decomposition
void CalcFlowRenyiDecomposition(
   const int &pat[],
   const double &wFlow[],
   int endIdx,
   int win,
   double &outRenyiW,
   double &outRenyiU,
   double &outShanU,
   double &outSignedD,
   double &outJTrend,
   double &outJRev)
  {
   outRenyiW  = 1.0;
   outRenyiU  = 1.0;
   outShanU   = 1.0;
   outSignedD = 0.0;
   outJTrend  = 0.0;
   outJRev    = 0.0;

   int nTrip = win - 2;
   int firstTrip = endIdx - nTrip + 1; // triplets ending at firstTrip..endIdx use closes [endIdx-win+1..endIdx]
   if(firstTrip < 2 || nTrip <= 0)
      return;

   int    cntU[6];
   double sumW[6];
   ArrayInitialize(cntU, 0);
   ArrayInitialize(sumW, 0.0);
   double totW = 0.0;

   for(int k = firstTrip; k <= endIdx; k++)
     {
      int p = pat[k];
      if(p < 0 || p > 5) continue;
      cntU[p]++;
      double wk = wFlow[k];
      sumW[p] += wk;
      totW    += wk;
     }

   if(totW <= 1e-12) return;

   double hMax   = MathLog(6.0);
   bool   isShan = (MathAbs(InpAlpha - 1.0) < 1e-6);

   double hShanU = 0.0, powU = 0.0;
   double hShanW = 0.0, powW = 0.0;
   double pw[6], sqw[6];

   for(int m = 0; m < 6; m++)
     {
      if(cntU[m] > 0)
        {
         double pu = (double)cntU[m] / (double)nTrip;
         hShanU -= pu * MathLog(pu);
         if(!isShan) powU += MathPow(pu, InpAlpha);
        }
      pw[m]  = sumW[m] / totW;
      sqw[m] = (pw[m] > 0.0) ? MathSqrt(pw[m]) : 0.0;
      if(pw[m] > 1e-12)
        {
         hShanW -= pw[m] * MathLog(pw[m]);
         if(!isShan) powW += MathPow(pw[m], InpAlpha);
        }
     }

   outShanU  = hShanU / hMax;
   outRenyiU = isShan ? outShanU : (MathLog(MathMax(1e-12, powU)) / (1.0 - InpAlpha)) / hMax;
   outRenyiW = isShan ? (hShanW / hMax) : (MathLog(MathMax(1e-12, powW)) / (1.0 - InpAlpha)) / hMax;

   // Signed Renyi-0.5 Mirror Divergence across (0<->5), (2<->4), (1<->3):
   // D_0.5 = sum sign(p+ - p-) * (sqrt(p+) - sqrt(p-))^2  in [-1, +1]
   int mp[3] = {0, 2, 1};
   int mm[3] = {5, 4, 3};
   double d05 = 0.0;
   for(int q = 0; q < 3; q++)
     {
      double diff = pw[mp[q]] - pw[mm[q]];
      double sgn  = (diff > 0.0) ? 1.0 : ((diff < 0.0) ? -1.0 : 0.0);
      double dsq  = sqw[mp[q]] - sqw[mm[q]];
      d05 += sgn * dsq * dsq;
     }

   outSignedD = d05;
   outJTrend  = (pw[0] - pw[5]) + (pw[1] - pw[3]);
   outJRev    = (pw[2] - pw[4]);
  }

//+------------------------------------------------------------------+
double CalcNormVarFromATR(const MqlRates &r[], const double &atr[], int endIdx, int win)
  {
   int nRets = win - 1;
   if(endIdx < nRets || nRets < 2) return(0.0);

   double sum = 0.0;
   for(int k = endIdx - nRets + 1; k <= endIdx; k++)
      sum += (r[k].close - r[k - 1].close) / MathMax(atr[k], _Point);
   double mu = sum / (double)nRets;

   double sq = 0.0;
   for(int k = endIdx - nRets + 1; k <= endIdx; k++)
     {
      double d = ((r[k].close - r[k - 1].close) / MathMax(atr[k], _Point)) - mu;
      sq += d * d;
     }
   return(sq / (double)nRets);
  }

//+------------------------------------------------------------------+
bool AllowSessionBar(datetime t)
  {
   if(IsCrypto247())
      return(true);
   MqlDateTime dt;
   TimeToStruct(t, dt);
   if(InpSkipRollover && (dt.hour == 21 || dt.hour == 22))
      return(false);
   if(!InpUseSession)
      return(true);
   if(InpSessionStartHour <= InpSessionEndHour)
      return(dt.hour >= InpSessionStartHour && dt.hour < InpSessionEndHour);
   return(dt.hour >= InpSessionStartHour || dt.hour < InpSessionEndHour);
  }

//+------------------------------------------------------------------+
void UpdateLiveStats()
  {
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int need = InpPEWindow + InpATRPeriod + 60;
   int n = CopyRates(_Symbol, _Period, 0, need, r);
   if(n < InpPEWindow + 5) return;

   double atr[], wFlow[];
   int    pat[];
   ArrayResize(atr, n);
   ArrayResize(wFlow, n);
   ArrayResize(pat, n);

   double trSum  = 0.0;
   double emaVol = MathMax((double)r[0].tick_volume, 1.0);
   double aVol   = 2.0 / 51.0;

   for(int i = 0; i < n; i++)
     {
      double prevC = (i > 0) ? r[i - 1].close : r[i].open;
      double tr = MathMax(r[i].high - r[i].low,
                          MathMax(MathAbs(r[i].high - prevC), MathAbs(r[i].low - prevC)));
      if(i < InpATRPeriod)
        {
         trSum += tr;
         atr[i] = trSum / (double)(i + 1);
        }
      else
         atr[i] = (atr[i - 1] * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;

      double tv = MathMax((double)r[i].tick_volume, 1.0);
      emaVol = (i == 0) ? tv : (emaVol * (1.0 - aVol) + tv * aVol);
      double vRel = MathMax(0.2, MathMin(5.0, tv / MathMax(emaVol, 1e-9)));

      if(i >= 2)
        {
         pat[i] = TripletPattern(r[i - 2].close, r[i - 1].close, r[i].close);
         double amp = (MathAbs(r[i].close - r[i - 1].close) + MathAbs(r[i - 1].close - r[i - 2].close))
                      / MathMax(atr[i], _Point);
         wFlow[i] = amp * vRel + 1e-6;
        }
      else
        {
         pat[i]   = -1;
         wFlow[i] = 1e-6;
        }
     }

   double dRU = 1.0, dSU = 1.0, dJT = 0.0, dJR = 0.0;
   CalcFlowRenyiDecomposition(pat, wFlow, n - 1, InpPEWindow, gLiveRenyiW, dRU, dSU, gLiveSignedD, dJT, dJR);
  }

//+------------------------------------------------------------------+
// Helper: compute Trend stop price (Ask-buffered for SELL) & reference 2R TP
void ComputeTrendLevels(int side, double closeBid, double spPrice, double atrVal,
                        int stDirVal, double stBandVal, double &outSL, double &outTP, double &outRDist)
  {
   if(side > 0)
     {
      double entryAsk = closeBid + spPrice;
      double rawSL    = (stDirVal > 0 && stBandVal < closeBid)
                        ? MathMin(stBandVal, closeBid - 1.5 * atrVal)
                        : (closeBid - 2.0 * atrVal);
      outRDist = MathMax(entryAsk - rawSL, 1.5 * atrVal);
      outSL    = NormalizeDouble(entryAsk - outRDist, _Digits);
      outTP    = NormalizeDouble(entryAsk + 2.0 * outRDist, _Digits);
     }
   else
     {
      double entryBid = closeBid;
      double rawSL    = (stDirVal < 0 && stBandVal > closeBid)
                        ? MathMax(stBandVal + spPrice, closeBid + 1.5 * atrVal)
                        : (closeBid + 2.0 * atrVal + spPrice);
      outRDist = MathMax(rawSL - entryBid, 1.5 * atrVal);
      outSL    = NormalizeDouble(entryBid + outRDist, _Digits);
      outTP    = NormalizeDouble(entryBid - 2.0 * outRDist, _Digits);
     }
  }

//+------------------------------------------------------------------+
// Single-pass causal chart & expectancy calculation (zero lookahead!)
void RecomputeChart()
  {
   double stMult = 3.5, highRenyi = 0.92, baseShan = 0.92;
   GetActiveParams(stMult, highRenyi, baseShan);

   int totalAvail = Bars(_Symbol, _Period);
   int wantBars   = MathMax(InpCalibBars, MathMax(InpHistoryBars + InpATRPeriod + InpPEWindow + 100, 400));
   int calcBars   = MathMin(totalAvail, wantBars);
   if(calcBars < InpATRPeriod + InpPEWindow + 10) return;

   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(_Symbol, _Period, 0, calcBars, r);
   if(n < InpATRPeriod + InpPEWindow + 10) return;

   double liveSpread = MathMax(0.0, SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID));

   double atr[], bv[], stVal[], wFlow[];
   int    stDir[], pat[];
   ArrayResize(atr, n);
   ArrayResize(bv, n);
   ArrayResize(stVal, n);
   ArrayResize(stDir, n);
   ArrayResize(wFlow, n);
   ArrayResize(pat, n);

   // Anchored Daily VWAP state (reset at 00:00 server day)
   double dayTypV = 0.0, dayVol = 0.0, curVWAP = r[0].close;
   int    curDayOfYear = -1;
   bool   useVWAPRef   = (InpUseDailyVWAPPull && !IsCrypto247());
   double bpArr[];
   ArrayResize(bpArr, n);
   ArrayInitialize(bpArr, 0.0);
   double bpRunSum = 0.0;

   double trSum  = 0.0;
   double upper  = 0.0, lower = 0.0;
   int    dir    = 1;
   double emaVol = MathMax((double)r[0].tick_volume, 1.0);
   double ema14  = r[0].close;
   double ema24  = r[0].close;
   double aVol   = 2.0 / 51.0;
   double aEma14 = 2.0 / 15.0;
   double aEma24 = 2.0 / 25.0;

   // Entropy Channel buffers (strictly closed bars, zero repaint)
   double chMid[], chUp[], chLo[];
   int    chState[];
   ArrayResize(chMid, n); ArrayResize(chUp, n); ArrayResize(chLo, n); ArrayResize(chState, n);
   ArrayInitialize(chMid, 0.0); ArrayInitialize(chUp, 0.0); ArrayInitialize(chLo, 0.0); ArrayInitialize(chState, 0);

   // Local bar-scaled seasonal Hawkes tracker for causal historical calibration
   int    pSec     = MathMax(60, PeriodSeconds(_Period));
   int    locHWin  = MathMax(12, (4 * 3600) / pSec);
   double locCut   = InpHawkesStorm * ((double)locHWin / 48.0);
   double locTod[24];
   ArrayInitialize(locTod, 0.0);
   int    bigFlag[];
   ArrayResize(bigFlag, n);
   ArrayInitialize(bigFlag, 0);
   int    bigRunSum = 0;

   // Non-overlapping virtual episode trackers (strictly causal bar-by-bar!)
   // Episode 1: Trend (SR05 ignition riding SuperTrend stop, max 96 bars)
   bool   ep1Open = false;
   int    ep1Side = 0, ep1Age = 0;
   double ep1Entry = 0.0, ep1RDist = 0.0, ep1SL = 0.0;
   double trEffN = 0.0, trSumR = 0.0, trSumW = 0.0;

   // Episode 2: Fade (High-H Equilibrium Stretch snapback 2.0 ATR TP / 1.2 ATR SL, max 24 bars)
   bool   ep2Open = false;
   int    ep2Side = 0, ep2Age = 0;
   double ep2Entry = 0.0, ep2RDist = 0.0, ep2SL = 0.0, ep2TP = 0.0;
   double fdEffN = 0.0, fdSumR = 0.0, fdSumW = 0.0;

   // Episode 3: Mode 4 - Early Inside-Box Flow (riding SuperTrend stop, max 72 bars)
   bool   ep3Open = false;
   int    ep3Side = 0, ep3Age = 0;
   double ep3Entry = 0.0, ep3RDist = 0.0, ep3SL = 0.0;
   double er3EffN = 0.0, er3SumR = 0.0, er3SumW = 0.0;

   // Episode 4: Mode 5 - EMA14 Trend Pullback (riding SuperTrend stop, max 72 bars)
   bool   ep4Open = false;
   int    ep4Side = 0, ep4Age = 0;
   double ep4Entry = 0.0, ep4RDist = 0.0, ep4SL = 0.0;
   double plEffN = 0.0, plSumR = 0.0, plSumW = 0.0;

   // Single non-overlapping visual arrow slot (matches backtest 1:1, removes duplicate spam arrows)
   bool   visOpen = false;
   int    visSide = 0, visMode = 0, visAge = 0;
   double visSL   = 0.0, visTP = 0.0;

   int prevRawEarlyDir = 0;
   int prevRawPullDir  = 0;

   const double epDecay  = 0.985;
   const double priorN   = 12.0;

   // Causal EDE-Flow 15-cell state-drift estimator (6-bar forward move in ATR, zero lookahead)
   const int    edeHoriz = 6;
   const double edeDecay = 0.998;
   double edeSum[15], edeSq[15], edePos[15], edeN[15];
   ArrayInitialize(edeSum, 0.0);
   ArrayInitialize(edeSq,  0.0);
   ArrayInitialize(edePos, 0.0);
   ArrayInitialize(edeN,   0.0);
   int edeCellArr[];
   ArrayResize(edeCellArr, n);
   ArrayInitialize(edeCellArr, -1);

   // --- Build strictly closed Multi-Timeframe parent context (zero lookahead!) ---
   // Hierarchy: M1 -> M5, M2..M5 -> M30, M15/M30 -> H1, H1 -> H4, H4 -> D1, >= D1 -> W1
   ENUM_TIMEFRAMES htfTF = PERIOD_D1;
   if(_Period <= PERIOD_M1)       htfTF = PERIOD_M5;
   else if(_Period <= PERIOD_M5)  htfTF = PERIOD_M30;
   else if(_Period <= PERIOD_M30) htfTF = PERIOD_H1;
   else if(_Period < PERIOD_H4)   htfTF = PERIOD_H4;
   else if(_Period == PERIOD_H4)  htfTF = PERIOD_D1;
   else                           htfTF = PERIOD_W1;
   int htfSec = PeriodSeconds(htfTF);
   gHtfLabel  = (htfTF == PERIOD_M5)  ? "M5"  :
                (htfTF == PERIOD_M30) ? "M30" :
                (htfTF == PERIOD_H1)  ? "H1"  :
                (htfTF == PERIOD_H4)  ? "H4"  :
                (htfTF == PERIOD_D1)  ? "D1"  : "W1";
   MqlRates r4[];
   ArraySetAsSeries(r4, false);
   int n4Want = MathMin(Bars(_Symbol, htfTF), MathMax(250, (calcBars * pSec) / MathMax(htfSec, 60) + 120));
   int n4 = CopyRates(_Symbol, htfTF, 1, n4Want, r4); // shift=1 -> ONLY closed HTF bars!
   double h4D05[], h4H05[], h4EmaDir[];
   datetime h4CloseTm[];
   bool hasHTF = (n4 >= InpPEWindow + 20);
   if(hasHTF)
     {
      double atr4[], w4[], e20_4 = r4[0].close, eV4 = MathMax((double)r4[0].tick_volume, 1.0), trS4 = 0.0;
      int pat4[];
      ArrayResize(atr4, n4); ArrayResize(w4, n4); ArrayResize(pat4, n4);
      ArrayResize(h4D05, n4); ArrayResize(h4H05, n4); ArrayResize(h4EmaDir, n4); ArrayResize(h4CloseTm, n4);
      double aV4 = 2.0 / 51.0, aE20 = 2.0 / 21.0;
      for(int k4 = 0; k4 < n4; k4++)
        {
         double pc4 = (k4 > 0) ? r4[k4 - 1].close : r4[k4].open;
         double tr4 = MathMax(r4[k4].high - r4[k4].low, MathMax(MathAbs(r4[k4].high - pc4), MathAbs(r4[k4].low - pc4)));
         if(k4 < InpATRPeriod) { trS4 += tr4; atr4[k4] = trS4 / (double)(k4 + 1); }
         else                    atr4[k4] = (atr4[k4 - 1] * (InpATRPeriod - 1) + tr4) / (double)InpATRPeriod;
         double tv4 = MathMax((double)r4[k4].tick_volume, 1.0);
         eV4   = (k4 == 0) ? tv4 : (eV4 * (1.0 - aV4) + tv4 * aV4);
         e20_4 = (k4 == 0) ? r4[k4].close : (e20_4 * (1.0 - aE20) + r4[k4].close * aE20);
         double vr4 = MathMax(0.2, MathMin(5.0, tv4 / MathMax(eV4, 1e-9)));
         if(k4 >= 2)
           {
            pat4[k4] = TripletPattern(r4[k4 - 2].close, r4[k4 - 1].close, r4[k4].close);
            w4[k4]   = ((MathAbs(r4[k4].close - r4[k4 - 1].close) + MathAbs(r4[k4 - 1].close - r4[k4 - 2].close))
                        / MathMax(atr4[k4], _Point)) * vr4 + 1e-6;
           }
         else { pat4[k4] = -1; w4[k4] = 1e-6; }
         h4CloseTm[k4] = r4[k4].time + htfSec;
         h4EmaDir[k4]  = (r4[k4].close >= e20_4) ? 1.0 : -1.0;
         if(k4 >= InpPEWindow + 2)
           {
            double ru4, su4, jt4, jr4;
            CalcFlowRenyiDecomposition(pat4, w4, k4, InpPEWindow, h4H05[k4], ru4, su4, h4D05[k4], jt4, jr4);
           }
         else { h4H05[k4] = 1.0; h4D05[k4] = 0.0; }
        }
     }
   int h4Ptr = -1;

   gLastSigDir  = 0;
   gLastSigTier = 0;
   gLastSigMode = 0;
   gLastSigTime = 0;

   if(InpDrawChartOverlay)
      ObjectsDeleteAll(0, PREFIX_OBJ + "OV_");

   int drawFrom = MathMax(InpATRPeriod + InpPEWindow + 10, n - InpHistoryBars);
   int prevRawTrendDir = 0;

   for(int i = 0; i < n; i++)
     {
      double prevC = (i > 0) ? r[i - 1].close : r[i].open;
      double tr = MathMax(r[i].high - r[i].low,
                          MathMax(MathAbs(r[i].high - prevC), MathAbs(r[i].low - prevC)));
      if(i < InpATRPeriod)
        {
         trSum += tr;
         atr[i] = trSum / (double)(i + 1);
        }
      else
         atr[i] = (atr[i - 1] * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;

      // Bipower Variation (jump-immune continuous volatility, scaled to ATR units)
      if(i >= 2)
         bpArr[i] = 1.57079632679 * MathAbs(r[i].close - r[i - 1].close) * MathAbs(r[i - 1].close - r[i - 2].close);
      bpRunSum += bpArr[i];
      if(i >= InpATRPeriod) bpRunSum -= bpArr[i - InpATRPeriod];
      int bpCnt = (i + 1 < InpATRPeriod) ? (i + 1) : InpATRPeriod;
      double bvRaw = MathSqrt(MathMax(bpRunSum / MathMax((double)bpCnt, 1.0), 1e-18)) * 1.25;
      bv[i] = (i >= InpATRPeriod && bvRaw > _Point) ? bvRaw : atr[i];
      // Clamp BV14 floor at 0.80*ATR so quiet consolidation never chokes stops (still caps jump spikes!)
      double volUnit_i = InpUseBipowerVol ? MathMax(bv[i], 0.80 * atr[i]) : atr[i];

      // Anchored Daily VWAP (reset at calendar day boundary)
      MqlDateTime dtv;
      TimeToStruct(r[i].time, dtv);
      if(dtv.day_of_year != curDayOfYear)
        {
         curDayOfYear = dtv.day_of_year;
         dayTypV = 0.0;
         dayVol  = 0.0;
        }
      double tv_w  = MathMax((double)r[i].tick_volume, 1.0);
      double typ_w = (r[i].high + r[i].low + r[i].close) / 3.0;
      dayTypV += typ_w * tv_w;
      dayVol  += tv_w;
      curVWAP  = (dayVol > 0.0) ? (dayTypV / dayVol) : r[i].close;

      double tv = MathMax((double)r[i].tick_volume, 1.0);
      emaVol = (i == 0) ? tv : (emaVol * (1.0 - aVol) + tv * aVol);
      ema14  = (i == 0) ? r[i].close : (ema14 * (1.0 - aEma14) + r[i].close * aEma14);
      ema24  = (i == 0) ? r[i].close : (ema24 * (1.0 - aEma24) + r[i].close * aEma24);

      double vRel = MathMax(0.2, MathMin(5.0, tv / MathMax(emaVol, 1e-9)));
      if(i >= 2)
        {
         pat[i] = TripletPattern(r[i - 2].close, r[i - 1].close, r[i].close);
         double amp = (MathAbs(r[i].close - r[i - 1].close) + MathAbs(r[i - 1].close - r[i - 2].close))
                      / MathMax(atr[i], _Point);
         wFlow[i] = amp * vRel + 1e-6;
        }
      else
        {
         pat[i]   = -1;
         wFlow[i] = 1e-6;
        }

      // Seasonal Hawkes intensity on closed bars
      if(i >= 1)
        {
         MqlDateTime dti;
         TimeToStruct(r[i].time, dti);
         int hr = dti.hour;
         double absRet = MathAbs(r[i].close - r[i - 1].close);
         if(locTod[hr] > 0.0 && absRet / locTod[hr] >= InpHawkesSig)
            bigFlag[i] = 1;
         locTod[hr] = (locTod[hr] <= 0.0) ? absRet : (locTod[hr] * 0.99 + absRet * 0.01);
         bigRunSum += bigFlag[i];
         if(i > locHWin)
            bigRunSum -= bigFlag[i - locHWin];
        }

      // SuperTrend bands
      double hl   = 0.5 * (r[i].high + r[i].low);
      double rawU = hl + stMult * atr[i];
      double rawL = hl - stMult * atr[i];

      if(i < InpATRPeriod)
        {
         upper    = rawU;
         lower    = rawL;
         dir      = (r[i].close >= hl) ? 1 : -1;
         stDir[i] = dir;
         stVal[i] = (dir > 0) ? lower : upper;
         continue;
        }

      double prevU = upper, prevL = lower;
      int    prevD = dir;
      upper = (r[i - 1].close <= prevU) ? MathMin(rawU, prevU) : rawU;
      lower = (r[i - 1].close >= prevL) ? MathMax(rawL, prevL) : rawL;

      if(prevD == 1 && r[i].close < lower)       dir = -1;
      else if(prevD == -1 && r[i].close > upper) dir = 1;

      stDir[i] = dir;
      stVal[i] = (dir > 0) ? lower : upper;

      double sp_i = (r[i].spread > 0) ? ((double)r[i].spread * _Point) : liveSpread;

      // --- Step 1: Advance active causal virtual episodes on closed bars (i <= n-2) ---
      if(i <= n - 2)
        {
         if(ep1Open)
           {
            ep1Age++;
            bool   closed1 = false;
            double rOut1   = 0.0;
            if(ep1Side > 0)
              {
               if(r[i].low <= ep1SL)
                 {
                  double fill = MathMin(ep1SL, r[i].open);
                  rOut1 = (fill - ep1Entry) / ep1RDist;
                  closed1 = true;
                 }
               else if(dir < 0 && r[i].close <= ep1SL)
                 {
                  rOut1 = (r[i].close - ep1Entry) / ep1RDist;
                  closed1 = true;
                 }
               else if(ep1Age >= 96)
                 {
                  rOut1 = (r[i].close - ep1Entry) / ep1RDist;
                  closed1 = true;
                 }
               else if(dir > 0 && stVal[i] > ep1SL && stVal[i] < r[i].close - _Point)
                  ep1SL = stVal[i];
              }
            else
              {
               double askOp = r[i].open + sp_i;
               double askHi = r[i].high + sp_i;
               double askCl = r[i].close + sp_i;
               double stAsk = stVal[i] + sp_i;
               if(askHi >= ep1SL)
                 {
                  double fill = MathMax(ep1SL, askOp);
                  rOut1 = (ep1Entry - fill) / ep1RDist;
                  closed1 = true;
                 }
               else if(dir > 0 && askCl >= ep1SL)
                 {
                  rOut1 = (ep1Entry - askCl) / ep1RDist;
                  closed1 = true;
                 }
               else if(ep1Age >= 96)
                 {
                  rOut1 = (ep1Entry - askCl) / ep1RDist;
                  closed1 = true;
                 }
               else if(dir < 0 && stAsk < ep1SL && stAsk > askCl + _Point)
                  ep1SL = stAsk;
              }
            if(closed1)
              {
               trEffN  = trEffN * epDecay + 1.0;
               trSumR  = trSumR * epDecay + rOut1;
               trSumW  = trSumW * epDecay + ((rOut1 > 0.0) ? 1.0 : 0.0);
               ep1Open = false;
              }
           }

         if(ep2Open)
           {
            ep2Age++;
            bool   closed2 = false;
            double rOut2   = 0.0;
            if(ep2Side > 0)
              {
               if(r[i].low <= ep2SL)
                 {
                  rOut2 = (MathMin(ep2SL, r[i].open) - ep2Entry) / ep2RDist;
                  closed2 = true;
                 }
               else if(r[i].high >= ep2TP)
                 {
                  rOut2 = (MathMax(ep2TP, r[i].open) - ep2Entry) / ep2RDist;
                  closed2 = true;
                 }
               else if(ep2Age >= 24)
                 {
                  rOut2 = (r[i].close - ep2Entry) / ep2RDist;
                  closed2 = true;
                 }
              }
            else
              {
               double askOp = r[i].open + sp_i;
               double askHi = r[i].high + sp_i;
               double askLo = r[i].low + sp_i;
               double askCl = r[i].close + sp_i;
               if(askHi >= ep2SL)
                 {
                  rOut2 = (ep2Entry - MathMax(ep2SL, askOp)) / ep2RDist;
                  closed2 = true;
                 }
               else if(askLo <= ep2TP)
                 {
                  rOut2 = (ep2Entry - MathMin(ep2TP, askOp)) / ep2RDist;
                  closed2 = true;
                 }
               else if(ep2Age >= 24)
                 {
                  rOut2 = (ep2Entry - askCl) / ep2RDist;
                  closed2 = true;
                 }
              }
            if(closed2)
              {
               fdEffN  = fdEffN * epDecay + 1.0;
               fdSumR  = fdSumR * epDecay + rOut2;
               fdSumW  = fdSumW * epDecay + ((rOut2 > 0.0) ? 1.0 : 0.0);
               ep2Open = false;
              }
           }

         // Advance Mode 4 (Early Inside-Box Flow) virtual episode
         if(ep3Open)
           {
            ep3Age++;
            bool   closed3 = false;
            double rOut3   = 0.0;
            if(ep3Side > 0)
              {
               if(r[i].low <= ep3SL)                       { rOut3 = (MathMin(ep3SL, r[i].open) - ep3Entry) / ep3RDist; closed3 = true; }
               else if(dir < 0 && r[i].close <= ep3SL)     { rOut3 = (r[i].close - ep3Entry) / ep3RDist; closed3 = true; }
               else if(ep3Age >= 72)                       { rOut3 = (r[i].close - ep3Entry) / ep3RDist; closed3 = true; }
               else if(dir > 0 && stVal[i] > ep3SL && stVal[i] < r[i].close - _Point) ep3SL = stVal[i];
              }
            else
              {
               double askOp = r[i].open + sp_i, askHi = r[i].high + sp_i, askCl = r[i].close + sp_i, stAsk = stVal[i] + sp_i;
               if(askHi >= ep3SL)                          { rOut3 = (ep3Entry - MathMax(ep3SL, askOp)) / ep3RDist; closed3 = true; }
               else if(dir > 0 && askCl >= ep3SL)          { rOut3 = (ep3Entry - askCl) / ep3RDist; closed3 = true; }
               else if(ep3Age >= 72)                       { rOut3 = (ep3Entry - askCl) / ep3RDist; closed3 = true; }
               else if(dir < 0 && stAsk < ep3SL && stAsk > askCl + _Point) ep3SL = stAsk;
              }
            if(closed3) { er3EffN = er3EffN * epDecay + 1.0; er3SumR = er3SumR * epDecay + rOut3; er3SumW = er3SumW * epDecay + ((rOut3 > 0.0) ? 1.0 : 0.0); ep3Open = false; }
           }

         // Advance Mode 5 (EMA14 Trend Pullback) virtual episode
         if(ep4Open)
           {
            ep4Age++;
            bool   closed4 = false;
            double rOut4   = 0.0;
            if(ep4Side > 0)
              {
               if(r[i].low <= ep4SL)                       { rOut4 = (MathMin(ep4SL, r[i].open) - ep4Entry) / ep4RDist; closed4 = true; }
               else if(dir < 0 && r[i].close <= ep4SL)     { rOut4 = (r[i].close - ep4Entry) / ep4RDist; closed4 = true; }
               else if(ep4Age >= 72)                       { rOut4 = (r[i].close - ep4Entry) / ep4RDist; closed4 = true; }
               else if(dir > 0 && stVal[i] > ep4SL && stVal[i] < r[i].close - _Point) ep4SL = stVal[i];
              }
            else
              {
               double askOp = r[i].open + sp_i, askHi = r[i].high + sp_i, askCl = r[i].close + sp_i, stAsk = stVal[i] + sp_i;
               if(askHi >= ep4SL)                          { rOut4 = (ep4Entry - MathMax(ep4SL, askOp)) / ep4RDist; closed4 = true; }
               else if(dir > 0 && askCl >= ep4SL)          { rOut4 = (ep4Entry - askCl) / ep4RDist; closed4 = true; }
               else if(ep4Age >= 72)                       { rOut4 = (ep4Entry - askCl) / ep4RDist; closed4 = true; }
               else if(dir < 0 && stAsk < ep4SL && stAsk > askCl + _Point) ep4SL = stAsk;
              }
            if(closed4) { plEffN = plEffN * epDecay + 1.0; plSumR = plSumR * epDecay + rOut4; plSumW = plSumW * epDecay + ((rOut4 > 0.0) ? 1.0 : 0.0); ep4Open = false; }
           }

         // Advance single non-overlapping visual arrow slot
         if(visOpen)
           {
            visAge++;
            if(visMode == 2)
              {
               if(visSide > 0)
                 { if(r[i].low <= visSL || r[i].high >= visTP || visAge >= 24) visOpen = false; }
               else
                 {
                  double askHi = r[i].high + sp_i, askLo = r[i].low + sp_i;
                  if(askHi >= visSL || askLo <= visTP || visAge >= 24) visOpen = false;
                 }
              }
            else
              {
               if(visSide > 0)
                 {
                  if(r[i].low <= visSL || (dir < 0 && r[i].close <= visSL) || visAge >= 72) visOpen = false;
                  else if(dir > 0 && stVal[i] > visSL && stVal[i] < r[i].close - _Point) visSL = stVal[i];
                 }
               else
                 {
                  double askHi = r[i].high + sp_i, askCl = r[i].close + sp_i, stAsk = stVal[i] + sp_i;
                  if(askHi >= visSL || (dir > 0 && askCl >= visSL) || visAge >= 72) visOpen = false;
                  else if(dir < 0 && stAsk < visSL && stAsk > askCl + _Point) visSL = stAsk;
                 }
              }
           }
        }

      // --- Step 2: Compute Flow-Weighted Renyi + Signed Vector on bar i ---
      if(i < InpPEWindow + 2) continue;

      double hRW = 1.0, hRU = 1.0, hSU = 1.0, sD05 = 0.0, jTr = 0.0, jRv = 0.0;
      CalcFlowRenyiDecomposition(pat, wFlow, i, InpPEWindow, hRW, hRU, hSU, sD05, jTr, jRv);
      double vR    = CalcNormVarFromATR(r, atr, i, InpPEWindow);
      double zStr  = (r[i].close - ema24) / MathMax(atr[i], _Point);
      double rng_i = MathMax(r[i].high - r[i].low, _Point);
      double clv_i = ((r[i].close - r[i].low) - (r[i].high - r[i].close)) / rng_i;

      // Record Entropy Channel for closed bar drawing (EMA24 +/- InpEntropyChanMult * BV14, colored by H_0.5/D_0.5)
      double chHalf = InpEntropyChanMult * volUnit_i;
      chMid[i] = ema24;
      chUp[i]  = ema24 + chHalf;
      chLo[i]  = ema24 - chHalf;
      if(hRW <= highRenyi && sD05 >= 0.12)       chState[i] = 1;   // направленная неэффективность ВВЕРХ
      else if(hRW <= highRenyi && sD05 <= -0.12) chState[i] = -1;  // направленная неэффективность ВНИЗ
      else                                       chState[i] = 0;   // равновесие / шум / пила

      if(i == n - 1)
        {
         gLiveRenyiW  = hRW;
         gLiveSignedD = sD05;
         continue;
        }

      // Causal EDE-Flow update on closed bars: fold sample src = i - edeHoriz ONLY after 6 bars matured!
      int srcEde = i - edeHoriz;
      if(srcEde >= InpPEWindow + 4 && edeCellArr[srcEde] >= 0 && atr[srcEde] > _Point)
        {
         int    csE  = edeCellArr[srcEde];
         double fwd6 = (r[i].close - r[srcEde].close) / atr[srcEde];
         edeSum[csE] = edeSum[csE] * edeDecay + fwd6;
         edeSq[csE]  = edeSq[csE]  * edeDecay + fwd6 * fwd6;
         edePos[csE] = edePos[csE] * edeDecay + ((fwd6 > 0.0) ? 1.0 : ((fwd6 < 0.0) ? 0.0 : 0.5));
         edeN[csE]   = edeN[csE]   * edeDecay + 1.0;
        }
      double q4_i = (i >= 4) ? ((r[i].close - r[i - 4].close) / MathMax(atr[i], _Point)) : 0.0;
      edeCellArr[i] = EDECell(q4_i, hRW);

      // Evaluate causal signals on closed bars (i <= n - 2)
      bool sessOK   = AllowSessionBar(r[i].time);
      bool spOK     = (atr[i] > _Point && (InpMaxSpreadATR <= 0.0 || sp_i <= atr[i] * InpMaxSpreadATR));
      bool isCalm   = (i == n - 2 && gHawkesValid) ? (gHawkesI < InpHawkesStorm) : ((double)bigRunSum < locCut);

      int rawTrendDir = 0;
      if(isCalm && vR >= InpMinNormVar && (hRW <= highRenyi || hSU <= baseShan) && MathAbs(sD05) >= InpMinSignedRenyi)
         rawTrendDir = (sD05 > 0.0) ? 1 : -1;

      bool freshTrendIgn = (rawTrendDir != 0 && (rawTrendDir != prevRawTrendDir || (dir != prevD && dir == rawTrendDir)));
      prevRawTrendDir = rawTrendDir;

      int rawFadeDir = 0;
      if(InpSignMode == MODE_DUAL_AUTO && hRW >= InpFadeMinRenyi)
        {
         if(zStr <= -InpFadeZStretch && (pat[i] == 2 || pat[i] == 3) && clv_i >= 0.25)
            rawFadeDir = 1;
         else if(zStr >= InpFadeZStretch && (pat[i] == 4 || pat[i] == 1) && clv_i <= -0.25)
            rawFadeDir = -1;
        }

      // Compute closed-bar 10-bar box absorption & calm non-breakout entries (Modes 4 & 5)
      bool   inPrevBox_i = false;
      double calmFlow_i  = 0.0;
      double fCLV_i      = 0.0;
      double fD10_i      = 0.0;
      double fJRev_i     = 0.0;
      double zVWAP_i     = 0.0;
      if(i >= InpBreakoutBars + 2)
        {
         int pStart = i - InpBreakoutBars;
         double pHi = r[pStart].high, pLo = r[pStart].low;
         for(int kp = pStart + 1; kp < i; kp++)
           {
            if(r[kp].high > pHi) pHi = r[kp].high;
            if(r[kp].low  < pLo) pLo = r[kp].low;
           }
         inPrevBox_i = (r[i].close <= pHi && r[i].close >= pLo);

         int bStart_i = i - InpBreakoutBars + 1;
         double sumVC_i = 0.0, sumTypV_i = 0.0, sumVV_i = 0.0;
         for(int kb = bStart_i; kb <= i; kb++)
           {
            double vv_k   = MathMax((double)r[kb].tick_volume, 1.0);
            double rngK   = MathMax(r[kb].high - r[kb].low, _Point);
            double clvK   = ((r[kb].close - r[kb].low) - (r[kb].high - r[kb].close)) / rngK;
            double typK   = (r[kb].high + r[kb].low + r[kb].close) / 3.0;
            sumVC_i   += vv_k * clvK;
            sumTypV_i += vv_k * typK;
            sumVV_i   += vv_k;
           }
         fCLV_i = (sumVV_i > 0.0) ? (sumVC_i / sumVV_i) : 0.0;
         double vwap_i = (sumVV_i > 0.0) ? (sumTypV_i / sumVV_i) : r[i].close;
         zVWAP_i = (r[i].close - vwap_i) / MathMax(atr[i], _Point);

         int fastW_i = MathMax(6, MathMin(InpPEWindow, InpBreakoutBars));
         double fRW_i = 1.0, fRU_i = 1.0, fSU_i = 1.0, fJT_i = 0.0;
         CalcFlowRenyiDecomposition(pat, wFlow, i, fastW_i, fRW_i, fRU_i, fSU_i, fD10_i, fJT_i, fJRev_i);
         calmFlow_i = 0.55 * fCLV_i + 0.45 * fD10_i;
        }

      bool upExh_i = (hRW <= highRenyi && sD05 >= 0.12);
      bool dnExh_i = (hRW <= highRenyi && sD05 <= -0.12);

      // Advance strictly closed HTF pointer (h4CloseTm[h4Ptr] <= barCloseTime)
      double htfD_i = 0.0, htfH_i = 1.0;
      int    htfE_i = 0;
      if(hasHTF)
        {
         datetime barCloseTm = r[i].time + pSec;
         while(h4Ptr + 1 < n4 && h4CloseTm[h4Ptr + 1] <= barCloseTm)
            h4Ptr++;
         if(h4Ptr >= InpPEWindow + 2)
           {
            htfD_i = h4D05[h4Ptr];
            htfH_i = h4H05[h4Ptr];
            htfE_i = (h4EmaDir[h4Ptr] >= 0.0) ? 1 : -1;
           }
        }
      bool htfReady_i = (hasHTF && h4Ptr >= InpPEWindow + 2);
      // Soft H4 gate: allow intraday trades when H4 is flat (|D_0.5| < 0.06),
      // block only when H4 strongly opposes, and promote aligned setups to Tier 2!
      bool htfAllowUp = (!InpUseHTFGate || !htfReady_i || htfD_i > -0.06);
      bool htfAllowDn = (!InpUseHTFGate || !htfReady_i || htfD_i <  0.06);
      bool htfSyncUp  = (htfReady_i && htfD_i >=  0.04);
      bool htfSyncDn  = (htfReady_i && htfD_i <= -0.04);

      // Mode 4: Early Inside-Box Flow + H4 D_0.5 alignment (PF 1.54 EUR / 1.86 XAU / 1.61 BTC on OOS 2026!)
      int rawEarlyDir = 0;
      if(InpEnableCalmEntries && isCalm && inPrevBox_i)
        {
         if(calmFlow_i >= InpCalmFlowThr && !upExh_i && htfAllowUp)       rawEarlyDir = 1;
         else if(calmFlow_i <= -InpCalmFlowThr && !dnExh_i && htfAllowDn) rawEarlyDir = -1;
        }
      bool freshEarly = (rawEarlyDir != 0 && rawEarlyDir != prevRawEarlyDir);
      prevRawEarlyDir = rawEarlyDir;

      // Mode 5: Calm Trend Pullback (Daily VWAP on FX/Metals -> 6/6 green! / EMA14 on 24/7 crypto)
      double pullLvl_i = useVWAPRef ? curVWAP : ema14;
      int rawPullDir = 0;
      if(InpEnableCalmEntries && isCalm && hRW <= MathMin(0.95, highRenyi + 0.01))
        {
         if(sD05 >= 0.12 && r[i].low <= pullLvl_i + InpPullbackTouchATR * atr[i] && r[i].close > pullLvl_i && clv_i >= 0.20 && htfAllowUp)
            rawPullDir = 1;
         else if(sD05 <= -0.12 && r[i].high >= pullLvl_i - InpPullbackTouchATR * atr[i] && r[i].close < pullLvl_i && clv_i <= -0.20 && htfAllowDn)
            rawPullDir = -1;
        }
      bool freshPull = (rawPullDir != 0 && rawPullDir != prevRawPullDir);
      prevRawPullDir = rawPullDir;

      // Current causal Bayesian posteriors shrunk toward negative spread-cost random-walk prior
      double spAtr_i = MathMin(0.50, sp_i / MathMax(atr[i], _Point));
      double erPrior = -spAtr_i;
      double postTr  = (trEffN >= 8.0) ? ((trSumR + priorN * erPrior) / (trEffN + priorN)) : 0.05;
      double postFd  = (fdEffN >= 8.0) ? ((fdSumR + priorN * erPrior) / (fdEffN + priorN)) : 0.0;
      double postEr3 = (er3EffN >= 6.0) ? ((er3SumR + priorN * erPrior) / (er3EffN + priorN)) : 0.06;
      double postPl  = (plEffN >= 6.0) ? ((plSumR + priorN * erPrior) / (plEffN + priorN)) : 0.08;
      double wrTr    = (trEffN >= 1.0) ? ((trSumW + priorN * 0.36) / (trEffN + priorN) * 100.0) : 38.0;
      double wrFd    = (fdEffN >= 1.0) ? ((fdSumW + priorN * 0.38) / (fdEffN + priorN) * 100.0) : 40.0;
      double wrEr3   = (er3EffN >= 1.0) ? ((er3SumW + priorN * 0.34) / (er3EffN + priorN) * 100.0) : 35.0;
      double wrPl    = (plEffN >= 1.0) ? ((plSumW + priorN * 0.38) / (plEffN + priorN) * 100.0) : 38.0;

      // Open virtual learning episodes (non-overlapping, independent of E[R] gate so calibration keeps learning!)
      if(sessOK && spOK && i >= 60)
        {
         if(freshTrendIgn && !ep1Open)
           {
            double sl1 = 0.0, tp1 = 0.0, rd1 = 0.0;
            ComputeTrendLevels(rawTrendDir, r[i].close, sp_i, atr[i], dir, stVal[i], sl1, tp1, rd1);
            ep1Open  = true; ep1Side = rawTrendDir; ep1Age = 0;
            ep1Entry = (rawTrendDir > 0) ? (r[i].close + sp_i) : r[i].close;
            ep1RDist = rd1;  ep1SL   = sl1;
           }
         if(rawFadeDir != 0 && !ep2Open)
           {
            double rd2 = 1.2 * atr[i];
            ep2Open  = true; ep2Side = rawFadeDir; ep2Age = 0;
            ep2Entry = (rawFadeDir > 0) ? (r[i].close + sp_i) : r[i].close;
            ep2RDist = rd2;
            ep2SL    = (rawFadeDir > 0) ? (ep2Entry - rd2) : (ep2Entry + rd2);
            ep2TP    = (rawFadeDir > 0) ? (ep2Entry + 2.0 * atr[i]) : (ep2Entry - 2.0 * atr[i]);
           }
         if(freshEarly && !ep3Open)
           {
            double sl3 = 0.0, tp3 = 0.0, rd3 = 0.0;
            ComputeTrendLevels(rawEarlyDir, r[i].close, sp_i, volUnit_i, dir, stVal[i], sl3, tp3, rd3);
            ep3Open  = true; ep3Side = rawEarlyDir; ep3Age = 0;
            ep3Entry = (rawEarlyDir > 0) ? (r[i].close + sp_i) : r[i].close;
            ep3RDist = rd3;  ep3SL   = sl3;
           }
         if(freshPull && !ep4Open)
           {
            double sl4 = 0.0, tp4 = 0.0, rd4 = 0.0;
            ComputeTrendLevels(rawPullDir, r[i].close, sp_i, volUnit_i, dir, stVal[i], sl4, tp4, rd4);
            ep4Open  = true; ep4Side = rawPullDir; ep4Age = 0;
            ep4Entry = (rawPullDir > 0) ? (r[i].close + sp_i) : r[i].close;
            ep4RDist = rd4;  ep4SL   = sl4;
           }
        }

      // Decide bar's predictive recommendation & tier (Calm entries preferred on pullback/early box!)
      int    barSide = 0, barMode = 0, barTier = 0;
      double barER   = 0.0, barWR = 0.0;

      if(rawPullDir != 0 && postPl >= 0.0)
        {
         barSide = rawPullDir; barMode = 5; barER = postPl; barWR = wrPl;
         bool htfSync = (rawPullDir > 0) ? htfSyncUp : htfSyncDn;
         barTier = (postPl >= InpTier2ExpectedR || htfSync) ? 2 : 1;
        }
      else if(rawEarlyDir != 0 && postEr3 >= 0.0)
        {
         barSide = rawEarlyDir; barMode = 4; barER = postEr3; barWR = wrEr3;
         bool htfSync = (rawEarlyDir > 0) ? htfSyncUp : htfSyncDn;
         barTier = (postEr3 >= InpTier2ExpectedR || htfSync || MathAbs(calmFlow_i) >= InpCalmFlowThr + 0.12) ? 2 : 1;
        }
      else if(rawTrendDir != 0 && postTr >= InpMinExpectedR)
        {
         barSide = rawTrendDir; barMode = 1; barER = postTr; barWR = wrTr;
         barTier = (postTr >= InpTier2ExpectedR && hRW <= highRenyi && MathAbs(sD05) >= 0.20) ? 2 : 1;
        }
      else if(rawFadeDir != 0 && postFd >= InpMinExpectedR)
        {
         barSide = rawFadeDir; barMode = 2; barER = postFd; barWR = wrFd;
         barTier = (postFd >= InpTier2ExpectedR) ? 2 : 1;
        }

      // Discrete entry arrow & signal trigger (non-overlapping when InpOneArrowAtATime=true)
      bool fireArrow = ((barMode == 5 && freshPull) || (barMode == 4 && freshEarly) ||
                        (barMode == 1 && freshTrendIgn) || (barMode == 2 && rawFadeDir != 0))
                       && barTier >= 1 && sessOK && spOK && (!InpOneArrowAtATime || !visOpen);
      if(fireArrow)
        {
         gLastSigDir  = barSide;
         gLastSigTier = barTier;
         gLastSigMode = barMode;
         gLastSigTime = r[i].time;

         if(InpOneArrowAtATime)
           {
            visOpen = true;
            visSide = barSide;
            visMode = barMode;
            visAge  = 0;
            if(barMode == 2)
              {
               double entryV = (barSide > 0) ? (r[i].close + sp_i) : r[i].close;
               double rdV    = 1.2 * atr[i];
               visSL = (barSide > 0) ? (entryV - rdV) : (entryV + rdV);
               visTP = (barSide > 0) ? (entryV + 2.0 * atr[i]) : (entryV - 2.0 * atr[i]);
              }
            else
              {
               double slV = 0.0, tpV = 0.0, rdV = 0.0;
               ComputeTrendLevels(barSide, r[i].close, sp_i, (barMode >= 4 ? volUnit_i : atr[i]), dir, stVal[i], slV, tpV, rdV);
               visSL = slV;
               visTP = tpV;
              }
           }

         if(InpDrawChartOverlay && i >= drawFrom)
           {
            string aName = StringFormat("%sOV_AR_%I64d", PREFIX_OBJ, (long)r[i].time);
            double pad   = 0.35 * atr[i];
            string mTag  = (barMode == 5) ? (useVWAPRef ? "M5 Откат VWAP" : "M5 Откат EMA14")
                         : ((barMode == 4) ? "M4 EarlyBox"
                         : ((barMode == 2) ? "M2 Fade (возврат)" : "M1 Пробой"));
            bool   stSync = (barSide * dir > 0);
            string stTag  = stSync ? "ST ✓ по тренду" : "Контр-ST (ранний разворот)";
            string tip    = StringFormat("%s %s | %s | Tier %d\nD0.5=%+.2f | H0.5=%.2f | E[R]=%+.2fR",
                                         mTag, (barSide > 0 ? "BUY" : "SELL"), stTag, barTier,
                                         sD05, hRW, barER);
            if(barSide > 0)
              {
               ObjectCreate(0, aName, OBJ_ARROW_BUY, 0, r[i].time, r[i].low - pad);
               color cBuy = (barMode == 5) ? clrDeepSkyBlue : ((barMode == 4) ? clrSpringGreen : ((barMode == 2) ? clrAqua : ((barTier == 2) ? clrLimeGreen : clrDodgerBlue)));
               ObjectSetInteger(0, aName, OBJPROP_COLOR, cBuy);
               ObjectSetInteger(0, aName, OBJPROP_WIDTH, (barTier == 2 || barMode >= 4) ? 2 : 1);
               ObjectSetInteger(0, aName, OBJPROP_ANCHOR, ANCHOR_TOP);
               ObjectSetInteger(0, aName, OBJPROP_BACK, true);
               ObjectSetInteger(0, aName, OBJPROP_SELECTABLE, false);
               ObjectSetString(0, aName, OBJPROP_TOOLTIP, tip);
              }
            else
              {
               ObjectCreate(0, aName, OBJ_ARROW_SELL, 0, r[i].time, r[i].high + pad);
               color cSell = (barMode == 5) ? clrGold : ((barMode == 4) ? clrCoral : ((barMode == 2) ? clrViolet : ((barTier == 2) ? clrTomato : clrOrange)));
               ObjectSetInteger(0, aName, OBJPROP_COLOR, cSell);
               ObjectSetInteger(0, aName, OBJPROP_WIDTH, (barTier == 2 || barMode >= 4) ? 2 : 1);
               ObjectSetInteger(0, aName, OBJPROP_ANCHOR, ANCHOR_BOTTOM);
               ObjectSetInteger(0, aName, OBJPROP_BACK, true);
               ObjectSetInteger(0, aName, OBJPROP_SELECTABLE, false);
               ObjectSetString(0, aName, OBJPROP_TOOLTIP, tip);
              }
           }
        }

      // Snapshot state of the latest closed bar (n - 2)
      if(i == n - 2)
        {
         gSTDir        = dir;
         gSTBand       = NormalizeDouble(stVal[i], _Digits);
         gATR          = atr[i];
         gClosedClose  = r[i].close;
         gClosedRenyiW = hRW;
         gClosedRenyiU = hRU;
         gClosedShanU  = hSU;
         gClosedVar    = vR;
         gSignedD05    = sD05;
         gJTrend       = jTr;
         gJRev         = jRv;
         gZStretch     = zStr;
         gCLV          = clv_i;
         gOrdinalPat   = pat[i];

         gTrEffN       = trEffN;
         gTrWinPct     = wrTr;
         gTrPostER     = postTr;
         gFdEffN       = fdEffN;
         gFdWinPct     = wrFd;
         gFdPostER     = postFd;
         gEarlyEffN    = er3EffN;
         gEarlyWinPct  = wrEr3;
         gEarlyPostER  = postEr3;
         gPullEffN     = plEffN;
         gPullWinPct   = wrPl;
         gPullPostER   = postPl;
         gCalmFlow10   = calmFlow_i;
         gEMA14        = NormalizeDouble(ema14, _Digits);
         gDailyVWAP    = NormalizeDouble(curVWAP, _Digits);
         gBV14         = bv[i];
         gVolUnit      = volUnit_i;
         gUseVWAPNow   = useVWAPRef;
         gInPrevBox    = inPrevBox_i;
         gHtfReady     = htfReady_i;
         gHtfD05       = htfD_i;
         gHtfH05       = htfH_i;
         gHtfEmaDir    = htfE_i;

         gPredSide     = barSide;
         gPredMode     = barMode;
         gClosedTier   = barTier;
         gPredER       = barER;
         gPredWR       = barWR;
         gUpExhausted  = (hRW <= highRenyi && sD05 >= 0.12);
         gDnExhausted  = (hRW <= highRenyi && sD05 <= -0.12);
         gW25Exhausted = (gUpExhausted || gDnExhausted);

         // Snapshot EDE-Flow 6-bar conditional state forecast & t-stat
         int curEde = edeCellArr[i];
         if(curEde >= 0 && edeN[curEde] >= 45.0)
           {
            double en    = edeN[curEde];
            double meanE = edeSum[curEde] / en;
            double varE  = MathMax(1e-12, edeSq[curEde] / en - meanE * meanE);
            double seE   = MathSqrt(varE / en);
            gEdeReady    = true;
            gEdeEffN     = en;
            gEdeMuATR    = meanE;
            gEdeTStat    = (seE > 0.0) ? (meanE / seE) : 0.0;
            gEdeProbUp   = (edePos[curEde] + 15.0 * 0.5) / (en + 15.0);
           }
         else
           {
            gEdeReady    = false;
            gEdeEffN     = (curEde >= 0) ? edeN[curEde] : 0.0;
            gEdeMuATR    = 0.0;
            gEdeTStat    = 0.0;
            gEdeProbUp   = 0.5;
           }

         // Structural 10-bar breakout box & hidden volume absorption on closed bars [i - InpBreakoutBars + 1 .. i]
         int bStart = MathMax(0, i - InpBreakoutBars + 1);
         double bHi = r[i].high, bLo = r[i].low;
         double sumVC = 0.0, sumTypV = 0.0, sumVV = 0.0;
         for(int kb = bStart; kb <= i; kb++)
           {
            if(r[kb].high > bHi) bHi = r[kb].high;
            if(r[kb].low  < bLo) bLo = r[kb].low;
            double vv   = MathMax((double)r[kb].tick_volume, 1.0);
            double rngK = MathMax(r[kb].high - r[kb].low, _Point);
            double clvK = ((r[kb].close - r[kb].low) - (r[kb].high - r[kb].close)) / rngK;
            double typK = (r[kb].high + r[kb].low + r[kb].close) / 3.0;
            sumVC   += vv * clvK;
            sumTypV += vv * typK;
            sumVV   += vv;
           }
         gBoxHigh   = NormalizeDouble(bHi, _Digits);
         gBoxLow    = NormalizeDouble(bLo, _Digits);
         gFlowCLV10 = (sumVV > 0.0) ? (sumVC / sumVV) : 0.0;
         double vwap10 = (sumVV > 0.0) ? (sumTypV / sumVV) : r[i].close;
         gZVWAP10   = (r[i].close - vwap10) / MathMax(atr[i], _Point);

         int fastW = MathMax(6, MathMin(InpPEWindow, InpBreakoutBars));
         double fRW = 1.0, fRU = 1.0, fSU = 1.0, fJT = 0.0;
         CalcFlowRenyiDecomposition(pat, wFlow, i, fastW, fRW, fRU, fSU, gFastD10, fJT, gFastJRev10);
         gFlowScore = 0.45 * gFlowCLV10 + 0.35 * gFastD10 + 0.20 * SafeTanh(gZVWAP10);

         // Compute active stop & target for HUD lot sizing
         int refSide = (barSide != 0) ? barSide : ((sD05 >= 0.0) ? 1 : -1);
         if(barMode == 2)
           {
            double entryRef = (refSide > 0) ? (r[i].close + liveSpread) : r[i].close;
            gActiveStop = NormalizeDouble((refSide > 0) ? (entryRef - 1.2 * atr[i]) : (entryRef + 1.2 * atr[i]), _Digits);
            gActiveTP   = NormalizeDouble((refSide > 0) ? (entryRef + 2.0 * atr[i]) : (entryRef - 2.0 * atr[i]), _Digits);
           }
         else
           {
            double rd = 0.0;
            ComputeTrendLevels(refSide, r[i].close, liveSpread, atr[i], dir, stVal[i], gActiveStop, gActiveTP, rd);
           }
        }
     }

   if(InpDrawChartOverlay)
     {
      if(InpDrawEntropyChannel)
        {
         for(int i = MathMax(drawFrom, 1); i <= n - 2; i++)
           {
            if(chMid[i - 1] <= 0.0 || chMid[i] <= 0.0) continue;
            color cBand = (chState[i] > 0) ? clrMediumSeaGreen : ((chState[i] < 0) ? clrIndianRed : clrSlateGray);
            color cMid  = (chState[i] > 0) ? clrDarkGreen      : ((chState[i] < 0) ? clrMaroon    : clrDimGray);

            string uName = StringFormat("%sOV_ECU_%d", PREFIX_OBJ, i);
            ObjectCreate(0, uName, OBJ_TREND, 0, r[i - 1].time, chUp[i - 1], r[i].time, chUp[i]);
            ObjectSetInteger(0, uName, OBJPROP_RAY_RIGHT, false);
            ObjectSetInteger(0, uName, OBJPROP_RAY_LEFT, false);
            ObjectSetInteger(0, uName, OBJPROP_COLOR, cBand);
            ObjectSetInteger(0, uName, OBJPROP_WIDTH, (chState[i] != 0) ? 2 : 1);
            ObjectSetInteger(0, uName, OBJPROP_STYLE, (chState[i] != 0) ? STYLE_SOLID : STYLE_DOT);
            ObjectSetInteger(0, uName, OBJPROP_BACK, true);
            ObjectSetInteger(0, uName, OBJPROP_SELECTABLE, false);

            string lName = StringFormat("%sOV_ECL_%d", PREFIX_OBJ, i);
            ObjectCreate(0, lName, OBJ_TREND, 0, r[i - 1].time, chLo[i - 1], r[i].time, chLo[i]);
            ObjectSetInteger(0, lName, OBJPROP_RAY_RIGHT, false);
            ObjectSetInteger(0, lName, OBJPROP_RAY_LEFT, false);
            ObjectSetInteger(0, lName, OBJPROP_COLOR, cBand);
            ObjectSetInteger(0, lName, OBJPROP_WIDTH, (chState[i] != 0) ? 2 : 1);
            ObjectSetInteger(0, lName, OBJPROP_STYLE, (chState[i] != 0) ? STYLE_SOLID : STYLE_DOT);
            ObjectSetInteger(0, lName, OBJPROP_BACK, true);
            ObjectSetInteger(0, lName, OBJPROP_SELECTABLE, false);

            string mName = StringFormat("%sOV_ECM_%d", PREFIX_OBJ, i);
            ObjectCreate(0, mName, OBJ_TREND, 0, r[i - 1].time, chMid[i - 1], r[i].time, chMid[i]);
            ObjectSetInteger(0, mName, OBJPROP_RAY_RIGHT, false);
            ObjectSetInteger(0, mName, OBJPROP_RAY_LEFT, false);
            ObjectSetInteger(0, mName, OBJPROP_COLOR, cMid);
            ObjectSetInteger(0, mName, OBJPROP_WIDTH, 1);
            ObjectSetInteger(0, mName, OBJPROP_STYLE, STYLE_DOT);
            ObjectSetInteger(0, mName, OBJPROP_BACK, true);
            ObjectSetInteger(0, mName, OBJPROP_SELECTABLE, false);
           }
        }

      if(InpDrawSuperTrend)
        {
         for(int i = MathMax(drawFrom, 1); i <= n - 2; i++)
           {
            if(stDir[i] != stDir[i - 1]) continue;
            string sName = StringFormat("%sOV_ST_%d", PREFIX_OBJ, i);
            ObjectCreate(0, sName, OBJ_TREND, 0, r[i - 1].time, stVal[i - 1], r[i].time, stVal[i]);
            ObjectSetInteger(0, sName, OBJPROP_RAY_RIGHT, false);
            ObjectSetInteger(0, sName, OBJPROP_RAY_LEFT, false);
            ObjectSetInteger(0, sName, OBJPROP_COLOR, (stDir[i] > 0) ? clrLimeGreen : clrTomato);
            ObjectSetInteger(0, sName, OBJPROP_WIDTH, 2);
            ObjectSetInteger(0, sName, OBJPROP_BACK, true);
            ObjectSetInteger(0, sName, OBJPROP_SELECTABLE, false);
           }
        }

      string slLine = PREFIX_OBJ + "OV_SL_LINE";
      double drawSL = (gPredSide != 0) ? gActiveStop : gSTBand;
      if(ObjectFind(0, slLine) < 0)
        {
         ObjectCreate(0, slLine, OBJ_HLINE, 0, 0, drawSL);
         ObjectSetInteger(0, slLine, OBJPROP_STYLE, STYLE_DOT);
         ObjectSetInteger(0, slLine, OBJPROP_WIDTH, 1);
         ObjectSetInteger(0, slLine, OBJPROP_SELECTABLE, false);
        }
      ObjectSetInteger(0, slLine, OBJPROP_BACK, true);
      ObjectSetDouble(0, slLine, OBJPROP_PRICE, drawSL);
      int colSide = (gPredSide != 0) ? gPredSide : gSTDir;
      ObjectSetInteger(0, slLine, OBJPROP_COLOR, (colSide > 0) ? clrLimeGreen : clrTomato);

      if(gBoxHigh > 0.0 && gBoxLow > 0.0)
        {
         bool stormNow = (gHawkesValid && gHawkesI >= InpHawkesStorm);
         string bhName = PREFIX_OBJ + "OV_BOX_HI";
         string blName = PREFIX_OBJ + "OV_BOX_LO";
         datetime tBox0 = r[MathMax(0, n - 1 - InpBreakoutBars)].time;
         datetime tBox1 = r[n - 1].time;
         ObjectCreate(0, bhName, OBJ_TREND, 0, tBox0, gBoxHigh, tBox1, gBoxHigh);
         ObjectSetInteger(0, bhName, OBJPROP_RAY_RIGHT, true);
         ObjectSetInteger(0, bhName, OBJPROP_STYLE, STYLE_DASH);
         ObjectSetInteger(0, bhName, OBJPROP_COLOR, (gUpExhausted || stormNow) ? clrGray : clrDeepSkyBlue);
         ObjectSetInteger(0, bhName, OBJPROP_BACK, true);
         ObjectSetInteger(0, bhName, OBJPROP_SELECTABLE, false);

         ObjectCreate(0, blName, OBJ_TREND, 0, tBox0, gBoxLow, tBox1, gBoxLow);
         ObjectSetInteger(0, blName, OBJPROP_RAY_RIGHT, true);
         ObjectSetInteger(0, blName, OBJPROP_STYLE, STYLE_DASH);
         ObjectSetInteger(0, blName, OBJPROP_COLOR, (gDnExhausted || stormNow) ? clrGray : clrHotPink);
         ObjectSetInteger(0, blName, OBJPROP_BACK, true);
         ObjectSetInteger(0, blName, OBJPROP_SELECTABLE, false);
        }

      if(gDailyVWAP > 0.0 && gUseVWAPNow)
        {
         string vwLine = PREFIX_OBJ + "OV_VWAP";
         ObjectCreate(0, vwLine, OBJ_HLINE, 0, 0, gDailyVWAP);
         ObjectSetInteger(0, vwLine, OBJPROP_STYLE, STYLE_DOT);
         ObjectSetInteger(0, vwLine, OBJPROP_WIDTH, 1);
         ObjectSetInteger(0, vwLine, OBJPROP_COLOR, clrGold);
         ObjectSetInteger(0, vwLine, OBJPROP_BACK, true);
         ObjectSetInteger(0, vwLine, OBJPROP_SELECTABLE, false);
        }

      // Refresh HUD objects after recreating chart overlays so HUD always stays top-most in Z-order
      ObjectsDeleteAll(0, PREFIX_OBJ + "HUD_");
     }
  }

//+------------------------------------------------------------------+
string CleanTFName()
  {
   string s = EnumToString(_Period);
   StringReplace(s, "PERIOD_", "");
   return(s);
  }

//+------------------------------------------------------------------+
void PanelOrigin(int boxW, int boxH, int &px, int &py)
  {
   int cw = (int)ChartGetInteger(0, CHART_WIDTH_IN_PIXELS, 0);
   int ch = (int)ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS, 0);
   bool right  = (InpCorner == CORNER_RIGHT_UPPER || InpCorner == CORNER_RIGHT_LOWER);
   bool bottom = (InpCorner == CORNER_LEFT_LOWER  || InpCorner == CORNER_RIGHT_LOWER);
   px = (right  && cw > boxW + InpOffsetX) ? (cw - boxW - InpOffsetX) : InpOffsetX;
   py = (bottom && ch > boxH + InpOffsetY) ? (ch - boxH - InpOffsetY) : InpOffsetY;
  }

//+------------------------------------------------------------------+
void CheckBarAlerts()
  {
   if(!InpAlertSignals) return;
   datetime closedTime = iTime(_Symbol, _Period, 1);
   if(closedTime == 0 || closedTime == gLastAlert) return;

   if(gLastSigTime == closedTime && gLastSigDir != 0)
     {
      gLastAlert = closedTime;
      string sideRu   = (gLastSigDir > 0) ? "ПОКУПКА (BUY)" : "ПРОДАЖА (SELL)";
      string lvlName = gUseVWAPNow ? "VWAP дня" : "EMA14";
      string kindRu  = "базовый сигнал";
      if(gLastSigMode == 5)      kindRu = "спокойный откат к " + lvlName + " в тренде";
      else if(gLastSigMode == 4) kindRu = "ранний вход внутри коробки до пробоя";
      else if(gLastSigMode == 2) kindRu = "возврат после перегрева в шуме";
      else if(gLastSigTier >= 2) kindRu = "сильный трендовый перекос";
      double riskPct  = (gLastSigTier >= 2) ? (InpBaseRiskPct * InpTier2Mult) : InpBaseRiskPct;
      double entryRef = (gLastSigDir > 0) ? SymbolInfoDouble(_Symbol, SYMBOL_ASK)
                                          : SymbolInfoDouble(_Symbol, SYMBOL_BID);
      double stopDist = MathAbs(entryRef - gActiveStop);
      double lot      = CalcSuggestedLot(stopDist, riskPct);
      double rUsd     = RiskMoneyForLot(lot, stopDist);
      Alert(StringFormat("[Советник] %s %s: %s (%s) | Лот: %.2f (риск $%.0f) | Стоп: %s | Цель: %s",
                         _Symbol, CleanTFName(), sideRu, kindRu, lot, rUsd,
                         DoubleToString(gActiveStop, _Digits), DoubleToString(gActiveTP, _Digits)));
      if(InpSoundAlert) PlaySound("alert.wav");
      return;
     }

   int mDir = 0; double mVol = 0, mPnl = 0, mSL = 0;
   InspectManualPositions(mDir, mVol, mPnl, mSL);
   if(mDir != 0 && ((gPredSide != 0 && gPredSide != mDir) || mDir != gSTDir))
     {
      gLastAlert = closedTime;
      Alert(StringFormat("[Советник] %s %s: ВНИМАНИЕ! Рынок развернулся против вашей сделки (%s %.2f лота, P/L: %+.2f $) — рекомендуется выход!",
                         _Symbol, CleanTFName(), (mDir > 0 ? "BUY" : "SELL"), mVol, mPnl));
      if(InpSoundAlert) PlaySound("alert2.wav");
     }
  }

//+------------------------------------------------------------------+
double LossTickValue()
  {
   double v = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(v <= 0.0) v = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   return(v);
  }

//+------------------------------------------------------------------+
double RiskMoneyForLot(double lot, double stopDistPrice)
  {
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = LossTickValue();
   if(tickSize <= 0.0 || tickVal <= 0.0 || lot <= 0.0 || stopDistPrice <= 0.0)
      return(0.0);
   return(lot * (stopDistPrice / tickSize) * tickVal);
  }

//+------------------------------------------------------------------+
double CalcSuggestedLot(double stopDistPrice, double riskPct)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0.0) stepLot = 0.01;

   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = LossTickValue();
   double floorATR = (gPredMode == 2) ? (gATR * 1.1) : (gATR * 1.5);
   double effDist  = MathMax(stopDistPrice, floorATR);
   if(tickSize <= 0.0 || tickVal <= 0.0 || effDist <= 0.0)
      return(minLot);

   double riskMoney   = AccountInfoDouble(ACCOUNT_BALANCE) * (riskPct / 100.0);
   double moneyPerLot = (effDist / tickSize) * tickVal;
   if(moneyPerLot <= 0.0) return(minLot);

   double raw = MathFloor((riskMoney / moneyPerLot) / stepLot) * stepLot;
   return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(raw, 2))));
  }

//+------------------------------------------------------------------+
void InspectManualPositions(int &netDir, double &totVol, double &totPnl, double &curSL)
  {
   netDir = 0; totVol = 0.0; totPnl = 0.0; curSL = 0.0;
   double signedVol = 0.0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      long pt  = PositionGetInteger(POSITION_TYPE);
      double v = PositionGetDouble(POSITION_VOLUME);
      signedVol += (pt == POSITION_TYPE_BUY) ? v : -v;
      totVol    += v;
      totPnl    += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
      curSL      = PositionGetDouble(POSITION_SL);
     }
   if(signedVol > 0.0001) netDir = 1;
   else if(signedVol < -0.0001) netDir = -1;
  }

//+------------------------------------------------------------------+
void PutRect(string suffix, int x, int y, int w, int h, color bgCol, color brdCol, int brdWidth = 1)
  {
   string name = PREFIX_OBJ + "HUD_" + suffix;
   if(ObjectFind(0, name) < 0)
     {
      ObjectCreate(0, name, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_BORDER_TYPE, BORDER_FLAT);
      ObjectSetInteger(0, name, OBJPROP_BACK, false);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
     }
   ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, name, OBJPROP_YSIZE, h);
   ObjectSetInteger(0, name, OBJPROP_BGCOLOR, bgCol);
   ObjectSetInteger(0, name, OBJPROP_COLOR, (brdWidth > 0) ? brdCol : bgCol);
   ObjectSetInteger(0, name, OBJPROP_WIDTH, brdWidth);
  }

//+------------------------------------------------------------------+
void PutText(string suffix, int x, int y, string text, color col, int fontSize, string fontName)
  {
   string name = PREFIX_OBJ + "HUD_" + suffix;
   if(ObjectFind(0, name) < 0)
     {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
     }
   ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, name, OBJPROP_ANCHOR, ANCHOR_LEFT_UPPER);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetString(0, name, OBJPROP_FONT, fontName);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, fontSize);
   ObjectSetInteger(0, name, OBJPROP_COLOR, col);
   ObjectSetString(0, name, OBJPROP_TEXT, text);
  }

//+------------------------------------------------------------------+
void DelHudObj(string suffix)
  {
   string name = PREFIX_OBJ + "HUD_" + suffix;
   if(ObjectFind(0, name) >= 0)
      ObjectDelete(0, name);
  }

//+------------------------------------------------------------------+
void AddWrapLine(string &arr[], string s)
  {
   int n = ArraySize(arr);
   ArrayResize(arr, n + 1);
   arr[n] = s;
  }

//+------------------------------------------------------------------+
// Wraps text into lines no longer than maxChars (MT5 OBJ_LABEL truncates
// text at 63 characters, so callers pass maxChars <= 58).
int WrapText(string text, int maxChars, string &out[])
  {
   ArrayResize(out, 0);
   string s = text;
   StringTrimLeft(s);
   StringTrimRight(s);
   if(StringLen(s) == 0)
     {
      ArrayResize(out, 1);
      out[0] = "";
      return 1;
     }
   if(StringLen(s) <= maxChars)
     {
      ArrayResize(out, 1);
      out[0] = s;
      return 1;
     }
   string words[];
   int nw = StringSplit(s, StringGetCharacter(" ", 0), words);
   string cur = "";
   for(int i = 0; i < nw; i++)
     {
      string w = words[i];
      if(StringLen(w) > maxChars)
        {
         if(StringLen(cur) > 0)
           {
            AddWrapLine(out, cur);
            cur = "";
           }
         int pos = 0;
         int wl  = StringLen(w);
         while(pos < wl)
           {
            string part = StringSubstr(w, pos, maxChars);
            pos += maxChars;
            if(pos < wl) AddWrapLine(out, part);
            else cur = part;
           }
         continue;
        }
      if(StringLen(cur) == 0)
         cur = w;
      else if(StringLen(cur) + 1 + StringLen(w) <= maxChars)
         cur = cur + " " + w;
      else
        {
         AddWrapLine(out, cur);
         cur = w;
        }
     }
   if(StringLen(cur) > 0) AddWrapLine(out, cur);
   if(ArraySize(out) == 0)
     {
      ArrayResize(out, 1);
      out[0] = s;
     }
   return ArraySize(out);
  }

//+------------------------------------------------------------------+
// Draws wrapped lines as separate OBJ_LABEL objects (suffix, suffix_02..)
// and removes stale continuation labels from previous frames.
void PutTextLines(string suffix, int x, int y, const string &lines[],
                  color col, int fontSize, string fontName, int lineStep,
                  int maxStored = 6)
  {
   int n = ArraySize(lines);
   for(int i = 0; i < maxStored; i++)
     {
      string nm = (i == 0) ? suffix : StringFormat("%s_%02d", suffix, i + 1);
      if(i < n)
         PutText(nm, x, y + i * lineStep, lines[i], col, fontSize, fontName);
      else
         DelHudObj(nm);
     }
  }

//+------------------------------------------------------------------+
void UpdateHUD()
  {
   const string FONT_TITLE = "Trebuchet MS Bold";
   const string FONT_SEMI  = "Segoe UI Semibold";
   const string FONT_BODY  = "Segoe UI";
   const string FONT_MONO  = "Consolas";

   double stMult = 3.5, highRenyi = 0.92, baseShan = 0.92;
   GetActiveParams(stMult, highRenyi, baseShan);

   double bid    = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask    = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double spread = MathMax(0.0, ask - bid);
   double pipSz  = (_Digits == 3 || _Digits == 5) ? (_Point * 10.0) : _Point;
   double spRat  = (gATR > 0.0) ? (spread / gATR * 100.0) : 0.0;
   string spStr  = FormatAbsDelta(spread, pipSz);

   datetime srvNow = TimeCurrent();
   MqlDateTime dt;
   TimeToStruct(srvNow, dt);
   bool is247      = IsCrypto247();
   bool inSess     = AllowSessionBar(srvNow);
   bool eodWarn    = (!is247 && InpFlattenHour > 0 && dt.hour >= InpFlattenHour);
   bool spreadWarn = (gATR > 0.0 && InpMaxSpreadATR > 0.0 && spread > gATR * InpMaxSpreadATR);
   bool stormBlock = (gHawkesValid && gHawkesI >= InpHawkesStorm);
   bool freshSig   = (gLastSigTime == iTime(_Symbol, _Period, 1) && gLastSigDir != 0);
   bool liveBurst  = (gLiveTickSig != 0 && gLiveTickBar == iTime(_Symbol, _Period, 0));

   bool upTrap     = (stormBlock || gUpExhausted);
   bool dnTrap     = (stormBlock || gDnExhausted);

   // Effective signal side & trade levels (unified across live tick-burst and closed-bar signals)
   int  actSide = 0;
   int  actTier = gClosedTier;
   int  actMode = gPredMode; // 1=trend, 2=fade, 3=live tick burst
   if(liveBurst)
     {
      actSide = gLiveTickSig;
      actTier = 2;
      actMode = 3;
     }
   else if(gClosedTier >= 1 && gPredSide != 0)
     {
      actSide = gPredSide;
     }

   // Calibrated Live First-Break Probability of current 10-bar corridor [gBoxLow .. gBoxHigh]
   // Verified OOS 2026 across EURUSD, XAUUSD, BTCUSD (54%->55%, 63%->66%, 74%->79%, 87%->92%)
   double boxPos  = 0.0;
   if(gBoxHigh > gBoxLow + _Point && bid > 0.0)
     {
      if(ask >= gBoxHigh)     boxPos = 1.0;
      else if(bid <= gBoxLow) boxPos = -1.0;
      else                    boxPos = 2.0 * (bid - gBoxLow) / (gBoxHigh - gBoxLow) - 1.0;
     }
   double edeTerm = gEdeReady ? SafeTanh(gEdeMuATR * 3.0) : 0.0;
   double pBoxUp  = MathMax(0.05, MathMin(0.95, 0.50 + 0.35 * boxPos + 0.14 * gFlowScore + 0.08 * edeTerm));

   // Favored predictive direction even BEFORE an entry signal fires
   int favSide = actSide;
   if(favSide == 0)
     {
      if(gEdeReady && MathAbs(gEdeTStat) >= 1.8)
         favSide = (gEdeMuATR >= 0.0) ? 1 : -1;
      else if(gClosedRenyiW >= InpFadeMinRenyi && MathAbs(gZStretch) >= 1.5)
         favSide = (gZStretch > 0.0) ? -1 : 1;
      else if(MathAbs(pBoxUp - 0.50) >= 0.05)
         favSide = (pBoxUp >= 0.50) ? 1 : -1;
      else if(MathAbs(gSignedD05) >= 0.05)
         favSide = (gSignedD05 > 0.0) ? 1 : -1;
      else
         favSide = (gSTDir != 0) ? gSTDir : 1;
     }

   int    refSide  = (actSide != 0) ? actSide : favSide;
   double entryRef = (refSide > 0) ? ask : bid;

   double slPrice  = (gActiveStop > 0.0) ? gActiveStop : gSTBand;
   double tpPrice  = gActiveTP;
   if(actMode == 3 && gATR > _Point)
     {
      double burstDist = MathMax((IsSpikyMetal() ? 1.6 : 2.0) * gATR, spread * 2.5);
      slPrice = NormalizeDouble((actSide > 0) ? (entryRef - burstDist) : (entryRef + burstDist), _Digits);
      tpPrice = NormalizeDouble((actSide > 0) ? (entryRef + 2.0 * burstDist) : (entryRef - 2.0 * burstDist), _Digits);
     }
   else if(actSide == 0 && gATR > _Point)
     {
      double rdTmp = 0.0;
      double vuNow = (InpUseBipowerVol && gVolUnit > _Point) ? gVolUnit : gATR;
      ComputeTrendLevels(refSide, (bid > 0.0 ? bid : gClosedClose), spread, vuNow, gSTDir, gSTBand, slPrice, tpPrice, rdTmp);
     }
   double slDist     = MathAbs(entryRef - slPrice);
   string slDistStr  = FormatAbsDelta(slDist, pipSz);
   bool   stopBehind = (refSide > 0 && bid <= slPrice) || (refSide < 0 && ask >= slPrice);

   bool canEnterNow  = (actSide != 0 && inSess && !spreadWarn && !eodWarn && !stopBehind);

   double balance    = AccountInfoDouble(ACCOUNT_BALANCE);
   double t1Risk     = InpBaseRiskPct;
   double t2Risk     = InpBaseRiskPct * InpTier2Mult;
   double lotT1      = CalcSuggestedLot(slDist, t1Risk);
   double lotT2      = CalcSuggestedLot(slDist, t2Risk);
   double activeRisk = (actTier >= 2) ? t2Risk : t1Risk;
   double activeLot  = (actTier >= 2) ? lotT2 : lotT1;
   double factUsd    = RiskMoneyForLot(activeLot, slDist);
   double activeFact = (balance > 0.0) ? (factUsd / balance * 100.0) : 0.0;
   double baseUsd    = RiskMoneyForLot(lotT1, slDist);
   bool   riskOver   = (activeFact > activeRisk * 1.15);

   // --- 1. HERO BANNER: Every string strictly <= 58 chars (never hits MT5's 63-char OBJ_LABEL limit!) ---
   string actText   = "ВХОД: ВНЕ РЫНКА — СТОРОНА НЕ ДОКАЗАНА";
   string whyText   = "Снос внутри свечей около нуля — смотрим вероятности ниже.";
   color  accentCol = C'148,163,184';
   color  heroBg    = C'24,31,43';

   if(eodWarn)
     {
      actText   = StringFormat("ВХОД ЗАКРЫТ — КОНЕЦ ДНЯ (%02d:00+)", InpFlattenHour);
      whyText   = "Новые сделки не открываем, позиции лучше закрыть.";
      accentCol = C'249,115,22';
     }
   else if(!inSess)
     {
      actText   = "ВХОД: ПАУЗА — ВНЕ АКТИВНОЙ СЕССИИ";
      whyText   = StringFormat("Рабочее окно инструмента: %02d:00–%02d:00 по серверу.",
                               InpSessionStartHour, InpSessionEndHour);
      accentCol = C'100,116,139';
     }
   else if(spreadWarn)
     {
      actText   = "ВХОД ЗАПРЕЩЁН — ДОРОГОЙ СПРЕД";
      whyText   = StringFormat("Спред %s (%.0f%% бара) съедает математический перевес.", spStr, spRat);
      accentCol = C'239,68,68';
      heroBg    = C'38,22,28';
     }
   else if(canEnterNow && actMode == 3)
     {
      actText   = (actSide > 0) ? "ВХОД: ПОКУПАТЬ (BUY) — ИМПУЛЬСНЫЙ ПРОБОЙ!"
                                : "ВХОД: ПРОДАВАТЬ (SELL) — ИМПУЛЬСНЫЙ ПРОБОЙ!";
      whyText   = "Тиковый удар пробил свежий коридор без признаков излёта.";
      accentCol = (actSide > 0) ? C'34,197,94' : C'244,63,94';
      heroBg    = (actSide > 0) ? C'18,40,31'  : C'42,21,28';
     }
   else if(canEnterNow && (actMode == 5 || actMode == 4))
     {
      string sWord = (actSide > 0) ? "ПОКУПАТЬ (BUY)" : "ПРОДАВАТЬ (SELL)";
      if(actMode == 5)
        {
         string lvlName = gUseVWAPNow ? "VWAP ДНЯ" : "EMA14";
         actText   = StringFormat("ВХОД: %s — ОТКАТ К %s", sWord, lvlName);
         whyText   = (actSide > 0)
                     ? StringFormat("Спокойный выкуп провала от %s в живом тренде (без пробоя).", lvlName)
                     : StringFormat("Спокойная продажа отскока от %s в волне вниз (без пробоя).", lvlName);
         accentCol = (actSide > 0) ? C'56,189,248' : C'250,204,21';
         heroBg    = (actSide > 0) ? C'18,36,48'   : C'42,35,18';
        }
      else
        {
         actText   = StringFormat("ВХОД: %s — ВНУТРИ КОРОБКИ", sWord);
         whyText   = (actSide > 0)
                     ? "Скрытый набор объёма набрал силу до пробоя верха (спокойный ранний вход)."
                     : "Скрытое давление продавцов набрало силу до пробоя низа (ранний вход).";
         accentCol = (actSide > 0) ? C'52,211,153' : C'251,146,60';
         heroBg    = (actSide > 0) ? C'18,40,33'   : C'42,26,20';
        }
     }
   else if(canEnterNow && freshSig)
     {
      string sWord = (actSide > 0) ? "ПОКУПАТЬ (BUY)" : "ПРОДАВАТЬ (SELL)";
      string qWord = (actMode == 2) ? "ВОЗВРАТ К БАЛАНСУ" : ((actTier >= 2) ? "СИЛЬНЫЙ ПЕРЕКОС" : "РАБОЧИЙ ПЕРЕКОС");
      actText   = StringFormat("ВХОД: %s — %s", sWord, qWord);
      whyText   = (actMode == 2) ? "Перегрев цены в шуме завершён разворотной свечой."
                                 : "Взвешенный поток Реньи и статистика подтверждают вход.";
      accentCol = (actSide > 0) ? C'34,197,94' : C'244,63,94';
      heroBg    = (actSide > 0) ? C'18,40,31'  : C'42,21,28';
     }
   else if(canEnterNow)
     {
      string sWord = (actSide > 0) ? "ПОКУПКА (BUY)" : "ПРОДАЖА (SELL)";
      actText   = StringFormat("АКТИВЕН %s — НАПРАВЛЕНИЕ В СИЛЕ", sWord);
      whyText   = (gW25Exhausted) ? "Волна развилась: лучше входить с отката, не на пике."
                                  : "Перевес потока в силе, стоп на рабочей дистанции.";
      accentCol = (actSide > 0) ? C'56,189,248' : C'251,146,60';
      heroBg    = (actSide > 0) ? C'19,34,46'   : C'39,27,22';
     }
   else if(actSide != 0 && stopBehind)
     {
      actText   = "ВХОД ПРОПУСТИТЬ — ЦЕНА ЗА СТОПОМ";
      whyText   = "Уровень защиты нарушен, ждём формирования новой опоры.";
      accentCol = C'249,115,22';
     }
   else if(stormBlock)
     {
      actText   = "ВХОД: СТОП — РЫНОК ВЫГОРЕЛ ПОСЛЕ ШТОРМА";
      whyText   = "Серия резких рывков: пробои сейчас дают ложные выносы.";
      accentCol = C'249,115,22';
     }
   else if(gUpExhausted && pBoxUp >= 0.58)
     {
      actText   = "НЕ ДОГОНЯТЬ BUY — РИСК ЛОВУШКИ У ХАЯ";
      whyText   = "Энергия роста за 25 свечей выжжена (опасен ложный вынос).";
      accentCol = C'245,158,11';
     }
   else if(gDnExhausted && pBoxUp <= 0.42)
     {
      actText   = "НЕ ДОГОНЯТЬ SELL — РИСК ЛОВУШКИ У НИЗА";
      whyText   = "Волна падения выдохлась — пробой низа опасен отскоком.";
      accentCol = C'245,158,11';
     }
   else if(gClosedRenyiW >= InpFadeMinRenyi && MathAbs(gZStretch) >= 1.55)
     {
      string fadeS = (gZStretch > 0.0) ? "SELL" : "BUY";
      actText   = StringFormat("ГОТОВИМ РАЗВОРОТ В %s — ПЕРЕГРЕВ В ШУМЕ", fadeS);
      whyText   = StringFormat("Вынос %+.1f ATR без структуры — ждём свечу отбоя в %s.", gZStretch, fadeS);
      accentCol = C'45,212,191';
     }
   else if(gEdeReady && MathAbs(gEdeTStat) >= 2.0)
     {
      int edeDir  = (gEdeMuATR > 0.0) ? 1 : -1;
      int htfDir  = (gHtfReady && MathAbs(gHtfD05) >= 0.06) ? ((gHtfD05 > 0.0) ? 1 : -1) : 0;
      int flwDir  = (MathAbs(gFlowScore) >= 0.12) ? ((gFlowScore > 0.0) ? 1 : -1) : 0;
      bool hasConflict = ((htfDir != 0 && htfDir != edeDir) || (flwDir != 0 && flwDir != edeDir));
      bool alreadyBroke = (edeDir > 0 && gBoxHigh > 0.0 && bid > gBoxHigh) ||
                          (edeDir < 0 && gBoxLow  > 0.0 && bid < gBoxLow);
      if(hasConflict)
        {
         actText   = "КОНФЛИКТ СЛОЁВ — ЖДЁМ СОГЛАСИЯ";
         whyText   = StringFormat("Снос тянет %s, но поток/%s спорят — вход пропускаем.",
                                  (edeDir > 0 ? "ВВЕРХ" : "ВНИЗ"), gHtfLabel);
         accentCol = C'250,204,21';
        }
      else if(alreadyBroke)
        {
         bool   edeUp = (edeDir > 0);
         string lvlS  = DoubleToString(edeUp ? gBoxHigh : gBoxLow, _Digits);
         actText   = StringFormat("ПРОБИТ %s %s — БЕЗ ТИК-УДАРА", (edeUp ? "ВЕРХ" : "НИЗ"), lvlS);
         whyText   = StringFormat("Перевес %s сохраняется — ищем откат к EMA14 или новый бокс.",
                                  (edeUp ? "ВВЕРХ" : "ВНИЗ"));
         accentCol = edeUp ? C'56,189,248' : C'251,146,60';
        }
      else
        {
         bool   edeUp = (edeDir > 0);
         string prepS = edeUp ? "BUY" : "SELL";
         string trgP  = DoubleToString(edeUp ? gBoxHigh : gBoxLow, _Digits);
         string htfNote = (htfDir == 0) ? StringFormat("%s флэт", gHtfLabel)
                                        : StringFormat("%s согласен", gHtfLabel);
         actText   = StringFormat("УКЛОН %s — УСЛОВНЫЙ СНОС (t=%+.1f)", prepS, gEdeTStat);
         whyText   = StringFormat("Поток за %s (%s) — ждём вход в боксе/откат или %s %s",
                                  (edeUp ? "рост" : "падение"), htfNote, (edeUp ? ">" : "<"), trgP);
         accentCol = edeUp ? C'56,189,248' : C'251,146,60';
        }
     }
   else if(_Period <= PERIOD_M5 && spRat >= 11.0 && gTrPostER < InpMinExpectedR)
     {
      actText   = "ВХОД: ВНЕ РЫНКА — СПРЕД M5 ГАСИТ КРАЙ";
      whyText   = StringFormat("Спред %.0f%% бара съедает микро-край (лучше открыть M15).", spRat);
      accentCol = C'245,158,11';
     }
   else
     {
      if(spRat >= 8.0)
        {
         actText   = "ВХОД: ВНЕ РЫНКА — РАННИЙ ВХОД СЪЕДАЕТ СПРЕД";
         whyText   = StringFormat("Спред %.0f%% бара и слабый снос (t=%+.1f) — ждём чистый сигнал.", spRat, gEdeTStat);
        }
      else
        {
         actText   = "ВХОД: ВНЕ РЫНКА — В СВЕЧАХ СЕЙЧАС ШУМ";
         whyText   = StringFormat("Спред дешёвый (%.0f%% бара), но перевеса нет (t=%+.1f) — ждём сигнал.", spRat, gEdeTStat);
        }
      accentCol = C'148,163,184';
     }

   // --- 2. CARD 2: REAL PREDICTIVE INTELLIGENCE (ALL STRINGS <= 58 CHARS!) ---

   // Row 1: Calibrated First-Break Tug-of-War of current 10-bar box
   int    upPct   = (int)MathRound(pBoxUp * 100.0);
   int    dnPct   = 100 - upPct;
   string pBar    = MakeProbBar10(pBoxUp);
   string probTag = "баланс 50/50";
   color  probCol = C'203,213,225';
   if(upPct >= 62)
     {
      probTag = upTrap ? "хаи · риск ловушки!" : "давление ВВЕРХ";
      probCol = upTrap ? C'250,204,21' : C'74,222,128';
     }
   else if(dnPct >= 62)
     {
      probTag = dnTrap ? "низы · риск ловушки!" : "давление ВНИЗ";
      probCol = dnTrap ? C'250,204,21' : C'251,113,133';
     }
   else if(upPct >= 55)
     {
      probTag = "уклон к хаю";
      probCol = C'125,211,252';
     }
   else if(dnPct >= 55)
     {
      probTag = "уклон к низу";
      probCol = C'253,164,175';
     }
   string probTxt = StringFormat("ВВЕРХ %d%%  %s  %d%% ВНИЗ  ·  %s", upPct, pBar, dnPct, probTag);

   // Row 2: Causal EDE-Flow Conditional State Drift (6 bars = 1.5h on M15 / 30m on M5)
   string keyDrift = StringFormat("СНОС (%s)", FormatHorizonKeyRu(6));
   string driftTxt = "Накопление статистики состояний...";
   color  driftCol = C'148,163,184';
   if(gEdeReady && gATR > _Point)
     {
      double anchorP  = (bid > 0.0) ? bid : gClosedClose;
      double muPrice  = gEdeMuATR * gATR;
      string muStr    = FormatSignedDelta(muPrice, pipSz);
      double projP    = NormalizeDouble(anchorP + muPrice, _Digits);
      int    winSideP = (int)MathRound(((gEdeMuATR >= 0.0) ? gEdeProbUp : (1.0 - gEdeProbUp)) * 100.0);
      string arrSym   = (gEdeMuATR >= 0.0) ? "↑" : "↓";

      if(MathAbs(gEdeTStat) >= 2.0)
        {
         driftTxt = StringFormat("%s %s (к %s) · значим (t=%+.1f, шанс %d%%)",
                                 arrSym, muStr, DoubleToString(projP, _Digits), gEdeTStat, winSideP);
         driftCol = (gEdeMuATR > 0.0) ? C'74,222,128' : C'251,113,133';
        }
      else if(MathAbs(gEdeTStat) >= 1.4)
        {
         driftTxt = StringFormat("%s %s (к %s) · слабый уклон (t=%+.1f)",
                                 arrSym, muStr, DoubleToString(projP, _Digits), gEdeTStat);
         driftCol = C'250,204,21';
        }
      else
        {
         driftTxt = StringFormat("Около нуля (%s, t=%+.1f) · внутри свечей шум 50/50",
                                 muStr, gEdeTStat);
         driftCol = C'160,174,192';
        }
     }

   // Row 3: Hidden Volume Absorption & Dip/Top Pressure INSIDE the 10-bar Corridor
   string flowTxt = "Объём распределён ровно — скрытого перекоса в боксе нет";
   color  flowCol = C'176,190,209';
   if(gFlowScore >= 0.16)
     {
      if(upTrap)
        {
         flowTxt = "Поздний напор в потолок — риск разгрузки об толпу!";
         flowCol = C'250,204,21';
        }
      else if(gFastJRev10 >= 0.06)
        {
         flowTxt = "Выкуп провалов на объёме (скрытый набор позиции BUY)";
         flowCol = C'74,222,128';
        }
      else
        {
         flowTxt = "Покупатели жмут свечи вверх выше центра объёма VWAP";
         flowCol = C'134,239,172';
        }
     }
   else if(gFlowScore <= -0.16)
     {
      if(dnTrap)
        {
         flowTxt = "Поздний пролив на излёте — риск резкого отскока вверх!";
         flowCol = C'250,204,21';
        }
      else if(gFastJRev10 <= -0.06)
        {
         flowTxt = "Продавцы гасят подскоки сверху (скрытая разгрузка SELL)";
         flowCol = C'251,113,133';
        }
      else
        {
         flowTxt = "Давление продавцов на объёме ниже центра тяжести VWAP";
         flowCol = C'253,164,175';
        }
     }
   else if(gFastJRev10 >= 0.10)
     {
      flowTxt = "Локальные провалы выкупаются снизу (защита покупателей)";
      flowCol = C'125,211,252';
     }
   else if(gFastJRev10 <= -0.10)
     {
      flowTxt = "Вершины свечей сбрасываются сверху (сопротивление SELL)";
      flowCol = C'253,164,175';
     }

   // Override СКРЫТЫЙ ПОТОК with REAL live Binance Futures+Spot data on BTC when bridge is active!
   RefreshBinanceFlow();
   if(gBnValid)
     {
      bool wOK   = (gBnWhale >= InpMinBinanceWhale);
      bool lvWOK = (gBnLiveWhale >= InpMinBinanceWhale);
      string hTag = (gBnHeat > 0) ? "НАГРЕВ" : "штиль";
      flowTxt = StringFormat("H1 Кит ×%.2f%s · Δ12 %+.3f · Spot %+.3f · %s\nЛАЙВ: Кит ×%.2f%s · Δ %+.2f · Spot %+.2f · %.0f BTC",
                             gBnWhale, (wOK ? " [OK]" : ""), gBnDelta12, gBnSpotDelta6, hTag,
                             gBnLiveWhale, (lvWOK ? " [OK]" : ""), gBnLiveDelta, gBnLiveSpot, gBnLiveVol);
      flowCol = (wOK || lvWOK) ? C'74,222,128' : C'250,204,21';
      if(InpGateByWhale && !wOK && canEnterNow)
        {
         canEnterNow = false;
         actText     = StringFormat("ЖДАТЬ КИТА — МЕЛКИЙ ПОТОК (×%.2f < ×%.2f)", gBnWhale, InpMinBinanceWhale);
         whyText     = "Binance: средний размер сделки ниже порога — розничную пилу пропускаем.";
         accentCol   = C'250,204,21';
        }
     }

   // Row 4: Verified Quantile Price Cone over 12 bars (1.39 ATR 50% & 2.35 ATR 80%)
   string keyCone = StringFormat("ЦЕЛИ (%s)", FormatHorizonKeyRu(12));
   string coneTxt = "Ожидание котировок для расчёта конуса...";
   color  coneCol = C'203,213,225';
   if(gATR > _Point && bid > 0.0)
     {
      double baseP = (favSide > 0) ? ask : bid;
      double q50P  = NormalizeDouble(baseP + favSide * 1.39 * gATR, _Digits);
      double q80P  = NormalizeDouble(baseP + favSide * 2.35 * gATR, _Digits);
      string dirW  = (favSide > 0) ? "ВВЕРХ" : "ВНИЗ";

      if(actMode == 2 || (gClosedRenyiW >= InpFadeMinRenyi && MathAbs(gZStretch) >= 1.55))
        {
         double snap1 = NormalizeDouble(baseP + favSide * 1.20 * gATR, _Digits);
         double snap2 = NormalizeDouble(baseP + favSide * 2.00 * gATR, _Digits);
         coneTxt = StringFormat("Возврат %s: 1-я цель %s  ·  полная %s",
                                dirW, DoubleToString(snap1, _Digits), DoubleToString(snap2, _Digits));
         coneCol = C'94,234,212';
        }
      else
        {
         coneTxt = StringFormat("Конус %s: базовая %s (50%%) · импульс %s (80%%)",
                                dirW, DoubleToString(q50P, _Digits), DoubleToString(q80P, _Digits));
         coneCol = (favSide > 0) ? C'125,211,252' : C'253,164,175';
        }
     }

   // Row 0: Closed HTF (H4/D1) Flow-Weighted Signed Renyi context
   string keyHtf = StringFormat("СТАРШИЙ (%s)", gHtfLabel);
   string htfTxt = "Недостаточно закрытых свечей " + gHtfLabel + "...";
   color  htfCol = C'148,163,184';
   if(gHtfReady)
     {
      string dWord = (gHtfD05 >= 0.06) ? "Поток ВВЕРХ" : ((gHtfD05 <= -0.06) ? "Поток ВНИЗ" : "Флэт (входы открыты)");
      string eWord = (gHtfEmaDir > 0) ? "выше EMA20" : "ниже EMA20";
      string gateW = InpUseHTFGate ? "мягкий фильтр" : "инфо";
      htfTxt = StringFormat("%s (%+.2f) · %s · %s", dWord, gHtfD05, eWord, gateW);
      htfCol = (gHtfD05 >= 0.06) ? C'74,222,128' : ((gHtfD05 <= -0.06) ? C'251,113,133' : C'203,213,225');
     }

   // Row 5: Net Expectancy after Spread + Thermodynamic Fuel + Spread % of Bar
   double bestER = gTrPostER;
   if(actMode == 5)      bestER = gPullPostER;
   else if(actMode == 4) bestER = gEarlyPostER;
   else if(actMode == 2) bestER = gFdPostER;
   else if(actMode == 1) bestER = gPredER;
   else                  bestER = MathMax(gTrPostER, MathMax(gEarlyPostER, gPullPostER));
   string fuelShort = "запас свежий";
   if(stormBlock)         fuelShort = "рынок выгорел!";
   else if(gW25Exhausted) fuelShort = "волна зрелая";
   else if(gHawkesValid && gHawkesI > InpHawkesStorm * 0.6) fuelShort = "запас рабочий";

   string expTxt = StringFormat("Край %+.2fR чистыми · %s · Спред %s (%.0f%% бара)",
                                bestER, fuelShort, spStr, spRat);
   color  expCol = C'203,213,225';
   if(spreadWarn || stormBlock)
      expCol = C'248,113,113';
   else if(bestER >= InpTier2ExpectedR && spRat <= 10.0)
      expCol = C'74,222,128';
   else if(bestER >= InpMinExpectedR)
      expCol = C'125,211,252';
   else
      expCol = C'251,146,60';

   // --- 3. INSPECT OPEN POSITION & CALCULATE PANEL GEOMETRY ---
   int mDir = 0; double mVol = 0.0, mPnl = 0.0, mSL = 0.0;
   InspectManualPositions(mDir, mVol, mPnl, mSL);

   int boxW = 660;
   int MAXW = 58;          // OBJ_LABEL text is cut at 63 chars -> wrap earlier
   int MAXH = 50;          // hero title max chars per line
   int LS12 = 20;          // 12pt line step
   int LS10 = 16;          // 10pt line step
   int LS9  = 14;          // 9pt line step
   int rowGap = 5;

   // Wrap all dynamic multi-line strings before geometry calculation
   string actLines[];   int actN   = WrapText(actText, MAXH, actLines);
   string whyLines[];   int whyN   = WrapText(whyText, MAXW, whyLines);
   string htfLines[];   int htfN   = WrapText(htfTxt, MAXW, htfLines);
   string probLines[];  int probN  = WrapText(probTxt, MAXW, probLines);
   string driftLines[]; int driftN = WrapText(driftTxt, MAXW, driftLines);
   string flowLines[];  int flowN  = 0;
   int fnl = StringFind(flowTxt, "\n");
   if(fnl >= 0)
     {
      ArrayResize(flowLines, 2);
      flowLines[0] = StringSubstr(flowTxt, 0, fnl);
      flowLines[1] = StringSubstr(flowTxt, fnl + 1);
      flowN = 2;
     }
   else
      flowN = WrapText(flowTxt, MAXW, flowLines);
   string coneLines[];  int coneN  = WrapText(coneTxt, MAXW, coneLines);
   string expLines[];   int expN   = WrapText(expTxt, MAXW, expLines);

   // --- CARD 3: trade plan or calm + breakout readiness ---
   string k1 = "", k2 = "", k3 = "", k4 = "";
   color  c1 = C'176,190,209', c2 = C'176,190,209', c3 = C'203,213,225', c4 = C'176,190,209';
   int    f1 = 10, f2 = 10, f3 = 9, f4 = 9;
   string p1Lines[], p2Lines[], p3Lines[], p4Lines[];
   int p1N = 0, p2N = 0, p3N = 0, p4N = 0;

   if(canEnterNow)
     {
      string lotLine = StringFormat("%.2f лота  (риск $%.0f · %.2f%% депозита)%s",
                                    activeLot, factUsd, activeFact, (riskOver ? " [мин. лот!]" : ""));
      string lvlLine = StringFormat("Стоп: %s (-%s)   ·   Цель 2R: %s",
                                    DoubleToString(slPrice, _Digits), slDistStr,
                                    DoubleToString(tpPrice, _Digits));
      string exitRule = IsSpikyMetal() ? "Фикс 50% на +1.8 ATR, остаток на короткий трейл в БУ"
                                       : ((actMode == 2) ? "Закрыть целиком у расчётной цели возврата к балансу"
                                                         : "Вести по линии тренд-защиты без раннего безубытка");
      string lvlName = gUseVWAPNow ? "VWAP дня" : "EMA14";
      double lvlVal  = gUseVWAPNow ? gDailyVWAP : gEMA14;
      string srcDesc  = "Поток Реньи (тренд)";
      if(actMode == 5)      srcDesc = StringFormat("Откат к %s (%s) — спокойный вход в тренд", lvlName, DoubleToString(lvlVal, _Digits));
      else if(actMode == 4) srcDesc = StringFormat("Внутри коробки (поток %+.2f) — вход до пробоя", gCalmFlow10);
      else if(actMode == 3) srcDesc = "Тиковый удар через границу коробки (пробой)";
      else if(actMode == 2) srcDesc = "Возврат после перегрева цены в шуме (Fade)";

      k1 = "ОБЪЁМ (ЛОТ)";  c1 = riskOver ? C'251,146,60' : C'94,234,212'; f1 = 10;
      k2 = "СТОП И ЦЕЛЬ";  c2 = (actSide > 0 ? C'74,222,128' : C'251,113,133'); f2 = 10;
      k3 = "ТИП СИГНАЛА";  c3 = accentCol; f3 = 9;
      k4 = "ТАКТИКА";      c4 = C'203,213,225'; f4 = 9;
      p1N = WrapText(lotLine, MAXW, p1Lines);
      p2N = WrapText(lvlLine, MAXW, p2Lines);
      p3N = WrapText(srcDesc, MAXW, p3Lines);
      p4N = WrapText(exitRule, MAXW, p4Lines);
     }
   else
     {
      string upLine = "Расчёт верхней границы...";
      string dnLine = "Расчёт нижней границы...";
      color  upCol  = C'148,163,184';
      color  dnCol  = C'148,163,184';

      if(gBoxHigh > 0.0 && gBoxLow > 0.0)
        {
         string sHi = DoubleToString(gBoxHigh, _Digits);
         string sLo = DoubleToString(gBoxLow, _Digits);

         if(upTrap)
           {
            upLine = StringFormat("> %s — ПРОПУСТИТЬ! (излёт волны, риск ловушки)", sHi);
            upCol  = C'250,204,21';
           }
         else if(upPct >= 58 || gFlowScore >= 0.12)
           {
            upLine = StringFormat("> %s — ПРИОРИТЕТ BUY (свежий запас + поджатие)", sHi);
            upCol  = C'74,222,128';
           }
         else
           {
            upLine = StringFormat("> %s — РАБОЧИЙ (свежий запас, вход на импульсе)", sHi);
            upCol  = C'125,211,252';
           }

         if(dnTrap)
           {
            dnLine = StringFormat("< %s — ПРОПУСТИТЬ! (излёт волны, риск ловушки)", sLo);
            dnCol  = C'250,204,21';
           }
         else if(dnPct >= 58 || gFlowScore <= -0.12)
           {
            dnLine = StringFormat("< %s — ПРИОРИТЕТ SELL (свежий запас + давление)", sLo);
            dnCol  = C'251,113,133';
           }
         else
           {
            dnLine = StringFormat("< %s — РАБОЧИЙ (свежий запас, вход на импульсе)", sLo);
            dnCol  = C'176,190,209';
           }
        }

      // Live readiness of Calm non-breakout entries (Mode 4 Early Box + Mode 5 EMA14 Pullback)
      string calmLine = "Выключены в настройках";
      color  calmCol  = C'148,163,184';
      if(InpEnableCalmEntries)
        {
         string lvlName = gUseVWAPNow ? "VWAP" : "EMA14";
         double lvlVal  = gUseVWAPNow ? gDailyVWAP : gEMA14;
         string boxState = gInPrevBox
                           ? StringFormat("Бокс %+.2f/%.2f", gCalmFlow10, InpCalmFlowThr)
                           : "Вне бокса";
         string emaState = (lvlVal > 0.0)
                           ? StringFormat("%s %s (%s)", lvlName, DoubleToString(lvlVal, _Digits),
                                          FormatAbsDelta(MathAbs((bid > 0.0 ? bid : gClosedClose) - lvlVal), pipSz))
                           : (lvlName + " —");
         calmLine = StringFormat("%s · %s (ждём откат/бокс)", boxState, emaState);
         calmCol  = (MathAbs(gCalmFlow10) >= InpCalmFlowThr * 0.70 && gInPrevBox) ? C'94,234,212' : C'186,204,224';
        }

      string riskLine = StringFormat("Лот ~%.2f (риск %.1f%% = $%.0f)  ·  Тренд-защита: %s",
                                     lotT1, t1Risk, baseUsd, DoubleToString(slPrice, _Digits));
      k1 = "БЕЗ ПРОБОЯ";    c1 = calmCol; f1 = 10;
      k2 = "ПРОБОЙ ВВЕРХ";  c2 = upCol;   f2 = 10;
      k3 = "ПРОБОЙ ВНИЗ";   c3 = dnCol;   f3 = 10;
      k4 = "РАСЧЁТ РИСКА";  c4 = C'176,190,209'; f4 = 9;
      p1N = WrapText(calmLine, MAXW, p1Lines);
      p2N = WrapText(upLine, MAXW, p2Lines);
      p3N = WrapText(dnLine, MAXW, p3Lines);
      p4N = WrapText(riskLine, MAXW, p4Lines);
     }

   // --- CARD 4: open position assistant (only if position exists) ---
   string pos1Lines[], pos2Lines[];
   int pos1N = 0, pos2N = 0;
   color posCol = C'74,222,128';
   color posBg  = C'18,36,30';
   if(mDir != 0)
     {
      double trailRef = (mDir > 0) ? gSTBand : (gSTBand + spread);
      string posHint  = "ДЕРЖАТЬ — движение и структура в вашу пользу";
      if((gPredSide != 0 && gPredSide != mDir) || mDir != gSTDir)
        {
         posHint = "ЗАКРЫВАТЬ СДЕЛКУ — структура развернулась против вас!";
         posCol  = C'251,113,133';
         posBg   = C'42,20,27';
        }
      else if((mDir > 0 && trailRef < bid && (mSL == 0.0 || trailRef > mSL + 2.0 * _Point)) ||
              (mDir < 0 && trailRef > ask && (mSL == 0.0 || trailRef < mSL - 2.0 * _Point)))
        {
         posHint = StringFormat("ПОДТЯНИТЕ СТОП на %s (%s)", DoubleToString(trailRef, _Digits), (mPnl >= 0.0 ? "защита прибыли" : "снижение риска"));
         posCol  = C'250,204,21';
         posBg   = C'38,32,18';
        }
      string openSummary = StringFormat("%s %.2f лота   ·   Результат: %+.2f USD",
                                        (mDir > 0 ? "Покупка (BUY)" : "Продажа (SELL)"), mVol, mPnl);
      pos1N = WrapText(openSummary, MAXW, pos1Lines);
      pos2N = WrapText(posHint, MAXW, pos2Lines);
     }

   // --- Dynamic card heights & panel geometry ---
   int heroH = 34 + actN * LS12 + 4 + whyN * LS9 + 8;
   int infoH = 8 + MathMax(1, htfN)   * LS10 + rowGap
                  + MathMax(1, probN)  * LS10 + rowGap
                  + MathMax(1, driftN) * LS10 + rowGap
                  + MathMax(1, flowN)  * LS10 + rowGap
                  + MathMax(1, coneN)  * LS10 + rowGap
                  + MathMax(1, expN)   * LS10 + rowGap + 2;
   int planH = 8 + MathMax(1, p1N) * LS10 + rowGap
                  + MathMax(1, p2N) * LS10 + rowGap
                  + MathMax(1, p3N) * LS10 + rowGap
                  + MathMax(1, p4N) * LS10 + rowGap + 2;
   int posH  = (mDir != 0)
               ? (8 + MathMax(1, pos1N) * LS10 + 4 + MathMax(1, pos2N) * LS10 + 8)
               : 0;

   int yHero = 8;
   int yInfo = yHero + heroH + 8;
   int yPlan = yInfo + infoH + 8;
   int yPos  = yPlan + planH + 8;
   int yTech = yPos + ((mDir != 0) ? (posH + 8) : 0);
   int boxH  = yTech + (InpShowTechFooter ? 22 : 0) + 8;
   int px = 0, py = 0;
   PanelOrigin(boxW, boxH, px, py);

   // Clean up legacy v2.0/v2.1 object names if present
   DelHudObj("L1");     DelHudObj("L2");     DelHudObj("L3");     DelHudObj("L4");
   DelHudObj("L5");     DelHudObj("L6");     DelHudObj("L7");     DelHudObj("L8");
   DelHudObj("L9");     DelHudObj("L10");    DelHudObj("L11");
   DelHudObj("K_FCST"); DelHudObj("V_FCST"); DelHudObj("K_FUEL"); DelHudObj("V_FUEL");
   DelHudObj("K_COND"); DelHudObj("V_COND");

   // --- DRAW OUTER FRAME & CARDS (rectangles created BEFORE text labels for clean Z-order!) ---
   PutRect("BG",        px,     py,          boxW,      boxH,   C'15,20,28',  C'56,68,87', 1);
   PutRect("CARD_HERO", px + 8, py + yHero,  boxW - 16, heroH,  heroBg,       C'45,56,72', 1);
   PutRect("ACCENT",    px + 8, py + yHero,  5,         heroH,  accentCol,    accentCol,   0);
   PutRect("CARD_INFO", px + 8, py + yInfo,  boxW - 16, infoH,  C'21,27,37',  C'40,50,65', 1);
   PutRect("CARD_PLAN", px + 8, py + yPlan,  boxW - 16, planH,  C'21,27,37',  C'40,50,65', 1);

   int lx = px + 16;   // Left label column X
   int vx = px + 140;  // Right value column X

   // --- POPULATE CARD 1: HERO ---
   string sessBadge = is247 ? "● РЕЖИМ 24/7" : (inSess ? "● СЕССИЯ ОТКРЫТА" : "○ ВНЕ СЕССИИ");
   color  sessCol   = (is247 || inSess) ? C'74,222,128' : C'148,163,184';

   PutText("H_SYM",  lx,            py + yHero + 10, StringFormat("ПРЕДСКАЗАТЕЛЬНЫЙ СОВЕТНИК  ·  %s · %s", _Symbol, CleanTFName()), C'176,190,209', 9, FONT_SEMI);
   PutText("H_SESS", px + boxW - 150, py + yHero + 10, sessBadge, sessCol, 9, FONT_SEMI);
   PutTextLines("H_ACT", lx, py + yHero + 30, actLines, accentCol, 12, FONT_TITLE, LS12);
   PutTextLines("H_WHY", lx, py + yHero + 30 + actN * LS12 + 2, whyLines, C'215,224,236', 9, FONT_BODY, LS9);

   // --- POPULATE CARD 2: 6 PREDICTIVE ROWS (with closed HTF H4 context!) ---
   int yy = py + yInfo + 8;

   PutText("K_HTF", lx, yy, keyHtf, C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_HTF", vx, yy - 1, htfLines, htfCol, 10, FONT_SEMI, LS10);
   yy += MathMax(1, htfN) * LS10 + rowGap;

   PutText("K_PROB", lx, yy, "ВЫНОС БОКСА", C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_PROB", vx, yy - 1, probLines, probCol, 10, FONT_SEMI, LS10);
   yy += MathMax(1, probN) * LS10 + rowGap;

   PutText("K_DRIFT", lx, yy, keyDrift, C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_DRIFT", vx, yy - 1, driftLines, driftCol, 10, FONT_BODY, LS10);
   yy += MathMax(1, driftN) * LS10 + rowGap;

   PutText("K_FLOW", lx, yy, "СКРЫТЫЙ ПОТОК", C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_FLOW", vx, yy - 1, flowLines, flowCol, 10, FONT_BODY, LS10);
   yy += MathMax(1, flowN) * LS10 + rowGap;

   PutText("K_CONE", lx, yy, keyCone, C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_CONE", vx, yy - 1, coneLines, coneCol, 10, FONT_SEMI, LS10);
   yy += MathMax(1, coneN) * LS10 + rowGap;

   PutText("K_EXP", lx, yy, "ОЖИДАНИЕ", C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_EXP", vx, yy - 1, expLines, expCol, 10, FONT_BODY, LS10);

   // --- POPULATE CARD 3: TRADE PLAN OR ASYMMETRIC BREAKOUT VERDICT ---
   yy = py + yPlan + 8;
   PutText("K_P1", lx, yy, k1, C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_P1", vx, yy - 1, p1Lines, c1, f1, (f1 == 9 ? FONT_BODY : FONT_SEMI), LS10);
   yy += MathMax(1, p1N) * LS10 + rowGap;

   PutText("K_P2", lx, yy, k2, C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_P2", vx, yy - 1, p2Lines, c2, f2, (f2 == 9 ? FONT_BODY : FONT_SEMI), LS10);
   yy += MathMax(1, p2N) * LS10 + rowGap;

   PutText("K_P3", lx, yy, k3, C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_P3", vx, yy - 1, p3Lines, c3, f3, (f3 == 9 ? FONT_BODY : FONT_SEMI), LS10);
   yy += MathMax(1, p3N) * LS10 + rowGap;

   PutText("K_P4", lx, yy, k4, C'130,146,168', 9, FONT_SEMI);
   PutTextLines("V_P4", vx, yy - 1, p4Lines, c4, f4, (f4 == 9 ? FONT_BODY : FONT_SEMI), LS10);

   // --- POPULATE CARD 4: OPEN POSITION ASSISTANT (ONLY IF POSITION EXISTS) ---
   if(mDir != 0)
     {
      PutRect("CARD_POS",   px + 8, py + yPos, boxW - 16, posH, posBg,  C'55,68,85', 1);
      PutRect("POS_ACCENT", px + 8, py + yPos, 5,         posH, posCol, posCol,      0);

      yy = py + yPos + 8;
      PutText("K_POS1", lx, yy, "ВАША СДЕЛКА", C'160,174,192', 9, FONT_SEMI);
      PutTextLines("V_POS1", vx, yy - 1, pos1Lines, (mPnl >= 0.0 ? C'74,222,128' : C'251,146,60'), 10, FONT_TITLE, LS10);
      yy += MathMax(1, pos1N) * LS10 + 4;

      PutText("K_POS2", lx, yy, "ЧТО ДЕЛАТЬ", C'160,174,192', 9, FONT_SEMI);
      PutTextLines("V_POS2", vx, yy - 1, pos2Lines, posCol, 10, FONT_TITLE, LS10);
     }
   else
     {
      DelHudObj("CARD_POS");
      DelHudObj("POS_ACCENT");
      DelHudObj("K_POS1");
      DelHudObj("V_POS1");
      DelHudObj("K_POS2");
      DelHudObj("V_POS2");
      for(int k = 2; k <= 6; k++)
        {
         DelHudObj(StringFormat("V_POS1_%02d", k));
         DelHudObj(StringFormat("V_POS2_%02d", k));
        }
     }

   // --- OPTIONAL TECH FOOTER (OFF BY DEFAULT) ---
   if(InpShowTechFooter)
     {
      PutText("TECH", lx, py + yTech + 2,
              StringFormat("Hw=%.2f D=%+.2f EDE=%+.2f t=%+.1f Fl=%+.2f Hk=%.0f ER=%+.2f",
                           gClosedRenyiW, gSignedD05, gEdeMuATR, gEdeTStat, gFlowScore, gHawkesI, bestER),
              C'100,116,139', 8, FONT_MONO);
     }
   else
     {
      DelHudObj("TECH");
     }

   ChartRedraw(0);
  }
//+------------------------------------------------------------------+
