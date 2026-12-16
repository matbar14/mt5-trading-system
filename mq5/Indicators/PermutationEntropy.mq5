//+------------------------------------------------------------------+
//|                                          PermutationEntropy.mq5  |
//|         Bandt-Pompe Permutation Entropy (Order=3) Intraday Gauge |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Normalized Bandt-Pompe Permutation Entropy (order=3) for intraday regime filtering"
#property strict

#property indicator_separate_window
#property indicator_buffers 3
#property indicator_plots   1

#property indicator_type1   DRAW_COLOR_LINE
#property indicator_color1  clrLimeGreen, clrGold, clrTomato
#property indicator_style1  STYLE_SOLID
#property indicator_width1  2
#property indicator_label1  "Permutation Entropy"

#property indicator_minimum 0.45
#property indicator_maximum 1.02

input int                InpWindow         = 25;           // Window length (bars, >= 6)
input ENUM_APPLIED_PRICE InpAppliedPrice   = PRICE_CLOSE;  // Price source
input int                InpSmoothPeriod   = 1;            // EMA smoothing (1 = raw, >1 smooth)
input double             InpTrendThreshold = 0.90;         // Green zone max PE (structure / trend)
input double             InpChaosThreshold = 0.94;         // Red zone min PE (chop / noise)
input bool               InpShowStatus     = true;         // Show live regime text in subwindow
input bool               InpAlertOnEntry   = false;        // Alert when PE drops into green zone

double BufPE[];
double BufColor[];
double BufRegime[];

string   gObjName    = "PE_Regime_Label";
datetime gLastAlert  = 0;

//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpWindow < 6)
     {
      Print("PermutationEntropy: InpWindow must be >= 6");
      return(INIT_PARAMETERS_INCORRECT);
     }

   SetIndexBuffer(0, BufPE, INDICATOR_DATA);
   SetIndexBuffer(1, BufColor, INDICATOR_COLOR_INDEX);
   SetIndexBuffer(2, BufRegime, INDICATOR_CALCULATIONS);

   ArraySetAsSeries(BufPE, false);
   ArraySetAsSeries(BufColor, false);
   ArraySetAsSeries(BufRegime, false);

   PlotIndexSetDouble(0, PLOT_EMPTY_VALUE, EMPTY_VALUE);
   PlotIndexSetInteger(0, PLOT_DRAW_BEGIN, InpWindow);

   IndicatorSetInteger(INDICATOR_DIGITS, 3);
   IndicatorSetInteger(INDICATOR_LEVELS, 2);
   IndicatorSetDouble(INDICATOR_LEVELVALUE, 0, InpTrendThreshold);
   IndicatorSetDouble(INDICATOR_LEVELVALUE, 1, InpChaosThreshold);
   IndicatorSetInteger(INDICATOR_LEVELCOLOR, 0, clrLimeGreen);
   IndicatorSetInteger(INDICATOR_LEVELCOLOR, 1, clrTomato);
   IndicatorSetInteger(INDICATOR_LEVELSTYLE, 0, STYLE_DOT);
   IndicatorSetInteger(INDICATOR_LEVELSTYLE, 1, STYLE_DOT);

   IndicatorSetString(INDICATOR_SHORTNAME,
                      StringFormat("PermEntropy(%d, th=%.2f/%.2f)", InpWindow, InpTrendThreshold, InpChaosThreshold));
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   ObjectDelete(0, gObjName);
  }

//+------------------------------------------------------------------+
double GetBarPrice(int idx,
                   const double &open[],
                   const double &high[],
                   const double &low[],
                   const double &close[])
  {
   switch(InpAppliedPrice)
     {
      case PRICE_OPEN:     return(open[idx]);
      case PRICE_HIGH:     return(high[idx]);
      case PRICE_LOW:      return(low[idx]);
      case PRICE_MEDIAN:   return(0.5 * (high[idx] + low[idx]));
      case PRICE_TYPICAL:  return((high[idx] + low[idx] + close[idx]) / 3.0);
      case PRICE_WEIGHTED: return((high[idx] + low[idx] + 2.0 * close[idx]) / 4.0);
      default:             return(close[idx]);
     }
  }

