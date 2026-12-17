//+------------------------------------------------------------------+
//|                                            EntropyStateDrift.mq5 |
//|  Predictive layer on top of Renyi permutation entropy.           |
//|                                                                  |
//|  Entropy describes the past window; it says nothing about the    |
//|  future. This indicator estimates the conditional expectation of |
//|  the forward return given the current state                      |
//|      s_t = (H_alpha bucket, normalized variance bucket, trend)   |
//|      E[ r_{t->t+h} / ATR_t | s_t ]                               |
//|  with an exponentially weighted running estimator and its        |
//|  t-statistic, so a trade is allowed only when the conditional    |
//|  drift is statistically distinguishable from zero.               |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Renyi entropy + variance state -> conditional drift E[r|state] with t-stat"
#property strict

#property indicator_separate_window
#property indicator_buffers 6
#property indicator_plots   2

#property indicator_type1   DRAW_HISTOGRAM
#property indicator_color1  clrDodgerBlue
#property indicator_width1  2
#property indicator_label1  "E[r|state] in ATR"

#property indicator_type2   DRAW_LINE
#property indicator_color2  clrGold
#property indicator_width2  1
#property indicator_label2  "t-stat"

input int             InpWindow        = 25;    // Permutation window (bars)
input double          InpAlpha         = 0.50;  // Renyi order alpha
input int             InpATRPeriod     = 14;    // ATR period
input int             InpSmaPeriod     = 50;    // Trend split: close vs SMA
input double          InpHitCut1       = 0.90;  // H_alpha bucket edge 1
input double          InpHitCut2       = 0.95;  // H_alpha bucket edge 2
input double          InpVarCut1       = 0.35;  // Normalized variance bucket edge 1
input double          InpVarCut2       = 0.55;  // Normalized variance bucket edge 2

input int             InpHorizon       = 4;     // Forward horizon h (bars)
input double          InpDecay         = 0.995; // Exponential forgetting per sample
input int             InpMinSamples    = 40;    // Minimum effective samples per cell

double MuBuf[];
double TBuf[];
double HBuf[];
double VBuf[];
double AtrBuf[];
double CellBuf[];

#define CELLS 18
double gSum[CELLS];
double gSq[CELLS];
double gN[CELLS];


//+------------------------------------------------------------------+
int OnInit()
  {
   PrintFormat("ESD paramdump: win=%.2f alpha=%.4f atr=%.2f sma=%.2f h1=%.3f h2=%.3f v1=%.3f v2=%.3f hor=%.2f decay=%.3f minn=%.2f",
               (double)InpWindow, InpAlpha, (double)InpATRPeriod, (double)InpSmaPeriod,
               InpHitCut1, InpHitCut2, InpVarCut1, InpVarCut2, (double)InpHorizon, InpDecay, (double)InpMinSamples);
   if(InpWindow < 6 || InpATRPeriod < 2 || InpAlpha <= 0.0 || InpHorizon < 1)
     {
      Print("EntropyStateDrift: invalid parameters");
      return(INIT_PARAMETERS_INCORRECT);
     }

   SetIndexBuffer(0, MuBuf,  INDICATOR_DATA);
   SetIndexBuffer(1, TBuf,   INDICATOR_DATA);
   SetIndexBuffer(2, HBuf,   INDICATOR_CALCULATIONS);
   SetIndexBuffer(3, VBuf,   INDICATOR_CALCULATIONS);
   SetIndexBuffer(4, AtrBuf, INDICATOR_CALCULATIONS);
   SetIndexBuffer(5, CellBuf, INDICATOR_CALCULATIONS);

   ArraySetAsSeries(MuBuf, false);
   ArraySetAsSeries(TBuf, false);
   ArraySetAsSeries(HBuf, false);
   ArraySetAsSeries(VBuf, false);
   ArraySetAsSeries(AtrBuf, false);
   ArraySetAsSeries(CellBuf, false);

   PlotIndexSetDouble(0, PLOT_EMPTY_VALUE, EMPTY_VALUE);
   PlotIndexSetDouble(1, PLOT_EMPTY_VALUE, EMPTY_VALUE);

   IndicatorSetInteger(INDICATOR_DIGITS, 4);
   IndicatorSetString(INDICATOR_SHORTNAME,
                      StringFormat("EntropyDrift(a=%.2f,w=%d,h=%d,decay=%.3f)",
                                   InpAlpha, InpWindow, InpHorizon, InpDecay));
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason) { }

//+------------------------------------------------------------------+
//| Renyi + Shannon permutation entropy over close[] window          |
//+------------------------------------------------------------------+
void CalcEntropy(const double &close[], int endIdx, double &outRenyi, double &outShannon)
  {
   int counts[6];
   ArrayInitialize(counts, 0);
   int startIdx = endIdx - InpWindow + 1;
   int total    = InpWindow - 2;
   if(total <= 0) { outRenyi = 0.0; outShannon = 0.0; return; }

   for(int k = startIdx; k <= endIdx - 2; k++)
     {
      double a = close[k], b = close[k + 1], c = close[k + 2];
      int pat = 0;
      if(a <= b)
        {
         if(b <= c)      pat = 0;
         else if(a <= c) pat = 1;
         else            pat = 4;
        }
      else
        {
         if(a <= c)      pat = 2;
         else if(b <= c) pat = 3;
         else            pat = 5;
        }
      counts[pat]++;
     }

   double hMax = MathLog(6.0), hShan = 0.0, sumPow = 0.0;
   bool isShan = (MathAbs(InpAlpha - 1.0) < 1e-6);

   for(int p = 0; p < 6; p++)
     {
      if(counts[p] <= 0) continue;
      double prob = (double)counts[p] / (double)total;
      hShan -= prob * MathLog(prob);
      if(!isShan) sumPow += MathPow(prob, InpAlpha);
     }

   outShannon = hShan / hMax;
   outRenyi   = isShan ? outShannon : (MathLog(MathMax(1e-12, sumPow)) / (1.0 - InpAlpha)) / hMax;
  }

