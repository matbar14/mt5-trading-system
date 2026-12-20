//+------------------------------------------------------------------+
//|                                        ManualRenyiResearch.mq5   |
//|   Read-only data collector for the ManualRenyi research project  |
//|   - ORIGINAL ManualRenyi math (1:1 with ManualRenyiAdvisor)      |
//|   - EXPERIMENTAL ordinal windows 25/50/100/200 on same closed bar|
//|   - features.csv snapshots + labels.csv future horizons          |
//|   - full history export and incremental update, no duplicates    |
//|   Never opens trades.                                            |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property strict

// --- ORIGINAL ManualRenyiAdvisor parameters (M5 defaults) ---
input int    InpATRPeriod    = 14;     // Wilder ATR period
input double InpSTMult       = 4.50;   // SuperTrend ATR multiplier (M5)
input int    InpPEWindow     = 25;     // Base ordinal window
input double InpAlpha        = 0.50;   // Renyi order alpha
input double InpDirichlet    = 0.50;   // Experimental Dirichlet pseudo-count

// --- Research files ---
input string InpFeaturesFile = "features.csv";
input string InpLabelsFile   = "labels.csv";
input string InpQualityFile  = "data_quality.csv";
input bool   InpFullHistory  = true;   // Full history export on start
input int    InpHistoryBars  = 5000;   // Closed bars to process in full mode
input int    InpMaxHorizon   = 24;     // Largest horizon (bars)
input double InpDeltaK       = 0.25;   // Dynamic threshold k*ATR_rel*sqrt(h)

// --- HUD (same style as ManualRenyiAdvisor; read-only) ---
input bool   InpShowHUD      = true;   // Show HUD panel
input bool   InpDrawOverlay  = true;   // Draw SuperTrend level line on chart
input int    InpOffsetX      = 10;     // Panel X offset
input int    InpOffsetY      = 94;     // Panel Y offset
input double InpHighRenyi    = 0.90;   // Tier 2 max H0.5 (M5, as in advisor)
input double InpBaseShannon  = 0.90;   // Tier 1 max H1 (M5, as in advisor)
input double InpMinNormVar   = 0.47;   // Min normalized variance

// --- Experimental windows ---
#define WIN_COUNT 4
int gWindows[WIN_COUNT] = {25, 50, 100, 200};

// ORIGINAL calc window: max(140 + 14 + 25 + 60, 260) = 260 bars total,
// of which 259 are closed bars ending at the evaluated bar.
#define ORIG_CLOSED_BARS 259

// --- loaded closed-bar history (chronological) ---
datetime gTime[];
double   gOpen[], gHigh[], gLow[], gClose[];
long     gVol[];
int      gSpread[];
int      gN = 0;                       // number of loaded bars
int      gNext = 0;                    // next bar index to process
bool     gHistoryLoaded = false;
bool     gFullDone = false;

// --- rolling state across processed bars ---
double   gPrevAtr = 0.0;
double   gPrevRen25 = 0.0, gPrevSha25 = 0.0;
int      gPrevStDir = 0;
bool     gHavePrev = false;
double   gAtrHist[];
int      gAtrHistN = 0;
#define ATR_HIST_MAX 2016

// --- pending snapshots for future labels ---
struct Snap
  {
   datetime t;
   int      idx;
   double   close;
   double   spread_rel;
   double   atr_rel;
   double   atr;
  };
Snap gSnaps[];
int  gSnapN = 0;

// --- files ---
int gFeatureHandle = INVALID_HANDLE;
int gLabelHandle   = INVALID_HANDLE;
int gQualityHandle = INVALID_HANDLE;
bool gFeaturesHeader = false;
bool gLabelsHeader = false;
bool gQualityHeader = false;

// --- duplicate protection ---
datetime gDoneTimes[];
int      gDoneN = 0;
string   gDoneLabels[];
int      gProcessed = 0;

// --- HUD state (last closed bar) ---
string   PREFIX_OBJ = "MRS_";
bool     gHudValid  = false;
datetime gHudTime   = 0;
double   gHudClose  = 0.0, gHudAtr = 0.0, gHudAtrRel = 0.0;
double   gHudStVal  = 0.0, gHudSpreadPts = 0.0;
int      gHudDir    = 0, gHudPat = -1, gHudTier = 0, gHudFlip = 0;
int      gHudHour   = 0, gHudDow = 0, gHudSession = 0;
double   gHudRen[WIN_COUNT], gHudSha[WIN_COUNT], gHudNv[WIN_COUNT];

//+------------------------------------------------------------------+
//| Helpers                                                           |
//+------------------------------------------------------------------+
string TfName()
  {
   string s = EnumToString(_Period);
   StringReplace(s, "PERIOD_", "");
   return(s);
  }

string IsoBroker(datetime t)
  {
   return(TimeToString(t, TIME_DATE | TIME_SECONDS));
  }

bool TimeIn(const datetime &arr[], int n, datetime t)
  {
   // arr is not guaranteed sorted for labels; linear scan is acceptable for small sets
   for(int i = 0; i < n; i++)
      if(arr[i] == t) return(true);
   return(false);
  }

void AddDoneTime(datetime t)
  {
   int n = ArraySize(gDoneTimes);
   ArrayResize(gDoneTimes, n + 1);
   gDoneTimes[n] = t;
  }

bool LabelDone(datetime t, int h)
  {
   string key = TimeToString(t, TIME_DATE | TIME_MINUTES) + "|" + IntegerToString(h);
   int n = ArraySize(gDoneLabels);
   for(int i = 0; i < n; i++)
      if(gDoneLabels[i] == key) return(true);
   return(false);
  }

void AddDoneLabel(datetime t, int h)
  {
   string key = TimeToString(t, TIME_DATE | TIME_MINUTES) + "|" + IntegerToString(h);
   int n = ArraySize(gDoneLabels);
   ArrayResize(gDoneLabels, n + 1);
   gDoneLabels[n] = key;
  }

