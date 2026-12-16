//+------------------------------------------------------------------+
//|                                 SuperTrend_Entropy_Signals.mq5   |
//|      Main-chart SuperTrend + Permutation Entropy Entry Arrows    |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Plots SuperTrend trailing stop line and BUY/SELL arrows filtered by Permutation Entropy"
#property strict

#property indicator_chart_window
#property indicator_buffers 6
#property indicator_plots   3

// Plot 0: SuperTrend line (Green = Bullish / SL below, Red = Bearish / SL above)
#property indicator_type1   DRAW_COLOR_LINE
#property indicator_color1  clrLimeGreen, clrTomato
#property indicator_style1  STYLE_SOLID
#property indicator_width1  2
#property indicator_label1  "SuperTrend"

// Plot 1: BUY signal arrows
#property indicator_type2   DRAW_ARROW
#property indicator_color2  clrLimeGreen
#property indicator_width2  2
#property indicator_label2  "BUY Signal"

// Plot 2: SELL signal arrows
#property indicator_type3   DRAW_ARROW
#property indicator_color3  clrTomato
#property indicator_width3  2
#property indicator_label3  "SELL Signal"

input group "=== SuperTrend ==="
input int    InpATRPeriod        = 14;     // ATR period (Wilder)
input double InpSTMult           = 3.50;   // SuperTrend ATR mult (3.5 for M15, 4.5 for M5)

input group "=== Permutation Entropy Filter ==="
input int    InpPEWindow         = 25;     // Permutation Entropy window (bars)
input double InpMaxPE            = 0.92;   // Max PE to allow arrow (0.92 M15, 0.90 M5)

input group "=== Session Filter (Server Time / UTC on Exness) ==="
input bool   InpUseSession       = true;   // Filter arrows by active session hours
input int    InpSessionStartHour = 7;      // Session start hour
input int    InpSessionEndHour   = 17;     // Session end hour (exclusive)
input bool   InpSkipRollover     = true;   // Skip 21:00..22:59 server hours

input group "=== Display & Alerts ==="
input bool   InpShowStatus       = true;   // Show live status label on chart
input bool   InpAlertOnSignal    = false;  // Popup alert on new BUY/SELL arrow

double BufST[];
double BufSTColor[];
double BufBuy[];
double BufSell[];
double BufATR[];
double BufPE[];

string   gStatusObj = "ST_PE_ChartStatus";
datetime gLastAlert = 0;

//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpATRPeriod < 2 || InpPEWindow < 6)
      return(INIT_PARAMETERS_INCORRECT);

   SetIndexBuffer(0, BufST, INDICATOR_DATA);
   SetIndexBuffer(1, BufSTColor, INDICATOR_COLOR_INDEX);
   SetIndexBuffer(2, BufBuy, INDICATOR_DATA);
   SetIndexBuffer(3, BufSell, INDICATOR_DATA);
   SetIndexBuffer(4, BufATR, INDICATOR_CALCULATIONS);
   SetIndexBuffer(5, BufPE, INDICATOR_CALCULATIONS);

   ArraySetAsSeries(BufST, false);
   ArraySetAsSeries(BufSTColor, false);
   ArraySetAsSeries(BufBuy, false);
   ArraySetAsSeries(BufSell, false);
   ArraySetAsSeries(BufATR, false);
   ArraySetAsSeries(BufPE, false);

   PlotIndexSetDouble(0, PLOT_EMPTY_VALUE, EMPTY_VALUE);
   PlotIndexSetDouble(1, PLOT_EMPTY_VALUE, EMPTY_VALUE);
   PlotIndexSetDouble(2, PLOT_EMPTY_VALUE, EMPTY_VALUE);

   PlotIndexSetInteger(1, PLOT_ARROW, 233); // Up arrow
   PlotIndexSetInteger(2, PLOT_ARROW, 234); // Down arrow

   int drawBegin = MathMax(InpATRPeriod, InpPEWindow);
   PlotIndexSetInteger(0, PLOT_DRAW_BEGIN, drawBegin);
   PlotIndexSetInteger(1, PLOT_DRAW_BEGIN, drawBegin);
   PlotIndexSetInteger(2, PLOT_DRAW_BEGIN, drawBegin);

   IndicatorSetInteger(INDICATOR_DIGITS, _Digits);
   IndicatorSetString(INDICATOR_SHORTNAME,
                      StringFormat("SuperTrend+PE(%d,%.2f | PE<=%.2f)", InpATRPeriod, InpSTMult, InpMaxPE));
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   ObjectDelete(0, gStatusObj);
  }

