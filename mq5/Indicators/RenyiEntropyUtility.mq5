//+------------------------------------------------------------------+
//|                                          RenyiEntropyUtility.mq5 |
//|   Generalized Renyi Permutation Entropy + Variance Risk-Shape    |
//|   Outputs Expected-Utility Regime Tiers (0=Skip, 1=Base, 2=High) |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Standalone Renyi Permutation Entropy (alpha=0.5) + Normalized Variance & Utility Tier"
#property strict

#property indicator_separate_window
#property indicator_buffers 6
#property indicator_plots   2

// Plot 0: Renyi Entropy H_alpha colored by Expected-Utility Tier
#property indicator_type1   DRAW_COLOR_LINE
#property indicator_color1  clrLimeGreen, clrDodgerBlue, clrGold, clrTomato
#property indicator_style1  STYLE_SOLID
#property indicator_width1  2
#property indicator_label1  "Renyi PE (H_alpha)"

// Plot 1: Shannon Entropy H_1 reference curve
#property indicator_type2   DRAW_LINE
#property indicator_color2  clrSilver
#property indicator_style2  STYLE_DOT
#property indicator_width2  1
#property indicator_label2  "Shannon PE (H_1)"

#property indicator_minimum 0.50
#property indicator_maximum 1.03

input group "=== Generalized Renyi & Shannon Entropy ==="
input int    InpWindow        = 25;    // Window length (bars, >= 6)
input double InpAlpha         = 0.50;  // Renyi order alpha (0.50 tail-noise sensitive, 1.0=Shannon)
input int    InpATRPeriod     = 14;    // ATR period for return variance normalization

input group "=== Risk-Shape & Expected Utility Thresholds ==="
input double InpHighUtilRenyi = 0.92;  // Tier 2 (High Utility): max H_alpha (e.g. 0.92)
input double InpBaseShannon   = 0.92;  // Tier 1 (Base Structure): max H_1 Shannon (e.g. 0.92)
input double InpMinNormVar    = 0.47;  // Min normalized return variance Var(r/ATR)
input double InpHighTierMult  = 1.75;  // Suggested Kelly/risk multiplier label in Tier 2

input group "=== Display & Alerts ==="
input bool   InpShowStatus    = true;  // Show live metrics & Utility Tier label
input bool   InpAlertTier2    = false; // Alert on entering Tier 2 (High Utility)

double BufRenyi[];
double BufColor[];
double BufShannon[];
double BufNormVar[];
double BufUtilTier[];
double BufATR[];

string   gObjName   = "REU_Status_Label";
datetime gLastAlert = 0;

//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpWindow < 6 || InpATRPeriod < 2 || InpAlpha <= 0.0)
     {
      Print("RenyiEntropyUtility: invalid parameters");
      return(INIT_PARAMETERS_INCORRECT);
     }

   SetIndexBuffer(0, BufRenyi, INDICATOR_DATA);
   SetIndexBuffer(1, BufColor, INDICATOR_COLOR_INDEX);
   SetIndexBuffer(2, BufShannon, INDICATOR_DATA);
   SetIndexBuffer(3, BufNormVar, INDICATOR_CALCULATIONS);
   SetIndexBuffer(4, BufUtilTier, INDICATOR_CALCULATIONS);
   SetIndexBuffer(5, BufATR, INDICATOR_CALCULATIONS);

   ArraySetAsSeries(BufRenyi, false);
   ArraySetAsSeries(BufColor, false);
   ArraySetAsSeries(BufShannon, false);
   ArraySetAsSeries(BufNormVar, false);
   ArraySetAsSeries(BufUtilTier, false);
   ArraySetAsSeries(BufATR, false);

   PlotIndexSetDouble(0, PLOT_EMPTY_VALUE, EMPTY_VALUE);
   PlotIndexSetDouble(1, PLOT_EMPTY_VALUE, EMPTY_VALUE);

   int drawBegin = MathMax(InpWindow, InpATRPeriod);
   PlotIndexSetInteger(0, PLOT_DRAW_BEGIN, drawBegin);
   PlotIndexSetInteger(1, PLOT_DRAW_BEGIN, drawBegin);

   IndicatorSetInteger(INDICATOR_DIGITS, 3);
   IndicatorSetInteger(INDICATOR_LEVELS, 2);
   IndicatorSetDouble(INDICATOR_LEVELVALUE, 0, InpHighUtilRenyi);
   IndicatorSetDouble(INDICATOR_LEVELVALUE, 1, InpBaseShannon);
   IndicatorSetInteger(INDICATOR_LEVELCOLOR, 0, clrLimeGreen);
   IndicatorSetInteger(INDICATOR_LEVELCOLOR, 1, clrDodgerBlue);
   IndicatorSetInteger(INDICATOR_LEVELSTYLE, 0, STYLE_DOT);
   IndicatorSetInteger(INDICATOR_LEVELSTYLE, 1, STYLE_DOT);

   IndicatorSetString(INDICATOR_SHORTNAME,
                      StringFormat("RenyiUtil(a=%.2f, w=%d | H<=%.2f | Var>=%.2f)",
                                   InpAlpha, InpWindow, InpHighUtilRenyi, InpMinNormVar));
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   ObjectDelete(0, gObjName);
  }