//+------------------------------------------------------------------+
//| File initialisation and existing rows                             |
//+------------------------------------------------------------------+
bool InitializeResearch()
  {
   if(InpATRPeriod < 2 || InpPEWindow < 6 || InpAlpha <= 0.0)
     {
      Print("ManualRenyiResearch: invalid parameters");
      return(false);
     }

   // Features file: scan existing timestamps first, then open for append
   bool featExists = FileIsExist(InpFeaturesFile, FILE_COMMON);
   if(featExists)
     {
      int h = FileOpen(InpFeaturesFile, FILE_READ | FILE_TXT | FILE_ANSI | FILE_COMMON |
                       FILE_SHARE_READ | FILE_SHARE_WRITE);
      if(h != INVALID_HANDLE)
        {
         while(!FileIsEnding(h))
           {
            string line = FileReadString(h);
            if(StringLen(line) < 10) continue;
            string parts[];
            if(StringSplit(line, ';', parts) < 1) continue;
            datetime t = StringToTime(parts[0]);
            if(t > 0) AddDoneTime(t);
           }
         FileClose(h);
        }
      gFeaturesHeader = true;
     }
   gFeatureHandle = FileOpen(InpFeaturesFile,
                             FILE_READ | FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON |
                             FILE_SHARE_READ | FILE_SHARE_WRITE, ';');
   if(gFeatureHandle == INVALID_HANDLE)
     {
      gFeatureHandle = FileOpen(InpFeaturesFile,
                                FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON |
                                FILE_SHARE_READ | FILE_SHARE_WRITE, ';');
      if(gFeatureHandle == INVALID_HANDLE)
        {
         Print("ManualRenyiResearch: cannot open features file err=", GetLastError());
         return(false);
        }
      gFeaturesHeader = false;
     }

   // Labels file: scan existing (timestamp, horizon), then open for append
   bool labExists = FileIsExist(InpLabelsFile, FILE_COMMON);
   if(labExists)
     {
      int h = FileOpen(InpLabelsFile, FILE_READ | FILE_TXT | FILE_ANSI | FILE_COMMON |
                       FILE_SHARE_READ | FILE_SHARE_WRITE);
      if(h != INVALID_HANDLE)
        {
         while(!FileIsEnding(h))
           {
            string line = FileReadString(h);
            string parts[];
            if(StringSplit(line, ';', parts) < 4) continue;
            datetime t = StringToTime(parts[0]);
            int hz = (int)parts[3];
            if(t > 0 && hz > 0) AddDoneLabel(t, hz);
           }
         FileClose(h);
        }
      gLabelsHeader = true;
     }
   gLabelHandle = FileOpen(InpLabelsFile,
                           FILE_READ | FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON |
                           FILE_SHARE_READ | FILE_SHARE_WRITE, ';');
   if(gLabelHandle == INVALID_HANDLE)
     {
      gLabelHandle = FileOpen(InpLabelsFile,
                              FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON |
                              FILE_SHARE_READ | FILE_SHARE_WRITE, ';');
      if(gLabelHandle == INVALID_HANDLE)
        {
         Print("ManualRenyiResearch: cannot open labels file err=", GetLastError());
         return(false);
        }
      gLabelsHeader = false;
     }

   // Quality file
   bool qExists = FileIsExist(InpQualityFile, FILE_COMMON);
   gQualityHandle = FileOpen(InpQualityFile,
                             FILE_READ | FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON |
                             FILE_SHARE_READ | FILE_SHARE_WRITE, ';');
   if(gQualityHandle == INVALID_HANDLE)
     {
      gQualityHandle = FileOpen(InpQualityFile,
                                FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON |
                                FILE_SHARE_READ | FILE_SHARE_WRITE, ';');
      gQualityHeader = false;
     }
   else gQualityHeader = qExists;

   PrintFormat("ManualRenyiResearch: init ok, existing features=%d labels=%d",
               ArraySize(gDoneTimes), ArraySize(gDoneLabels));
   return(true);
  }

//+------------------------------------------------------------------+
//| Load closed M5 bars into chronological arrays                     |
//+------------------------------------------------------------------+
bool LoadClosedHistory()
  {
   // CopyRates with shift 1..N gives closed bars only; series=false => chronological
   int want = InpHistoryBars + ORIG_CLOSED_BARS + 10;
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(_Symbol, PERIOD_M5, 1, want, r);
   if(n < ORIG_CLOSED_BARS + InpPEWindow + 5)
     {
      PrintFormat("ManualRenyiResearch: not enough history n=%d", n);
      return(false);
     }
   ArrayResize(gTime, n);
   ArrayResize(gOpen, n);
   ArrayResize(gHigh, n);
   ArrayResize(gLow, n);
   ArrayResize(gClose, n);
   ArrayResize(gVol, n);
   ArrayResize(gSpread, n);
   for(int i = 0; i < n; i++)
     {
      gTime[i]   = r[i].time;
      gOpen[i]   = r[i].open;
      gHigh[i]   = r[i].high;
      gLow[i]    = r[i].low;
      gClose[i]  = r[i].close;
      gVol[i]    = r[i].tick_volume;
      gSpread[i] = (int)r[i].spread;
     }
   gN = n;
   // start from oldest bar having a full ORIGINAL window
   gNext = ORIG_CLOSED_BARS - 1;
   if(InpFullHistory)
      gNext = MathMax(gNext, MathMax(0, n - InpHistoryBars));
   else
     {
      // incremental: only last closed bar (index n-1)
      gNext = n - 1;
     }
   gHistoryLoaded = true;
   PrintFormat("ManualRenyiResearch: loaded %d closed M5 bars, start idx=%d", n, gNext);
   return(true);
  }

//+------------------------------------------------------------------+
//| Data integrity check for bar i                                     |
//+------------------------------------------------------------------+
int ValidateDataIntegrity(int i, int &out_gap)
  {
   out_gap = 0;
   int q = 1;
   if(i < 0 || i >= gN) return(0);
   if(gHigh[i] < gLow[i] || gHigh[i] < gOpen[i] || gHigh[i] < gClose[i] ||
      gLow[i] > gOpen[i] || gLow[i] > gClose[i])
      q = 0;
   if(gClose[i] <= 0.0 || gOpen[i] <= 0.0) q = 0;
   if(gVol[i] <= 0) q = 0;
   if(gSpread[i] < 0) q = 0;
   if(i > 0)
     {
      int gapSec = (int)(gTime[i] - gTime[i - 1]) - 300;
      if(gapSec > 0)
        {
         out_gap = gapSec / 300;
         if(out_gap > 0 && gSpread[i] > 0)
           {
            // weekend gap is not a data error; intraday missing bar is flagged
            if(gapSec < 12 * 3600) q = 0;
           }
        }
     }
   return(q);
  }