//+------------------------------------------------------------------+
double CalcPE3Close(int endIdx, const double &close[])
  {
   int counts[6];
   ArrayInitialize(counts, 0);
   int startIdx = endIdx - InpPEWindow + 1;
   int total    = InpPEWindow - 2;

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
bool AllowSessionBar(datetime barTime)
  {
   MqlDateTime dt;
   TimeToStruct(barTime, dt);
   if(InpSkipRollover && (dt.hour == 21 || dt.hour == 22))
      return(false);
   if(!InpUseSession)
      return(true);
   if(InpSessionStartHour <= InpSessionEndHour)
      return(dt.hour >= InpSessionStartHour && dt.hour < InpSessionEndHour);
   return(dt.hour >= InpSessionStartHour || dt.hour < InpSessionEndHour);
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
   int minBars = MathMax(InpATRPeriod, InpPEWindow) + 5;
   if(rates_total < minBars)
      return(0);

   ArraySetAsSeries(time, false);
   ArraySetAsSeries(open, false);
   ArraySetAsSeries(high, false);
   ArraySetAsSeries(low, false);
   ArraySetAsSeries(close, false);

   // Track closed-bar state up to rates_total - 2 so live bar updates stay immune to intra-bar flips
   static double sClosedUpper = 0.0;
   static double sClosedLower = 0.0;
   static int    sClosedDir   = 1;
   static int    sClosedIdx   = -1;

   bool fullPass = (prev_calculated <= 1 || sClosedIdx < InpATRPeriod || prev_calculated - 1 <= sClosedIdx);
   int  from     = 0;
   double trSum  = 0.0;
   double upper  = 0.0;
   double lower  = 0.0;
   int    dir    = 1;

   if(fullPass)
     {
      ArrayInitialize(BufST, EMPTY_VALUE);
      ArrayInitialize(BufSTColor, 0.0);
      ArrayInitialize(BufBuy, EMPTY_VALUE);
      ArrayInitialize(BufSell, EMPTY_VALUE);
      ArrayInitialize(BufATR, 0.0);
      ArrayInitialize(BufPE, 1.0);
     }
   else
     {
      from  = sClosedIdx + 1;
      upper = sClosedUpper;
      lower = sClosedLower;
      dir   = sClosedDir;
     }

   for(int i = from; i < rates_total; i++)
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

      BufPE[i] = (i >= InpPEWindow - 1) ? CalcPE3Close(i, close) : 1.0;

      double hl   = 0.5 * (high[i] + low[i]);
      double rawU = hl + InpSTMult * BufATR[i];
      double rawL = hl - InpSTMult * BufATR[i];

      if(i < InpATRPeriod)
        {
         upper = rawU;
         lower = rawL;
         dir   = (close[i] >= hl) ? 1 : -1;
         BufST[i]      = (dir > 0) ? lower : upper;
         BufSTColor[i] = (dir > 0) ? 0.0 : 1.0;
         continue;
        }

      double prevUpper = upper;
      double prevLower = lower;
      int    prevDir   = dir;

      upper = (close[i - 1] <= prevUpper) ? MathMin(rawU, prevUpper) : rawU;
      lower = (close[i - 1] >= prevLower) ? MathMax(rawL, prevLower) : rawL;

      if(prevDir == 1 && close[i] < lower)
         dir = -1;
      else if(prevDir == -1 && close[i] > upper)
         dir = 1;

      BufST[i]      = (dir > 0) ? lower : upper;
      BufSTColor[i] = (dir > 0) ? 0.0 : 1.0;
      BufBuy[i]     = EMPTY_VALUE;
      BufSell[i]    = EMPTY_VALUE;

      if(dir != prevDir && i >= InpPEWindow && BufPE[i] <= InpMaxPE && AllowSessionBar(time[i]))
        {
         double pad = 0.35 * BufATR[i];
         if(dir > 0)
            BufBuy[i] = low[i] - pad;
         else
            BufSell[i] = high[i] + pad;
        }

      if(i == rates_total - 2)
        {
         sClosedUpper = upper;
         sClosedLower = lower;
         sClosedDir   = dir;
         sClosedIdx   = i;
        }
     }

   int closedBar = rates_total - 2;
   if(closedBar >= minBars)
     {
      if(InpShowStatus)
         DrawStatus(BufSTColor[closedBar] < 0.5 ? 1 : -1, BufST[closedBar], BufPE[closedBar], AllowSessionBar(time[closedBar]));

      if(InpAlertOnSignal && time[closedBar] != gLastAlert)
        {
         if(BufBuy[closedBar] != EMPTY_VALUE)
           {
            gLastAlert = time[closedBar];
            Alert(StringFormat("%s %s BUY Signal | PE=%.3f | SL=%.5f",
                               _Symbol, EnumToString(_Period), BufPE[closedBar], BufST[closedBar]));
           }
         else if(BufSell[closedBar] != EMPTY_VALUE)
           {
            gLastAlert = time[closedBar];
            Alert(StringFormat("%s %s SELL Signal | PE=%.3f | SL=%.5f",
                               _Symbol, EnumToString(_Period), BufPE[closedBar], BufST[closedBar]));
           }
        }
     }

   return(rates_total);
  }

//+------------------------------------------------------------------+
void DrawStatus(int dir, double stPx, double pe, bool inSess)
  {
   string side  = (dir > 0) ? "BULL (SL below)" : "BEAR (SL above)";
   string peStr = (pe <= InpMaxPE) ? StringFormat("PE=%.3f OK", pe) : StringFormat("PE=%.3f HIGH", pe);
   string sess  = inSess ? "SESS ON" : "OUT OF SESS";
   color  col   = (pe <= InpMaxPE && inSess) ? ((dir > 0) ? clrLimeGreen : clrTomato) : clrGold;

   if(ObjectFind(0, gStatusObj) < 0)
     {
      ObjectCreate(0, gStatusObj, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, gStatusObj, OBJPROP_CORNER, CORNER_RIGHT_UPPER);
      ObjectSetInteger(0, gStatusObj, OBJPROP_ANCHOR, ANCHOR_RIGHT_UPPER);
      ObjectSetInteger(0, gStatusObj, OBJPROP_XDISTANCE, 14);
      ObjectSetInteger(0, gStatusObj, OBJPROP_YDISTANCE, 18);
      ObjectSetInteger(0, gStatusObj, OBJPROP_FONTSIZE, 9);
      ObjectSetString(0, gStatusObj, OBJPROP_FONT, "Consolas");
     }
   ObjectSetInteger(0, gStatusObj, OBJPROP_COLOR, col);
   ObjectSetString(0, gStatusObj, OBJPROP_TEXT,
                    StringFormat("%s | %s | %s | %s", side, DoubleToString(stPx, _Digits), peStr, sess));
  }
//+------------------------------------------------------------------+