//+------------------------------------------------------------------+
void CalcRenyiAndShannon(int endIdx, const double &close[], double &outRenyi, double &outShannon)
  {
   int counts[6];
   ArrayInitialize(counts, 0);
   int startIdx = endIdx - InpWindow + 1;
   int total    = InpWindow - 2;

   for(int k = startIdx; k <= endIdx - 2; k++)
     {
      double a = close[k];
      double b = close[k + 1];
      double c = close[k + 2];
      int pat  = 0;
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

   double hMax   = MathLog(6.0);
   double hShan  = 0.0;
   double sumPow = 0.0;
   bool   isShan = (MathAbs(InpAlpha - 1.0) < 1e-6);

   for(int p = 0; p < 6; p++)
     {
      if(counts[p] <= 0) continue;
      double prob = (double)counts[p] / (double)total;
      hShan -= prob * MathLog(prob);
      if(!isShan)
         sumPow += MathPow(prob, InpAlpha);
     }

   outShannon = hShan / hMax;
   outRenyi   = isShan ? outShannon : (MathLog(MathMax(1e-12, sumPow)) / (1.0 - InpAlpha)) / hMax;
  }

//+------------------------------------------------------------------+
double CalcNormReturnVariance(int endIdx, const double &close[])
  {
   int nRets = InpWindow - 1;
   if(endIdx < nRets || nRets < 2) return(0.0);

   double sum = 0.0;
   for(int k = endIdx - nRets + 1; k <= endIdx; k++)
     {
      double denom = MathMax(BufATR[k], _Point);
      sum += (close[k] - close[k - 1]) / denom;
     }
   double mu = sum / (double)nRets;

   double sq = 0.0;
   for(int k = endIdx - nRets + 1; k <= endIdx; k++)
     {
      double denom = MathMax(BufATR[k], _Point);
      double d     = ((close[k] - close[k - 1]) / denom) - mu;
      sq += d * d;
     }
   return(sq / (double)nRets);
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
   int minBars = MathMax(InpWindow, InpATRPeriod) + 4;
   if(rates_total < minBars)
      return(0);

   ArraySetAsSeries(time, false);
   ArraySetAsSeries(open, false);
   ArraySetAsSeries(high, false);
   ArraySetAsSeries(low, false);
   ArraySetAsSeries(close, false);

   int start = 0;
   double trSum = 0.0;
   if(prev_calculated <= 1)
     {
      ArrayInitialize(BufRenyi, EMPTY_VALUE);
      ArrayInitialize(BufColor, 3.0);
      ArrayInitialize(BufShannon, EMPTY_VALUE);
      ArrayInitialize(BufNormVar, 0.0);
      ArrayInitialize(BufUtilTier, 0.0);
      ArrayInitialize(BufATR, 0.0);
      start = 0;
     }
   else
     {
      start = prev_calculated - 1;
     }

   for(int i = start; i < rates_total; i++)
     {
      double prevC = (i > 0) ? close[i - 1] : open[i];
      double tr = MathMax(high[i] - low[i],
                          MathMax(MathAbs(high[i] - prevC), MathAbs(low[i] - prevC)));
      if(i < InpATRPeriod)
        {
         trSum += tr;
         BufATR[i] = trSum / (double)(i + 1);
        }
      else
        {
         BufATR[i] = (BufATR[i - 1] * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;
        }

      if(i < minBars - 1)
         continue;

      double hR = 1.0, hS = 1.0;
      CalcRenyiAndShannon(i, close, hR, hS);
      double varR = CalcNormReturnVariance(i, close);

      BufRenyi[i]   = hR;
      BufShannon[i] = hS;
      BufNormVar[i] = varR;

      // Decision-theoretic tiering:
      // Tier 2 (Green): Renyi <= InpHighUtilRenyi AND Var >= InpMinNormVar -> High Expected Utility
      // Tier 1 (Blue):  Shannon <= InpBaseShannon AND Var >= InpMinNormVar -> Base Structure
      // LowVar (Gold):  Low entropy but Var < InpMinNormVar -> dead/sticky drift, skip
      // Chaos  (Red):   High entropy -> negative expected utility, skip
      if(varR >= InpMinNormVar && hR <= InpHighUtilRenyi)
        {
         BufUtilTier[i] = 2.0;
         BufColor[i]    = 0.0; // LimeGreen
        }
      else if(varR >= InpMinNormVar && hS <= InpBaseShannon)
        {
         BufUtilTier[i] = 1.0;
         BufColor[i]    = 1.0; // DodgerBlue
        }
      else if(hS <= InpBaseShannon || hR <= InpHighUtilRenyi)
        {
         BufUtilTier[i] = 0.0;
         BufColor[i]    = 2.0; // Gold: Low-var dead zone
        }
      else
        {
         BufUtilTier[i] = 0.0;
         BufColor[i]    = 3.0; // Tomato: Chaos
        }
     }

   int closedIdx = rates_total - 2;
   if(closedIdx >= minBars)
     {
      if(InpShowStatus)
         DrawStatus(BufRenyi[closedIdx], BufShannon[closedIdx], BufNormVar[closedIdx], (int)BufUtilTier[closedIdx], (int)BufColor[closedIdx]);

      if(InpAlertTier2 && closedIdx > minBars &&
         BufUtilTier[closedIdx] == 2.0 && BufUtilTier[closedIdx - 1] < 2.0 &&
         time[closedIdx] != gLastAlert)
        {
         gLastAlert = time[closedIdx];
         Alert(StringFormat("%s %s: TIER 2 High Utility (H%.2f=%.3f, Var=%.2f)",
                            _Symbol, EnumToString(_Period), InpAlpha, BufRenyi[closedIdx], BufNormVar[closedIdx]));
        }
     }

   return(rates_total);
  }

//+------------------------------------------------------------------+
void DrawStatus(double hR, double hS, double varR, int tier, int colIdx)
  {
   int subwin = ChartWindowFind();
   if(subwin < 0) subwin = 1;

   string desc = "TIER 0 (CHAOS - SKIP)";
   color  col  = clrTomato;
   if(tier == 2)
     {
      desc = StringFormat("TIER 2 (HIGH UTIL x%.2f)", InpHighTierMult);
      col  = clrLimeGreen;
     }
   else if(tier == 1)
     {
      desc = "TIER 1 (BASE UTIL x1.0)";
      col  = clrDodgerBlue;
     }
   else if(colIdx == 2)
     {
      desc = "TIER 0 (LOW VAR - SKIP)";
      col  = clrGold;
     }

   if(ObjectFind(0, gObjName) < 0)
     {
      ObjectCreate(0, gObjName, OBJ_LABEL, subwin, 0, 0);
      ObjectSetInteger(0, gObjName, OBJPROP_CORNER, CORNER_RIGHT_UPPER);
      ObjectSetInteger(0, gObjName, OBJPROP_ANCHOR, ANCHOR_RIGHT_UPPER);
      ObjectSetInteger(0, gObjName, OBJPROP_XDISTANCE, 12);
      ObjectSetInteger(0, gObjName, OBJPROP_YDISTANCE, 8);
      ObjectSetInteger(0, gObjName, OBJPROP_FONTSIZE, 9);
      ObjectSetString(0, gObjName, OBJPROP_FONT, "Consolas");
     }
   ObjectSetInteger(0, gObjName, OBJPROP_COLOR, col);
   ObjectSetString(0, gObjName, OBJPROP_TEXT,
                    StringFormat("H%.2f=%.3f | H1=%.3f | Var=%.2f | %s",
                                 InpAlpha, hR, hS, varR, desc));
  }
//+------------------------------------------------------------------+