//+------------------------------------------------------------------+
//| ORIGINAL pass over the 259 closed bars ending at global index i   |
//+------------------------------------------------------------------+
bool CalculateOriginalRenyi(int i, double &outAtr, int &outDir, double &outStVal)
  {
   if(i < ORIG_CLOSED_BARS - 1) return(false);
   int s = i - (ORIG_CLOSED_BARS - 1);
   double atr[ORIG_CLOSED_BARS];
   double trSum = 0.0;
   for(int j = 0; j < ORIG_CLOSED_BARS; j++)
     {
      int gi = s + j;
      double prevC = (gi > 0) ? gClose[gi - 1] : gOpen[gi];
      double tr = MathMax(gHigh[gi] - gLow[gi],
                          MathMax(MathAbs(gHigh[gi] - prevC), MathAbs(gLow[gi] - prevC)));
      if(j < InpATRPeriod)
        {
         trSum += tr;
         atr[j] = trSum / (double)(j + 1);
        }
      else
         atr[j] = (atr[j - 1] * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;
     }
   double upper = 0.0, lower = 0.0;
   int dir = 1;
   for(int j = 0; j < ORIG_CLOSED_BARS; j++)
     {
      int gi = s + j;
      double hl = 0.5 * (gHigh[gi] + gLow[gi]);
      double rawU = hl + InpSTMult * atr[j];
      double rawL = hl - InpSTMult * atr[j];
      if(j < InpATRPeriod)
        {
         upper = rawU;
         lower = rawL;
         dir = (gClose[gi] >= hl) ? 1 : -1;
         continue;
        }
      double prevU = upper, prevL = lower;
      int prevD = dir;
      upper = (gClose[gi - 1] <= prevU) ? MathMin(rawU, prevU) : rawU;
      lower = (gClose[gi - 1] >= prevL) ? MathMax(rawL, prevL) : rawL;
      if(prevD == 1 && gClose[gi] < lower) dir = -1;
      else if(prevD == -1 && gClose[gi] > upper) dir = 1;
     }
   outAtr = atr[ORIG_CLOSED_BARS - 1];
   outDir = dir;
   outStVal = (dir > 0) ? lower : upper;
   return(true);
  }

//+------------------------------------------------------------------+
//| Ordinal patterns over window ending at bar i                       |
//+------------------------------------------------------------------+
void CalculateOrdinalPatterns(int i, int win, double alpha, double &outRenyi,
                              double &outShan, int &outPatNow)
  {
   outRenyi = 1.0;
   outShan  = 1.0;
   outPatNow = -1;
   if(i < 2) return;
   double a0 = gClose[i - 2], b0 = gClose[i - 1], c0 = gClose[i];
   if(a0 <= b0)
     {
      if(b0 <= c0) outPatNow = 0;
      else if(a0 <= c0) outPatNow = 1;
      else outPatNow = 4;
     }
   else
     {
      if(a0 <= c0) outPatNow = 2;
      else if(b0 <= c0) outPatNow = 3;
      else outPatNow = 5;
     }
   int start = i - win + 1;
   int total = win - 2;
   if(start < 0 || total <= 0) return;

   int counts[6];
   ArrayInitialize(counts, 0);
   for(int k = start; k <= i - 2; k++)
     {
      double a = gClose[k], b = gClose[k + 1], c = gClose[k + 2];
      int pat = 0;
      if(a <= b)
        {
         if(b <= c) pat = 0;
         else if(a <= c) pat = 1;
         else pat = 4;
        }
      else
        {
         if(a <= c) pat = 2;
         else if(b <= c) pat = 3;
         else pat = 5;
        }
      counts[pat]++;
     }
   double hMax = MathLog(6.0);
   double hShan = 0.0, sumPow = 0.0;
   bool isShan = (MathAbs(alpha - 1.0) < 1e-6);
   for(int p = 0; p < 6; p++)
     {
      if(counts[p] <= 0) continue;
      double prob = (double)counts[p] / (double)total;
      hShan -= prob * MathLog(prob);
      if(!isShan) sumPow += MathPow(prob, alpha);
     }
   outShan = hShan / hMax;
   outRenyi = isShan ? outShan
              : (MathLog(MathMax(1e-12, sumPow)) / (1.0 - alpha)) / hMax;
  }

void CalcSmoothedEntropy(int i, int win, double alpha, double a,
                         double &outRenyi, double &outShan)
  {
   int start = i - win + 1;
   int total = win - 2;
   if(start < 0 || total <= 0) { outRenyi = 1.0; outShan = 1.0; return; }
   int counts[6];
   ArrayInitialize(counts, 0);
   for(int k = start; k <= i - 2; k++)
     {
      double x = gClose[k], y = gClose[k + 1], z = gClose[k + 2];
      int pat = 0;
      if(x <= y)
        {
         if(y <= z) pat = 0;
         else if(x <= z) pat = 1;
         else pat = 4;
        }
      else
        {
         if(x <= z) pat = 2;
         else if(y <= z) pat = 3;
         else pat = 5;
        }
      counts[pat]++;
     }
   double denom = (double)total + 6.0 * a;
   double hMax = MathLog(6.0);
   double hShan = 0.0, sumPow = 0.0;
   for(int p = 0; p < 6; p++)
     {
      double prob = ((double)counts[p] + a) / denom;
      hShan -= prob * MathLog(prob);
      sumPow += MathPow(prob, alpha);
     }
   outShan = hShan / hMax;
   outRenyi = (MathLog(MathMax(1e-12, sumPow)) / (1.0 - alpha)) / hMax;
  }

//+------------------------------------------------------------------+
//| Normalized variance using local ATR pass window ending at i       |
//+------------------------------------------------------------------+
double CalcNormVarAt(int i, int win)
  {
   int nRets = win - 1;
   if(i < nRets || nRets < 2 || i < ORIG_CLOSED_BARS - 1) return(0.0);
   int s = i - (ORIG_CLOSED_BARS - 1);
   // rebuild ATR pass for the exact window
   double atr[ORIG_CLOSED_BARS];
   double trSum = 0.0;
   for(int j = 0; j < ORIG_CLOSED_BARS; j++)
     {
      int gi = s + j;
      double prevC = (gi > 0) ? gClose[gi - 1] : gOpen[gi];
      double tr = MathMax(gHigh[gi] - gLow[gi],
                          MathMax(MathAbs(gHigh[gi] - prevC), MathAbs(gLow[gi] - prevC)));
      if(j < InpATRPeriod)
        {
         trSum += tr;
         atr[j] = trSum / (double)(j + 1);
        }
      else
         atr[j] = (atr[j - 1] * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;
     }
   int last = ORIG_CLOSED_BARS - 1;
   int firstCol = last - nRets + 1;
   if(firstCol < 1) return(0.0);
   double sum = 0.0;
   for(int j = firstCol; j <= last; j++)
     {
      int gi = s + j;
      sum += (gClose[gi] - gClose[gi - 1]) / MathMax(atr[j], _Point);
     }
   double mu = sum / (double)nRets;
   double sq = 0.0;
   for(int j = firstCol; j <= last; j++)
     {
      int gi = s + j;
      double d = ((gClose[gi] - gClose[gi - 1]) / MathMax(atr[j], _Point)) - mu;
      sq += d * d;
     }
   return(sq / (double)nRets);
  }

//+------------------------------------------------------------------+
//| Experimental windows 25/50/100/200 on the same closed bar         |
//+------------------------------------------------------------------+
void CalculateExperimentalWindows(int i, double &ren[], double &sha[],
                                  double &nv[], int &patNow)
  {
   ArrayResize(ren, WIN_COUNT);
   ArrayResize(sha, WIN_COUNT);
   ArrayResize(nv, WIN_COUNT);
   patNow = -1;
   for(int w = 0; w < WIN_COUNT; w++)
     {
      int patTmp = -1;
      CalculateOrdinalPatterns(i, gWindows[w], InpAlpha, ren[w], sha[w], patTmp);
      if(w == 0) patNow = patTmp;
      nv[w] = CalcNormVarAt(i, gWindows[w]);
     }
  }

//+------------------------------------------------------------------+
//| Market features: rolling stats                                     |
//+------------------------------------------------------------------+
double RollMeanAbsRet(int i, int win)
  {
   if(i < win) return(0.0);
   double s = 0.0;
   for(int k = i - win + 1; k <= i; k++)
     {
      double r = MathLog(gClose[k] / gClose[k - 1]);
      s += MathAbs(r);
     }
   return(s / (double)win);
  }

double RollStdRet(int i, int win)
  {
   if(i < win) return(0.0);
   double s = 0.0, s2 = 0.0;
   for(int k = i - win + 1; k <= i; k++)
     {
      double r = MathLog(gClose[k] / gClose[k - 1]);
      s += r;
      s2 += r * r;
     }
   double n = (double)win;
   double m = s / n;
   double v = s2 / n - m * m;
   return(v > 0.0 ? MathSqrt(v) : 0.0);
  }

double RollAtrPercentile(double curAtr)
  {
   int n = ArraySize(gAtrHist);
   if(n < 100 || curAtr <= 0.0) return(0.5);
   int less = 0, equal = 0;
   for(int i = 0; i < n; i++)
     {
      if(gAtrHist[i] < curAtr) less++;
      else if(gAtrHist[i] == curAtr) equal++;
     }
   return((less + 0.5 * equal) / (double)n);
  }

void PushAtrHist(double atr)
  {
   int n = ArraySize(gAtrHist);
   if(n < ATR_HIST_MAX)
     {
      ArrayResize(gAtrHist, n + 1);
      gAtrHist[n] = atr;
      return;
     }
   // shift left
   for(int i = 1; i < n; i++) gAtrHist[i - 1] = gAtrHist[i];
   gAtrHist[n - 1] = atr;
  }

int SessionOf(int hour)
  {
   if(hour >= 0 && hour < 7) return(0);
   if(hour >= 7 && hour < 13) return(1);
   if(hour >= 13 && hour < 17) return(2);
   return(3);
  }

//+------------------------------------------------------------------+
//| Feature snapshot for closed bar i                                  |
//+------------------------------------------------------------------+
bool CalculateMarketFeatures(int i, string &outFields[], double &outAtr,
                             double &outSpreadRel, double &outAtrRel,
                             int &outDir, double &outStVal, int &outPat)
  {
   double atr = 0.0, stVal = 0.0;
   int dir = 0;
   if(!CalculateOriginalRenyi(i, atr, dir, stVal)) return(false);
   outAtr = atr;
   outDir = dir;
   outStVal = stVal;

   double r1 = MathLog(gClose[i] / gClose[i - 1]);
   double r2 = (i >= 2) ? MathLog(gClose[i] / gClose[i - 2]) : 0.0;
   double r3 = (i >= 3) ? MathLog(gClose[i] / gClose[i - 3]) : 0.0;
   double r6 = (i >= 6) ? MathLog(gClose[i] / gClose[i - 6]) : 0.0;
   double r12 = (i >= 12) ? MathLog(gClose[i] / gClose[i - 12]) : 0.0;
   double r24 = (i >= 24) ? MathLog(gClose[i] / gClose[i - 24]) : 0.0;
   double spreadAbs = (double)gSpread[i] * _Point;
   double spreadRel = spreadAbs / gClose[i];
   double atrRel = atr / gClose[i];
   outSpreadRel = spreadRel;
   outAtrRel = atrRel;

   double ren[WIN_COUNT], sha[WIN_COUNT], nv[WIN_COUNT];
   int patNow = -1;
   CalculateExperimentalWindows(i, ren, sha, nv, patNow);
   outPat = patNow;

   double renS = 1.0, shaS = 1.0;
   CalcSmoothedEntropy(i, 25, InpAlpha, InpDirichlet, renS, shaS);

   double std24 = RollStdRet(i, 24);
   double std96 = RollStdRet(i, 96);
   double std288 = RollStdRet(i, 288);
   double abs24 = RollMeanAbsRet(i, 24);
   double abs96 = RollMeanAbsRet(i, 96);
   double volRatio = (std288 > 0.0) ? std24 / std288 : 0.0;
   double atrPct = RollAtrPercentile(atr);

   MqlDateTime dt;
   TimeToStruct(gTime[i], dt);

   ArrayResize(outFields, 63);
   outFields[0]  = IsoBroker(gTime[i]);
   outFields[1]  = IsoBroker(gTime[i]);
   outFields[2]  = _Symbol;
   outFields[3]  = TfName();
   outFields[4]  = DoubleToString(gOpen[i], _Digits);
   outFields[5]  = DoubleToString(gHigh[i], _Digits);
   outFields[6]  = DoubleToString(gLow[i], _Digits);
   outFields[7]  = DoubleToString(gClose[i], _Digits);
   outFields[8]  = IntegerToString(gVol[i]);
   outFields[9]  = IntegerToString(gSpread[i]);
   outFields[10] = DoubleToString(atr, _Digits);
   outFields[11] = DoubleToString(atr / _Point, 3);
   outFields[12] = DoubleToString(atrRel, 8);
   outFields[13] = DoubleToString(spreadRel, 8);
   outFields[14] = DoubleToString(r1, 8);
   outFields[15] = DoubleToString(r2, 8);
   outFields[16] = DoubleToString(r3, 8);
   outFields[17] = DoubleToString(r6, 8);
   outFields[18] = DoubleToString(r12, 8);
   outFields[19] = DoubleToString(r24, 8);
   outFields[20] = DoubleToString(MathAbs(r1), 8);
   outFields[21] = DoubleToString((gHigh[i] - gLow[i]) / gClose[i], 8);
   outFields[22] = DoubleToString((gClose[i] - gOpen[i]) / gClose[i], 8);
   outFields[23] = DoubleToString((gHigh[i] - MathMax(gOpen[i], gClose[i])) / gClose[i], 8);
   outFields[24] = DoubleToString((MathMin(gOpen[i], gClose[i]) - gLow[i]) / gClose[i], 8);
   outFields[25] = DoubleToString(std24, 8);
   outFields[26] = DoubleToString(std96, 8);
   outFields[27] = DoubleToString(std288, 8);
   outFields[28] = DoubleToString(abs24, 8);
   outFields[29] = DoubleToString(abs96, 8);
   outFields[30] = DoubleToString(volRatio, 8);
   outFields[31] = DoubleToString(atrPct, 6);
   outFields[32] = "0";
   outFields[33] = DoubleToString(nv[0], 8);
   outFields[34] = DoubleToString(nv[1], 8);
   outFields[35] = DoubleToString(nv[2], 8);
   outFields[36] = DoubleToString(nv[3], 8);
   outFields[37] = DoubleToString(ren[0], 6);
   outFields[38] = DoubleToString(sha[0], 6);
   outFields[39] = DoubleToString(ren[1], 6);
   outFields[40] = DoubleToString(sha[1], 6);
   outFields[41] = DoubleToString(ren[2], 6);
   outFields[42] = DoubleToString(sha[2], 6);
   outFields[43] = DoubleToString(ren[3], 6);
   outFields[44] = DoubleToString(sha[3], 6);
   outFields[45] = DoubleToString(ren[0] * MathLog(6.0), 6);
   outFields[46] = DoubleToString(sha[0] * MathLog(6.0), 6);
   outFields[47] = DoubleToString(ren[0] - sha[0], 6);
   outFields[48] = gHavePrev ? DoubleToString(ren[0] - gPrevRen25, 6) : "nan";
   outFields[49] = gHavePrev ? DoubleToString(sha[0] - gPrevSha25, 6) : "nan";
   outFields[50] = DoubleToString(renS, 6);
   outFields[51] = DoubleToString(shaS, 6);
   outFields[52] = IntegerToString(patNow);
   outFields[53] = IntegerToString(dir);
   outFields[54] = DoubleToString(stVal, _Digits);
   outFields[55] = DoubleToString((gClose[i] - stVal) / MathMax(atr, _Point), 6);
   outFields[56] = DoubleToString((gClose[i] - stVal) / gClose[i], 8);
   outFields[57] = (gHavePrev && dir != gPrevStDir) ? "1" : "0";
   outFields[58] = IntegerToString(dt.hour);
   outFields[59] = IntegerToString(dt.day_of_week);
   outFields[60] = IntegerToString(SessionOf(dt.hour));
   outFields[61] = "1.0";
   outFields[62] = "OK";

   // --- HUD snapshot of the just processed closed bar ---
   gHudValid     = true;
   gHudTime      = gTime[i];
   gHudClose     = gClose[i];
   gHudAtr       = atr;
   gHudAtrRel    = atrRel;
   gHudStVal     = stVal;
   gHudSpreadPts = (double)gSpread[i];
   gHudDir       = dir;
   gHudPat       = patNow;
   gHudHour      = dt.hour;
   gHudDow       = dt.day_of_week;
   gHudSession   = SessionOf(dt.hour);
   gHudFlip      = (gHavePrev && dir != gPrevStDir) ? 1 : 0;
   for(int w = 0; w < WIN_COUNT; w++)
     {
      gHudRen[w] = ren[w];
      gHudSha[w] = sha[w];
      gHudNv[w]  = nv[w];
     }
   if(nv[0] < InpMinNormVar)      gHudTier = 0;
   else if(ren[0] <= InpHighRenyi) gHudTier = 2;
   else if(sha[0] <= InpBaseShannon) gHudTier = 1;
   else                           gHudTier = 0;

   gPrevAtr = atr;
   gPrevRen25 = ren[0];
   gPrevSha25 = sha[0];
   gPrevStDir = dir;
   gHavePrev = true;
   PushAtrHist(atr);
   return(true);
  }

//+------------------------------------------------------------------+
//| Write feature snapshot                                             |
//+------------------------------------------------------------------+
void WriteFeatureHeader()
  {
   if(gFeaturesHeader) return;
   FileSeek(gFeatureHandle, 0, SEEK_END);
   FileWrite(gFeatureHandle,
             "timestamp", "broker_time", "symbol", "timeframe",
             "open", "high", "low", "close", "tick_volume", "spread",
             "atr", "atr_points", "atr_rel", "spread_rel",
             "log_ret_1", "log_ret_2", "log_ret_3", "log_ret_6", "log_ret_12", "log_ret_24",
             "abs_ret_1", "range_rel", "body_rel", "upper_wick_rel", "lower_wick_rel",
             "std_ret_24", "std_ret_96", "std_ret_288",
             "abs_ret_mean_24", "abs_ret_mean_96", "vol_ratio_24_288",
             "atr_percentile_2016", "log_volume",
             "normalized_variance_w25", "normalized_variance_w50",
             "normalized_variance_w100", "normalized_variance_w200",
             "renyi_w25", "shannon_w25", "renyi_w50", "shannon_w50",
             "renyi_w100", "shannon_w100", "renyi_w200", "shannon_w200",
             "renyi_raw_w25", "shannon_raw_w25",
             "entropy_diff_w25", "renyi_chg_w25", "shannon_chg_w25",
             "renyi_smooth_w25", "shannon_smooth_w25",
             "ordinal_pattern",
             "supertrend_direction", "supertrend_value",
             "st_distance_atr", "st_distance_rel", "st_flip",
             "hour", "dow", "session", "feature_version", "data_quality");
   gFeaturesHeader = true;
  }

void WriteFeatureSnapshot(datetime t, const string &fields[])
  {
   if(gFeatureHandle == INVALID_HANDLE) return;
   WriteFeatureHeader();
   FileSeek(gFeatureHandle, 0, SEEK_END);
   int n = ArraySize(fields);
   // FileWrite supports up to 63 args; write line manually to be safe
   string line = "";
   for(int i = 0; i < n; i++)
     {
      if(i > 0) line += ";";
      line += fields[i];
     }
   FileWriteString(gFeatureHandle, line + "\r\n");
   AddDoneTime(t);
  }

//+------------------------------------------------------------------+
//| Labels                                                             |
//+------------------------------------------------------------------+
void WriteLabelHeader()
  {
   if(gLabelsHeader) return;
   FileSeek(gLabelHandle, 0, SEEK_END);
   FileWrite(gLabelHandle,
             "timestamp", "broker_time", "symbol", "horizon", "future_close",
             "future_return", "future_abs_return", "direction_class",
             "label_threshold", "label_complete", "data_quality");
   gLabelsHeader = true;
  }

void WriteLabel(const Snap &s, int h, double futureClose, int quality)
  {
   if(gLabelHandle == INVALID_HANDLE) return;
   if(LabelDone(s.t, h)) return;
   double futRet = MathLog(futureClose / s.close);
   double absRet = MathAbs(futRet);
   double delta = MathMax(s.spread_rel, InpDeltaK * s.atr_rel * MathSqrt((double)h));
   int dirClass = 0;
   if(futRet > delta) dirClass = 1;
   else if(futRet < -delta) dirClass = -1;
   else dirClass = 0;
   WriteLabelHeader();
   FileSeek(gLabelHandle, 0, SEEK_END);
   string line = StringFormat("%s;%s;%s;%d;%s;%.10f;%.10f;%d;%.10f;1;%d",
                              IsoBroker(s.t), IsoBroker(s.t), _Symbol, h,
                              DoubleToString(futureClose, _Digits),
                              futRet, absRet, dirClass, delta, quality);
   FileWriteString(gLabelHandle, line + "\r\n");
   AddDoneLabel(s.t, h);
  }

void UpdateFutureLabels(int i)
  {
   // current closed bar i completes previous snapshots with matching horizon
   for(int idx = 0; idx < gSnapN; idx++)
     {
      int h = i - gSnaps[idx].idx;
      if(h < 1 || h > InpMaxHorizon) continue;
      int gap = 0;
      int q = ValidateDataIntegrity(i, gap);
      // if calendar gap exists between snapshot and current bar, check h bars exactly
      int barsBetween = i - gSnaps[idx].idx;
      if(barsBetween != h) continue;
      WriteLabel(gSnaps[idx], h, gClose[i], q);
     }
  }

void AddSnapshot(int i, double atr, double spreadRel, double atrRel)
  {
   // keep only snapshots not older than InpMaxHorizon bars
   int keep = 0;
   for(int k = 0; k < gSnapN; k++)
      if(i - gSnaps[k].idx <= InpMaxHorizon) gSnaps[keep++] = gSnaps[k];
   gSnapN = keep;
   ArrayResize(gSnaps, gSnapN + 1);
   Snap s;
   s.t = gTime[i];
   s.idx = i;
   s.close = gClose[i];
   s.spread_rel = spreadRel;
   s.atr_rel = atrRel;
   s.atr = atr;
   gSnaps[gSnapN] = s;
   gSnapN++;
  }

//+------------------------------------------------------------------+
//| Process one closed bar                                             |
//+------------------------------------------------------------------+
bool CaptureClosedBar(int i)
  {
   datetime t = gTime[i];
   if(TimeIn(gDoneTimes, ArraySize(gDoneTimes), t))
     {
      // still need to advance labels snapshots if restored
      double atr0 = 0.0, spRel = 0.0, atrRel = 0.0, stVal = 0.0;
      int dir = 0, pat = 0;
      string dummy[];
      if(CalculateMarketFeatures(i, dummy, atr0, spRel, atrRel, dir, stVal, pat))
        {
         UpdateFutureLabels(i);
        }
      return(false);
     }
   int gap = 0;
   int quality = ValidateDataIntegrity(i, gap);
   if(gQualityHandle != INVALID_HANDLE)
     {
      if(!gQualityHeader)
        {
         FileSeek(gQualityHandle, 0, SEEK_END);
         FileWriteString(gQualityHandle, "timestamp;bar_index;gap_bars;quality\r\n");
         gQualityHeader = true;
        }
      if(gap > 0 || quality == 0)
        {
         string ql = StringFormat("%s;%d;%d;%d\r\n", IsoBroker(t), i, gap, quality);
         FileWriteString(gQualityHandle, ql);
        }
     }

   double atr = 0.0, spreadRel = 0.0, atrRel = 0.0, stVal = 0.0;
   int dir = 0, pat = 0;
   string fields[];
   if(!CalculateMarketFeatures(i, fields, atr, spreadRel, atrRel, dir, stVal, pat))
      return(false);

   WriteFeatureSnapshot(t, fields);
   UpdateFutureLabels(i);
   AddSnapshot(i, atr, spreadRel, atrRel);
   gProcessed++;
   return(true);
  }

//+------------------------------------------------------------------+
//| Restore recent snapshots from features.csv for pending labels      |
//+------------------------------------------------------------------+
void RestoreRecentSnapshots()
  {
   // map processed timestamps to bar indices in loaded array
   int h = FileOpen(InpFeaturesFile, FILE_READ | FILE_TXT | FILE_ANSI | FILE_COMMON);
   if(h == INVALID_HANDLE) return;
   string lines[];
   while(!FileIsEnding(h))
     {
      string line = FileReadString(h);
      if(StringLen(line) < 10) continue;
      if(StringFind(line, "timestamp") >= 0) continue;
      int n = ArraySize(lines);
      if(n < 40) { ArrayResize(lines, n + 1); lines[n] = line; }
      else
        {
         for(int k = 1; k < 40; k++) lines[k - 1] = lines[k];
         lines[39] = line;
        }
     }
   FileClose(h);
   int total = ArraySize(lines);
   for(int i = 0; i < total; i++)
     {
      string parts[];
      int np = StringSplit(lines[i], ';', parts);
      if(np < 14) continue;
      datetime t = StringToTime(parts[0]);
      int bi = -1;
      for(int k = MathMax(0, gN - 50); k < gN; k++)
         if(gTime[k] == t) { bi = k; break; }
      if(bi < 0) continue;
      Snap s;
      s.t = t;
      s.idx = bi;
      s.close = StringToDouble(parts[7]);
      s.spread_rel = StringToDouble(parts[13]);
      s.atr_rel = StringToDouble(parts[12]);
      s.atr = StringToDouble(parts[10]);
      ArrayResize(gSnaps, gSnapN + 1);
      gSnaps[gSnapN] = s;
      gSnapN++;
      if(!TimeIn(gDoneTimes, ArraySize(gDoneTimes), t)) AddDoneTime(t);
     }
   // remove snapshots too old
   int keep = 0;
   for(int k = 0; k < gSnapN; k++)
      if(gN - 1 - gSnaps[k].idx <= InpMaxHorizon) gSnaps[keep++] = gSnaps[k];
   gSnapN = keep;
  }

//+------------------------------------------------------------------+
//| HUD: same look & feel as ManualRenyiAdvisor (read-only)           |
//+------------------------------------------------------------------+
void PutLabel(string suffix, int x, int y, string text, color col,
              int fontSize = 9, bool bold = false)
  {
   string name = PREFIX_OBJ + "HUD_" + suffix;
   if(ObjectFind(0, name) < 0)
     {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetString(0, name, OBJPROP_FONT, bold ? "Consolas Bold" : "Consolas");
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
     }
   ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, name, OBJPROP_ANCHOR, ANCHOR_LEFT_UPPER);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, fontSize);
   ObjectSetInteger(0, name, OBJPROP_COLOR, col);
   ObjectSetString(0, name, OBJPROP_TEXT, text);
  }