//+------------------------------------------------------------------+
double CalcPE3(int endIdx,
               const double &open[],
               const double &high[],
               const double &low[],
               const double &close[])
  {
   int counts[6];
   ArrayInitialize(counts, 0);
   int startIdx = endIdx - InpWindow + 1;
   int total    = InpWindow - 2;

   for(int k = startIdx; k <= endIdx - 2; k++)
     {
      double a = GetBarPrice(k, open, high, low, close);
      double b = GetBarPrice(k + 1, open, high, low, close);
      double c = GetBarPrice(k + 2, open, high, low, close);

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
   if(rates_total < InpWindow + 2)
      return(0);

   ArraySetAsSeries(time, false);
   ArraySetAsSeries(open, false);
   ArraySetAsSeries(high, false);
   ArraySetAsSeries(low, false);
   ArraySetAsSeries(close, false);

   int start = (prev_calculated <= InpWindow) ? (InpWindow - 1) : (prev_calculated - 1);
   if(prev_calculated == 0)
     {
      for(int i = 0; i < InpWindow - 1; i++)
        {
         BufPE[i]     = EMPTY_VALUE;
         BufColor[i]  = 1.0;
         BufRegime[i] = 0.0;
        }
     }

   double alpha = (InpSmoothPeriod > 1) ? (2.0 / (InpSmoothPeriod + 1.0)) : 1.0;

   for(int i = start; i < rates_total; i++)
     {
      double rawPE = CalcPE3(i, open, high, low, close);
      double val   = rawPE;
      if(InpSmoothPeriod > 1 && i > InpWindow - 1 && BufPE[i - 1] != EMPTY_VALUE)
         val = alpha * rawPE + (1.0 - alpha) * BufPE[i - 1];

      BufPE[i] = val;
      if(val <= InpTrendThreshold)
        {
         BufColor[i]  = 0.0; // Green: structured / trend-friendly
         BufRegime[i] = 1.0;
        }
      else if(val >= InpChaosThreshold)
        {
         BufColor[i]  = 2.0; // Red: high chaos / skip breakouts
         BufRegime[i] = -1.0;
        }
      else
        {
         BufColor[i]  = 1.0; // Neutral
         BufRegime[i] = 0.0;
        }
     }

   int closedIdx = rates_total - 2;
   if(closedIdx >= InpWindow)
     {
      if(InpShowStatus)
         DrawStatusLabel(BufPE[closedIdx], BufPE[rates_total - 1]);

      if(InpAlertOnEntry && closedIdx > InpWindow &&
         BufPE[closedIdx] <= InpTrendThreshold &&
         BufPE[closedIdx - 1] > InpTrendThreshold &&
         time[closedIdx] != gLastAlert)
        {
         gLastAlert = time[closedIdx];
         Alert(StringFormat("%s %s: Permutation Entropy entered STRUCTURE zone (PE=%.3f <= %.2f)",
                            _Symbol, EnumToString(_Period), BufPE[closedIdx], InpTrendThreshold));
        }
     }

   return(rates_total);
  }

//+------------------------------------------------------------------+
void DrawStatusLabel(double closedPE, double livePE)
  {
   int subwin = ChartWindowFind();
   if(subwin < 0) subwin = 1;

   string regime = "NEUTRAL";
   color  col    = clrGold;
   if(closedPE <= InpTrendThreshold)
     {
      regime = "STRUCTURE (TREND OK)";
      col    = clrLimeGreen;
     }
   else if(closedPE >= InpChaosThreshold)
     {
      regime = "CHAOS (NO BREAKOUTS)";
      col    = clrTomato;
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
                    StringFormat("Closed PE=%.3f | Live=%.3f | %s", closedPE, livePE, regime));
  }
//+------------------------------------------------------------------+