//+------------------------------------------------------------------+
int HBucket(double h)
  {
   if(h <= InpHitCut1) return(0);
   if(h <= InpHitCut2) return(1);
   return(2);
  }

int VBucket(double v)
  {
   if(v <= InpVarCut1) return(0);
   if(v <= InpVarCut2) return(1);
   return(2);
  }

//+------------------------------------------------------------------+
int OnCalculate(const int rates_total,
                const int prev_calculated,
                const datetime &time[],
                const double &open[],
                const double &high[],
                const double &low[],
                const double &close[],
                const long &tick_volume[],
                const long &volume[],
                const int &spread[])
  {
   int minBars = MathMax(InpWindow, InpATRPeriod + InpSmaPeriod) + InpHorizon + 4;
   if(rates_total < minBars)
      return(0);

   int start;
   if(prev_calculated == 0)
     {
      ArrayInitialize(gSum, 0.0);
      ArrayInitialize(gSq, 0.0);
      ArrayInitialize(gN, 0.0);
      start = minBars;
      for(int i = 0; i < start; i++)
        {
         MuBuf[i] = EMPTY_VALUE; TBuf[i] = EMPTY_VALUE;
         HBuf[i] = 0.0; VBuf[i] = 0.0; AtrBuf[i] = 0.0; CellBuf[i] = -1;
        }
     }
   else
      start = prev_calculated - 1;

   for(int i = start; i < rates_total; i++)
     {
      if(i < minBars)
        {
         MuBuf[i] = EMPTY_VALUE; TBuf[i] = EMPTY_VALUE;
         HBuf[i] = 0.0; VBuf[i] = 0.0; AtrBuf[i] = 0.0; CellBuf[i] = -1;
         continue;
        }
      // --- ATR (simple average of true range over InpATRPeriod) ---
      double atrSum = 0.0;
      for(int k = i - InpATRPeriod + 1; k <= i; k++)
        {
         double tr = MathMax(high[k] - low[k],
                             MathMax(MathAbs(high[k] - close[k - 1]), MathAbs(low[k] - close[k - 1])));
         atrSum += tr;
        }
      double atr = atrSum / InpATRPeriod;
      AtrBuf[i] = atr;

      // --- entropy + variance of returns normalized by ATR ---
      double hR, hS;
      CalcEntropy(close, i, hR, hS);
      HBuf[i] = hR;

      double vSum = 0.0, vMean = 0.0;
      int nRets = InpWindow - 1;
      for(int k = i - nRets + 1; k <= i; k++)
         vMean += (close[k] - close[k - 1]) / MathMax(AtrBuf[k], _Point);
      vMean /= (double)nRets;
      for(int k = i - nRets + 1; k <= i; k++)
        {
         double d = (close[k] - close[k - 1]) / MathMax(AtrBuf[k], _Point) - vMean;
         vSum += d * d;
        }
      VBuf[i] = vSum / (double)nRets;

      double smaVal = 0.0;
      for(int k = i - InpSmaPeriod + 1; k <= i; k++) smaVal += close[k];
      smaVal /= (double)InpSmaPeriod;
      int trend = (close[i] > smaVal) ? 1 : 0;
      CellBuf[i] = HBucket(hR) * 6 + VBucket(VBuf[i]) * 2 + trend;

      // --- feed the estimator with the sample that just became known: state at i-h ---
      int src = i - InpHorizon;
      if(src >= minBars && src < rates_total && AtrBuf[src] > 0.0)
        {
         int c = (int)CellBuf[src];
         if(c >= 0 && c < CELLS)
           {
            double fwd = (close[i] - close[src]) / AtrBuf[src];
            gSum[c] = gSum[c] * InpDecay + fwd;
            gSq[c]  = gSq[c]  * InpDecay + fwd * fwd;
            gN[c]   = gN[c]   * InpDecay + 1.0;
           }
        }

      // --- conditional drift and its t-statistic for the current state ---
      int cur = (int)CellBuf[i];
      double mu = EMPTY_VALUE, t = EMPTY_VALUE;
      if(cur >= 0 && cur < CELLS && gN[cur] >= InpMinSamples)
        {
         double n = gN[cur];
         double mean = gSum[cur] / n;
         double var  = MathMax(1e-12, gSq[cur] / n - mean * mean);
         double se   = MathSqrt(var / n);
         mu = mean;
         t  = (se > 0.0) ? mean / se : 0.0;
        }

      MuBuf[i] = mu;
      TBuf[i]  = t;
     }

   return(rates_total);
  }
//+------------------------------------------------------------------+