string PatternName(int pat)
  {
   if(pat == 0) return "012";
   if(pat == 1) return "021";
   if(pat == 2) return "102";
   if(pat == 3) return "201";
   if(pat == 4) return "120";
   if(pat == 5) return "210";
   return "—";
  }

void UpdateHUD()
  {
   if(!InpShowHUD) return;

   double bid    = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask    = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double spread = ask - bid;
   double pipSz  = (_Digits == 3 || _Digits == 5) ? (_Point * 10.0) : _Point;
   double spPips = spread / pipSz;
   double atrPip = (gHudAtr > 0.0) ? (gHudAtr / pipSz) : 0.0;
   double spRat  = (gHudAtr > 0.0) ? (spread / gHudAtr * 100.0) : 0.0;

   string verdict = "ПРОГРЕВ ИСТОРИИ...";
   color  vColor  = clrGold;
   if(gHudValid)
     {
      if(gHudTier == 2)
        {
         verdict = StringFormat("TIER 2 (ВЫСОК. ПОЛЕЗНОСТЬ) | %s", (gHudDir > 0 ? "BUY" : "SELL"));
         vColor  = clrLimeGreen;
        }
      else if(gHudTier == 1)
        {
         verdict = StringFormat("TIER 1 (БАЗОВАЯ СТРУКТУРА) | %s", (gHudDir > 0 ? "BUY" : "SELL"));
         vColor  = clrDodgerBlue;
        }
      else
        {
         verdict = "TIER 0: ПРОПУСК (СБОР ДАННЫХ)";
         vColor  = clrTomato;
        }
     }

   int boxW = 500;
   int boxH = 240;
   int px = InpOffsetX;
   int py = InpOffsetY;
   string bgName = PREFIX_OBJ + "HUD_BG";
   if(ObjectFind(0, bgName) < 0)
     {
      ObjectCreate(0, bgName, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, bgName, OBJPROP_BORDER_TYPE, BORDER_FLAT);
      ObjectSetInteger(0, bgName, OBJPROP_BGCOLOR, C'18,22,28');
      ObjectSetInteger(0, bgName, OBJPROP_COLOR, C'65,75,90');
      ObjectSetInteger(0, bgName, OBJPROP_WIDTH, 1);
      ObjectSetInteger(0, bgName, OBJPROP_BACK, false);
      ObjectSetInteger(0, bgName, OBJPROP_SELECTABLE, false);
     }
   ObjectSetInteger(0, bgName, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, bgName, OBJPROP_XDISTANCE, px);
   ObjectSetInteger(0, bgName, OBJPROP_YDISTANCE, py);
   ObjectSetInteger(0, bgName, OBJPROP_XSIZE, boxW);
   ObjectSetInteger(0, bgName, OBJPROP_YSIZE, boxH);

   int tx = px + 12;
   int y0 = py + 10;

   PutLabel("L1", tx, y0,
            StringFormat("RENYI RESEARCH %s %s | ST(%.1f) a=%.2f | 25/50/100/200",
                         _Symbol, TfName(), InpSTMult, InpAlpha),
            clrWhite, 9, true);

   PutLabel("L2", tx, y0 + 20, verdict, vColor, 10, true);

   if(gHudValid)
     {
      color hCol = (gHudTier == 2) ? clrLimeGreen : ((gHudTier == 1) ? clrDodgerBlue : clrTomato);
      PutLabel("L3", tx, y0 + 44,
               StringFormat("W25 H%.2f: %.3f (<=%.2f) | H1: %.3f (<=%.2f) | Var: %.2f [%s %.2f]",
                            InpAlpha, gHudRen[0], InpHighRenyi, gHudSha[0], InpBaseShannon,
                            gHudNv[0], (gHudNv[0] >= InpMinNormVar ? "OK >=" : "НИЗК <"),
                            InpMinNormVar),
               hCol, 9, false);
      PutLabel("L4", tx, y0 + 64,
               StringFormat("Renyi: %.3f | %.3f | %.3f | %.3f",
                            gHudRen[0], gHudRen[1], gHudRen[2], gHudRen[3]),
               clrSilver, 9, false);
      PutLabel("L5", tx, y0 + 84,
               StringFormat("Shannon: %.3f | %.3f | %.3f | %.3f",
                            gHudSha[0], gHudSha[1], gHudSha[2], gHudSha[3]),
               clrSilver, 9, false);
      PutLabel("L6", tx, y0 + 104,
               StringFormat("ATR: %.1f п. | Спред: %.2f п. (%.0f%% ATR) | Паттерн: %s",
                            atrPip, spPips, spRat, PatternName(gHudPat)),
               clrSilver, 9, false);
      PutLabel("L7", tx, y0 + 124,
               StringFormat("SuperTrend: %s | стоп %s (%.1f п.) | сброс %s",
                            (gHudDir > 0 ? "BUY" : "SELL"),
                            DoubleToString(gHudStVal, _Digits),
                            (gHudAtr > 0.0 ? MathAbs(gHudClose - gHudStVal) / pipSz : 0.0),
                            (gHudFlip != 0 ? "ДА" : "нет")),
               (gHudDir > 0) ? clrLimeGreen : clrTomato, 9, false);
      PutLabel("L8", tx, y0 + 144,
               StringFormat("Закрытый бар: %s | Прогресс: %s",
                            TimeToString(gHudTime, TIME_DATE | TIME_MINUTES),
                            (gFullDone ? "OK" : "история...")),
               clrSilver, 9, false);
     }
   else
     {
      PutLabel("L3", tx, y0 + 44, "Закрытый бар ещё не обработан", clrSilver, 9, false);
     }

   PutLabel("L9", tx, y0 + 166,
            StringFormat("CSV: features=%d | labels=%d | баров=%d",
                         gProcessed, ArraySize(gDoneLabels), gN),
            clrAqua, 9, true);
   PutLabel("L10", tx, y0 + 186,
            StringFormat("Файл: %s / %s (MQL5 Files Common)", InpFeaturesFile, InpLabelsFile),
            clrGray, 8, false);
   PutLabel("L11", tx, y0 + 204,
            "READ-ONLY сборщик: сделки не открывает",
            clrOrange, 8, true);

   if(InpDrawOverlay && gHudValid)
     {
      string stName = PREFIX_OBJ + "OV_ST";
      if(ObjectFind(0, stName) < 0)
        {
         ObjectCreate(0, stName, OBJ_HLINE, 0, 0, gHudStVal);
         ObjectSetInteger(0, stName, OBJPROP_STYLE, STYLE_DOT);
         ObjectSetInteger(0, stName, OBJPROP_WIDTH, 1);
         ObjectSetInteger(0, stName, OBJPROP_SELECTABLE, false);
        }
      ObjectSetDouble(0, stName, OBJPROP_PRICE, gHudStVal);
      ObjectSetInteger(0, stName, OBJPROP_COLOR,
                       (gHudDir > 0) ? clrLimeGreen : clrTomato);
     }
   ChartRedraw(0);
  }

//+------------------------------------------------------------------+
//| Event handlers                                                     |
//+------------------------------------------------------------------+
int OnInit()
  {
   if(!InitializeResearch()) return(INIT_FAILED);
   if(!LoadClosedHistory()) return(INIT_FAILED);
   RestoreRecentSnapshots();
   UpdateHUD();
   EventSetTimer(1);
   return(INIT_SUCCEEDED);
  }

void OnTimer()
  {
   UpdateHUD();
  }

void OnTick()
  {
   if(!gHistoryLoaded) return;

   // Detect new closed bar: compare last closed bar time with last processed
   datetime lastClosed = iTime(_Symbol, PERIOD_M5, 1);
   if(lastClosed == 0) return;

   if(InpFullHistory && !gFullDone)
     {
      for(int i = gNext; i < gN; i++)
        {
         if(gTime[i] != lastClosed && i == gN - 1 && gTime[i] > lastClosed) break;
         CaptureClosedBar(i);
        }
      gFullDone = true;
      UpdateHUD();
      PrintFormat("ManualRenyiResearch: full pass done processed=%d", gProcessed);
      return;
     }

   // incremental: reload fresh closed bars and process newest
   if(gTime[gN - 1] == lastClosed) return;
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(_Symbol, PERIOD_M5, 1, 400, r);
   if(n <= 0) return;
   // append new closed bars not yet in history
   for(int k = 0; k < n; k++)
     {
      if(r[k].time <= gTime[gN - 1]) continue;
      ArrayResize(gTime, gN + 1);
      ArrayResize(gOpen, gN + 1);
      ArrayResize(gHigh, gN + 1);
      ArrayResize(gLow, gN + 1);
      ArrayResize(gClose, gN + 1);
      ArrayResize(gVol, gN + 1);
      ArrayResize(gSpread, gN + 1);
      gTime[gN] = r[k].time;
      gOpen[gN] = r[k].open;
      gHigh[gN] = r[k].high;
      gLow[gN] = r[k].low;
      gClose[gN] = r[k].close;
      gVol[gN] = r[k].tick_volume;
      gSpread[gN] = (int)r[k].spread;
      gN++;
      CaptureClosedBar(gN - 1);
     }
   UpdateHUD();
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   ObjectsDeleteAll(0, PREFIX_OBJ);
   ChartRedraw(0);
   FinalizeResearch();
  }

void FinalizeResearch()
  {
   if(gFeatureHandle != INVALID_HANDLE) { FileClose(gFeatureHandle); gFeatureHandle = INVALID_HANDLE; }
   if(gLabelHandle != INVALID_HANDLE) { FileClose(gLabelHandle); gLabelHandle = INVALID_HANDLE; }
   if(gQualityHandle != INVALID_HANDLE) { FileClose(gQualityHandle); gQualityHandle = INVALID_HANDLE; }
   PrintFormat("ManualRenyiResearch: finalized processed=%d labels=%d", gProcessed, ArraySize(gDoneLabels));
  }
//+------------------------------------------------------------------+
