//+------------------------------------------------------------------+
//|                                          ManualRenyiAdvisor.mq5  |
//|   Read-Only Intraday Manual Advisor (SuperTrend + Renyi H_0.5    |
//|   + Normalized Return Variance + Expected-Utility Lot Sizing)    |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Manual trading advisor EA based on Renyi Entropy, Variance risk-shape, and Utility tiers (never trades)"
#property strict

input group "=== Renyi Entropy & SuperTrend ==="
input bool   InpAutoTFSettings   = true;   // Auto-tune M5 (4.5 / 0.90) vs M15+ (3.5 / 0.92)
input int    InpATRPeriod        = 14;     // ATR period (Wilder)
input double InpSTMult           = 3.50;   // Manual SuperTrend ATR mult (if AutoTF=false)
input int    InpPEWindow         = 25;     // Window length (bars)
input double InpAlpha            = 0.50;   // Renyi order alpha (0.50 = tail-noise sensitive)
input double InpHighUtilRenyi    = 0.92;   // Tier 2 max H_alpha (if AutoTF=false)
input double InpBaseShannon      = 0.92;   // Tier 1 max H_1 Shannon (if AutoTF=false)
input double InpMinNormVar       = 0.47;   // Min normalized return variance Var(ret/ATR)

input group "=== Expected-Utility Risk Calculator ==="
input double InpBaseRiskPct      = 1.00;   // Target risk % in Tier 1 (Base Utility)
input double InpTier2Mult        = 1.75;   // Risk multiplier in Tier 2 (High Utility)
input double InpMaxSpreadATR     = 0.35;   // Warn if Spread / ATR exceeds this ratio

input group "=== Session Filter (Server Time / UTC on Exness) ==="
input bool   InpUseSession       = true;   // Active session gate for entry signals
input int    InpSessionStartHour = 7;      // Session start hour
input int    InpSessionEndHour   = 17;     // Session end hour (exclusive)
input int    InpFlattenHour      = 0;      // Optional EOD exit reminder hour (0 = hold by ST)
input bool   InpSkipRollover     = true;   // Skip 21:00..22:59 server hours

input group "=== Visuals & Alerts ==="
input ENUM_BASE_CORNER InpCorner = CORNER_LEFT_UPPER; // HUD corner
input int    InpOffsetX          = 10;     // Panel X offset
input int    InpOffsetY          = 94;     // Panel Y offset (94 clears One-Click buttons)
input int    InpHistoryBars      = 140;    // Bars of SuperTrend shelves & arrows to draw
input bool   InpDrawChartOverlay = true;   // Draw SuperTrend shelves, arrows & SL line
input bool   InpAlertSignals     = true;   // Popup alert on Tier 1/2 entry or EXIT warning
input bool   InpSoundAlert       = true;   // Play sound on alert
input int    InpHawkesWindow     = 48;     // Hawkes intensity window, M5 bars (48 = 4h)
input double InpHawkesSig        = 2.0;    // "Big" return threshold (seasonal sigmas)
input double InpHawkesStorm      = 12.0;   // Intensity >= this => ШТОРМ regime

string   PREFIX_OBJ = "MRA_";
datetime gLastBar   = 0;
datetime gLastAlert = 0;

// --- Hawkes intensity state (density of >Sig seasonal-sigma M5 returns in window)
double   gTodMed[24];
datetime gTodBar = 0;
double   gPrevClose5 = 0.0;
double   gHawkesI = 0.0;

// Cached closed-bar analysis state
int      gDir          = 0;
double   gSTBand       = 0.0;
double   gATR          = 0.0;
double   gClosedRenyi  = 1.0;
double   gClosedShan   = 1.0;
double   gClosedVar    = 0.0;
int      gClosedTier   = 0;
double   gLiveRenyi    = 1.0;
double   gLiveVar      = 0.0;
int      gLastSigDir   = 0;
int      gLastSigTier  = 0;
datetime gLastSigTime  = 0;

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
   if(InpATRPeriod < 2 || InpPEWindow < 6 || InpAlpha <= 0.0)
      return(INIT_PARAMETERS_INCORRECT);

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
   UpdateHUD();
  }

//+------------------------------------------------------------------+
void OnTimer()
  {
   UpdateHUD();
  }

//+------------------------------------------------------------------+
void UpdateHawkes()
  {
   // seasonality profile + intensity on each closed M5 bar (US500ORB v2.1 core)
   datetime b5 = iTime(_Symbol, PERIOD_M5, 1);
   if(b5 == 0 || b5 == gTodBar) return;
   gTodBar = b5;
   double c5 = iClose(_Symbol, PERIOD_M5, 1);
   if(gPrevClose5 > 0.0)
     {
      double r = MathAbs(c5 - gPrevClose5);
      MqlDateTime t5;
      TimeToStruct(b5, t5);
      int h = t5.hour;
      if(gTodMed[h] <= 0.0) gTodMed[h] = r;
      else                  gTodMed[h] = gTodMed[h] * 0.99 + r * 0.01;
      double sig = MathMax(gTodMed[h], 1e-12);
      gHawkesI = 0.0;
      for(int k = 1; k <= InpHawkesWindow; k++)
        {
         double ck = iClose(_Symbol, PERIOD_M5, k + 1);
         double pk = iClose(_Symbol, PERIOD_M5, k + 2);
         double rk = MathAbs(ck - pk);
         MqlDateTime tk;
         TimeToStruct(iTime(_Symbol, PERIOD_M5, k + 1), tk);
         double sk = gTodMed[tk.hour];
         if(sk > 0.0 && rk / sk >= InpHawkesSig) gHawkesI += 1.0;
        }
     }
   gPrevClose5 = c5;
  }

//+------------------------------------------------------------------+
void CalcRenyiAndShannon(const MqlRates &r[], int endIdx, int win, double &outRenyi, double &outShan)
  {
   int counts[6];
   ArrayInitialize(counts, 0);
   int startIdx = endIdx - win + 1;
   int total    = win - 2;
   if(startIdx < 0 || total <= 0)
     {
      outRenyi = 1.0; outShan = 1.0;
      return;
     }

   for(int k = startIdx; k <= endIdx - 2; k++)
     {
      double a = r[k].close;
      double b = r[k + 1].close;
      double c = r[k + 2].close;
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

   outShan  = hShan / hMax;
   outRenyi = isShan ? outShan : (MathLog(MathMax(1e-12, sumPow)) / (1.0 - InpAlpha)) / hMax;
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
int ClassifyTier(double hRenyi, double hShan, double varR, double highRenyi, double baseShan)
  {
   if(varR < InpMinNormVar) return(0);
   if(hRenyi <= highRenyi)  return(2);
   if(hShan  <= baseShan)   return(1);
   return(0);
  }

//+------------------------------------------------------------------+
bool AllowSessionBar(datetime t)
  {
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
   int need = InpPEWindow + InpATRPeriod + 20;
   int n = CopyRates(_Symbol, _Period, 0, need, r);
   if(n < InpPEWindow + 2) return;

   double atr[];
   ArrayResize(atr, n);
   double trSum = 0.0;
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
        {
         atr[i] = (atr[i - 1] * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;
        }
     }
   double dummyShan = 1.0;
   CalcRenyiAndShannon(r, n - 1, InpPEWindow, gLiveRenyi, dummyShan);
   gLiveVar = CalcNormVarFromATR(r, atr, n - 1, InpPEWindow);
  }

//+------------------------------------------------------------------+
void RecomputeChart()
  {
   double stMult = 3.5, highRenyi = 0.92, baseShan = 0.92;
   GetActiveParams(stMult, highRenyi, baseShan);

   int totalAvail = Bars(_Symbol, _Period);
   int calcBars   = MathMin(totalAvail, MathMax(InpHistoryBars + InpATRPeriod + InpPEWindow + 60, 260));
   if(calcBars < InpATRPeriod + InpPEWindow + 5) return;

   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(_Symbol, _Period, 0, calcBars, r);
   if(n < InpATRPeriod + InpPEWindow + 5) return;

   double atr[], stVal[];
   int    stDir[];
   ArrayResize(atr, n);
   ArrayResize(stVal, n);
   ArrayResize(stDir, n);

   double trSum = 0.0;
   double upper = 0.0, lower = 0.0;
   int    dir   = 1;

   gLastSigDir  = 0;
   gLastSigTier = 0;
   gLastSigTime = 0;

   if(InpDrawChartOverlay)
      ObjectsDeleteAll(0, PREFIX_OBJ + "OV_");

   int drawFrom = MathMax(InpATRPeriod + InpPEWindow, n - InpHistoryBars);
   double closedH05 = 1.0, closedH1 = 1.0, closedVar = 0.0;
   int    closedTier = 0;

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
        {
         atr[i] = (atr[i - 1] * (InpATRPeriod - 1) + tr) / (double)InpATRPeriod;
        }

      double hl   = 0.5 * (r[i].high + r[i].low);
      double rawU = hl + stMult * atr[i];
      double rawL = hl - stMult * atr[i];

      if(i < InpATRPeriod)
        {
         upper = rawU; lower = rawL;
         dir   = (r[i].close >= hl) ? 1 : -1;
         stDir[i] = dir;
         stVal[i] = (dir > 0) ? lower : upper;
         continue;
        }

      double prevU = upper, prevL = lower;
      int    prevD = dir;
      upper = (r[i - 1].close <= prevU) ? MathMin(rawU, prevU) : rawU;
      lower = (r[i - 1].close >= prevL) ? MathMax(rawL, prevL) : rawL;

      if(prevD == 1 && r[i].close < lower)      dir = -1;
      else if(prevD == -1 && r[i].close > upper) dir = 1;

      stDir[i] = dir;
      stVal[i] = (dir > 0) ? lower : upper;

      double hR = 1.0, hS = 1.0, vR = 0.0;
      int    tier = 0;
      if(i >= InpPEWindow - 1)
        {
         CalcRenyiAndShannon(r, i, InpPEWindow, hR, hS);
         vR   = CalcNormVarFromATR(r, atr, i, InpPEWindow);
         tier = ClassifyTier(hR, hS, vR, highRenyi, baseShan);
        }

      if(i == n - 2)
        {
         closedH05  = hR;
         closedH1   = hS;
         closedVar  = vR;
         closedTier = tier;
        }
      if(i == n - 1)
        {
         gLiveRenyi = hR;
         gLiveVar   = vR;
        }

      if(i <= n - 2 && dir != prevD && i >= InpPEWindow && tier >= 1 && AllowSessionBar(r[i].time))
        {
         gLastSigDir  = dir;
         gLastSigTier = tier;
         gLastSigTime = r[i].time;

         if(InpDrawChartOverlay && i >= drawFrom)
           {
            string aName = StringFormat("%sOV_AR_%d", PREFIX_OBJ, (long)r[i].time);
            double pad   = 0.35 * atr[i];
            if(dir > 0)
              {
               ObjectCreate(0, aName, OBJ_ARROW_BUY, 0, r[i].time, r[i].low - pad);
               ObjectSetInteger(0, aName, OBJPROP_COLOR, (tier == 2) ? clrLimeGreen : clrDodgerBlue);
               ObjectSetInteger(0, aName, OBJPROP_WIDTH, (tier == 2) ? 2 : 1);
               ObjectSetInteger(0, aName, OBJPROP_ANCHOR, ANCHOR_TOP);
              }
            else
              {
               ObjectCreate(0, aName, OBJ_ARROW_SELL, 0, r[i].time, r[i].high + pad);
               ObjectSetInteger(0, aName, OBJPROP_COLOR, (tier == 2) ? clrTomato : clrOrange);
               ObjectSetInteger(0, aName, OBJPROP_WIDTH, (tier == 2) ? 2 : 1);
               ObjectSetInteger(0, aName, OBJPROP_ANCHOR, ANCHOR_BOTTOM);
              }
           }
        }
     }

   if(InpDrawChartOverlay)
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
         ObjectSetInteger(0, sName, OBJPROP_SELECTABLE, false);
        }
     }

   int closed = n - 2;
   gDir         = stDir[closed];
   gSTBand      = NormalizeDouble(stVal[closed], _Digits);
   gATR         = atr[closed];
   gClosedRenyi = closedH05;
   gClosedShan  = closedH1;
   gClosedVar   = closedVar;
   gClosedTier  = closedTier;

   if(InpDrawChartOverlay)
     {
      string slLine = PREFIX_OBJ + "OV_SL_LINE";
      if(ObjectFind(0, slLine) < 0)
        {
         ObjectCreate(0, slLine, OBJ_HLINE, 0, 0, gSTBand);
         ObjectSetInteger(0, slLine, OBJPROP_STYLE, STYLE_DOT);
         ObjectSetInteger(0, slLine, OBJPROP_WIDTH, 1);
         ObjectSetInteger(0, slLine, OBJPROP_SELECTABLE, false);
        }
      ObjectSetDouble(0, slLine, OBJPROP_PRICE, gSTBand);
      ObjectSetInteger(0, slLine, OBJPROP_COLOR, (gDir > 0) ? clrLimeGreen : clrTomato);
     }
  }

// Helper block end

//+------------------------------------------------------------------+
void CheckBarAlerts()
  {
   if(!InpAlertSignals) return;
   datetime closedTime = iTime(_Symbol, _Period, 1);
   if(closedTime == 0 || closedTime == gLastAlert) return;

   if(gLastSigTime == closedTime && gLastSigDir != 0)
     {
      gLastAlert = closedTime;
      string side    = (gLastSigDir > 0) ? "BUY" : "SELL";
      double riskPct = (gLastSigTier >= 2) ? (InpBaseRiskPct * InpTier2Mult) : InpBaseRiskPct;
      double lot     = CalcSuggestedLot(MathAbs(SymbolInfoDouble(_Symbol, SYMBOL_BID) - gSTBand), riskPct);
      Alert(StringFormat("[RenyiAdvisor] %s %s: СИГНАЛ %s (TIER %d) | Лот=%.2f (%.2f%%) | SL=%s | H%.2f=%.3f Var=%.2f",
                         _Symbol, EnumToString(_Period), side, gLastSigTier, lot, riskPct,
                         DoubleToString(gSTBand, _Digits), InpAlpha, gClosedRenyi, gClosedVar));
      if(InpSoundAlert) PlaySound("alert.wav");
      return;
     }

   int mDir = 0; double mVol = 0, mPnl = 0, mSL = 0;
   InspectManualPositions(mDir, mVol, mPnl, mSL);
   if(mDir != 0 && mDir != gDir)
     {
      gLastAlert = closedTime;
      Alert(StringFormat("[RenyiAdvisor] %s %s: ВНИМАНИЕ! Разворот SuperTrend против позиции (%s %.2f, P/L=%.2f)",
                         _Symbol, EnumToString(_Period), (mDir > 0 ? "BUY" : "SELL"), mVol, mPnl));
      if(InpSoundAlert) PlaySound("alert2.wav");
     }
  }

//+------------------------------------------------------------------+
double CalcSuggestedLot(double stopDistPrice, double riskPct)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0.0) stepLot = 0.01;

   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double effDist  = MathMax(stopDistPrice, gATR * 1.5);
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
void PutLabel(string suffix, int x, int y, string text, color col, int fontSize = 9, bool bold = false)
  {
   string name = PREFIX_OBJ + "HUD_" + suffix;
   if(ObjectFind(0, name) < 0)
     {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, InpCorner);
      ObjectSetInteger(0, name, OBJPROP_ANCHOR, ANCHOR_LEFT_UPPER);
      ObjectSetString(0, name, OBJPROP_FONT, bold ? "Consolas Bold" : "Consolas");
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
     }
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, fontSize);
   ObjectSetInteger(0, name, OBJPROP_COLOR, col);
   ObjectSetString(0, name, OBJPROP_TEXT, text);
  }

//+------------------------------------------------------------------+
void UpdateHUD()
  {
   double stMult = 3.5, highRenyi = 0.92, baseShan = 0.92;
   GetActiveParams(stMult, highRenyi, baseShan);

   double bid    = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask    = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double spread = ask - bid;
   double pipSz  = (_Digits == 3 || _Digits == 5) ? (_Point * 10.0) : _Point;
   double spPips = spread / pipSz;
   double atrPip = (gATR > 0.0) ? (gATR / pipSz) : 0.0;
   double spRat  = (gATR > 0.0) ? (spread / gATR * 100.0) : 0.0;

   double entryRef = (gDir > 0) ? ask : bid;
   double slDist   = MathAbs(entryRef - gSTBand);
   double slPips   = slDist / pipSz;

   double t1Risk   = InpBaseRiskPct;
   double t2Risk   = InpBaseRiskPct * InpTier2Mult;
   double lotT1    = CalcSuggestedLot(slDist, t1Risk);
   double lotT2    = CalcSuggestedLot(slDist, t2Risk);
   double activeRisk = (gClosedTier >= 2) ? t2Risk : t1Risk;
   double activeLot  = (gClosedTier >= 2) ? lotT2 : lotT1;
   double riskUsd    = AccountInfoDouble(ACCOUNT_BALANCE) * (activeRisk / 100.0);

   datetime srvNow = TimeCurrent();
   MqlDateTime dt;
   TimeToStruct(srvNow, dt);
   bool inSess     = AllowSessionBar(srvNow);
   bool eodWarn    = (InpFlattenHour > 0 && dt.hour >= InpFlattenHour);
   bool spreadWarn = (gATR > 0.0 && InpMaxSpreadATR > 0.0 && spread > gATR * InpMaxSpreadATR);
   bool freshFlip  = (gLastSigTime == iTime(_Symbol, _Period, 1));

   string verdict = "ЖДАТЬ";
   color  vColor  = clrGold;

   if(eodWarn)
     {
      verdict = StringFormat("КОНЕЦ ДНЯ (%02d:00+) — ЗАКРЫТЬ", InpFlattenHour);
      vColor  = clrOrange;
     }
   else if(!inSess)
     {
      verdict = StringFormat("ВНЕ СЕССИИ (%02d-%02d UTC)", InpSessionStartHour, InpSessionEndHour);
      vColor  = clrSilver;
     }
   else if(spreadWarn)
     {
      verdict = "ШИРОКИЙ СПРЕД — НЕ ВХОДИТЬ";
      vColor  = clrTomato;
     }
   else if(freshFlip)
     {
      verdict = StringFormat("СИГНАЛ TIER %d: ВХОД %s!", gLastSigTier, (gDir > 0 ? "BUY" : "SELL"));
      vColor  = (gDir > 0) ? clrLimeGreen : clrTomato;
     }
   else if(gClosedTier == 2)
     {
      verdict = StringFormat("TIER 2 (ВЫСОК. ПОЛЕЗНОСТЬ) | %s", (gDir > 0 ? "BUY" : "SELL"));
      vColor  = clrLimeGreen;
     }
   else if(gClosedTier == 1)
     {
      verdict = StringFormat("TIER 1 (БАЗОВАЯ СТРУКТУРА) | %s", (gDir > 0 ? "BUY" : "SELL"));
      vColor  = clrDodgerBlue;
     }
   else if(gClosedVar < InpMinNormVar && (gClosedRenyi <= highRenyi || gClosedShan <= baseShan))
     {
      verdict = "TIER 0: НИЗКАЯ ДИСПЕРСИЯ — ПРОПУСК";
      vColor  = clrGold;
     }
   else
     {
      verdict = "TIER 0: ХАОС — ПРОПУСК";
      vColor  = clrTomato;
     }

   int mDir = 0; double mVol = 0.0, mPnl = 0.0, mSL = 0.0;
   InspectManualPositions(mDir, mVol, mPnl, mSL);

   int boxW = 465;
   int boxH = (mDir != 0) ? 228 : 188;
   string bgName = PREFIX_OBJ + "HUD_BG";
   if(ObjectFind(0, bgName) < 0)
     {
      ObjectCreate(0, bgName, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, bgName, OBJPROP_CORNER, InpCorner);
      ObjectSetInteger(0, bgName, OBJPROP_BORDER_TYPE, BORDER_FLAT);
      ObjectSetInteger(0, bgName, OBJPROP_BGCOLOR, C'18,22,28');
      ObjectSetInteger(0, bgName, OBJPROP_COLOR, C'65,75,90');
      ObjectSetInteger(0, bgName, OBJPROP_WIDTH, 1);
      ObjectSetInteger(0, bgName, OBJPROP_BACK, false);
      ObjectSetInteger(0, bgName, OBJPROP_SELECTABLE, false);
     }
   ObjectSetInteger(0, bgName, OBJPROP_XDISTANCE, InpOffsetX);
   ObjectSetInteger(0, bgName, OBJPROP_YDISTANCE, InpOffsetY);
   ObjectSetInteger(0, bgName, OBJPROP_XSIZE, boxW);
   ObjectSetInteger(0, bgName, OBJPROP_YSIZE, boxH);

   int tx = InpOffsetX + 12;
   int y0 = InpOffsetY + 10;

   PutLabel("L1", tx, y0,
            StringFormat("RENYI АССИСТЕНТ %s %s | ST(%.1f) a=%.2f",
                         _Symbol, EnumToString(_Period), stMult, InpAlpha),
            clrWhite, 9, true);

   PutLabel("L2", tx, y0 + 20, verdict, vColor, 10, true);

   color hCol = (gClosedTier == 2) ? clrLimeGreen : ((gClosedTier == 1) ? clrDodgerBlue : clrTomato);
   PutLabel("L3", tx, y0 + 44,
            StringFormat("H%.2f: %.3f (<=%.2f) | H1: %.3f (<=%.2f)",
                         InpAlpha, gClosedRenyi, highRenyi, gClosedShan, baseShan),
            hCol, 9, false);

   color vCol = (gClosedVar >= InpMinNormVar) ? clrSilver : clrGold;
   PutLabel("L4", tx, y0 + 64,
            StringFormat("Дисперсия: %.2f [%s %.2f] | Живая H=%.3f",
                         gClosedVar, (gClosedVar >= InpMinNormVar ? "OK >=" : "НИЗК <"), InpMinNormVar, gLiveRenyi),
            vCol, 9, false);

   PutLabel("L5", tx, y0 + 84,
            StringFormat("ATR: %.1f п. | Спред: %.2f п. (%.0f%% ATR)", atrPip, spPips, spRat),
            spreadWarn ? clrTomato : clrSilver, 9, false);

   string hRegime = (gHawkesI >= InpHawkesStorm) ? "ШТОРМ (импульсы выгорают)" : "ШТИЛЬ (расширения живы)";
   color  hRegCol = (gHawkesI >= InpHawkesStorm) ? clrOrangeRed : clrLimeGreen;
   PutLabel("L10", tx, y0 + 104,
            StringFormat("Hawkes I: %.0f (>= %.0f ШТОРМ) | Режим: %s",
                         gHawkesI, InpHawkesStorm, hRegime),
            hRegCol, 9, true);

   if(gClosedTier >= 1 && inSess && !spreadWarn && !eodWarn)
     {
      PutLabel("L6", tx, y0 + 128,
               StringFormat("Лот (%s, T%d): %.2f (риск %.2f%% = $%.0f)",
                            (gDir > 0 ? "BUY" : "SELL"), gClosedTier, activeLot, activeRisk, riskUsd),
               clrAqua, 9, true);
     }
   else
     {
      PutLabel("L6", tx, y0 + 128,
               StringFormat("Вход: ПРОПУСК (Справ: T1=%.2f | T2=%.2f лота)", lotT1, lotT2),
               clrSilver, 9, false);
     }

   PutLabel("L7", tx, y0 + 148,
            StringFormat("Стоп SuperTrend: %s (%.1f п.)",
                         DoubleToString(gSTBand, _Digits), slPips),
            (gDir > 0) ? clrLimeGreen : clrTomato, 9, false);

   if(mDir != 0)
     {
      string posHint = "ДЕРЖАТЬ ПОЗИЦИЮ";
      color  posCol  = clrLimeGreen;
      if(mDir != gDir)
        {
         posHint = "СТОП / SUPERTREND РАЗВЕРНУЛСЯ -> ВЫХОД!";
         posCol  = clrTomato;
        }
      else if((mDir > 0 && (mSL == 0.0 || gSTBand > mSL + 2.0 * _Point)) ||
              (mDir < 0 && (mSL == 0.0 || gSTBand < mSL - 2.0 * _Point)))
        {
         posHint = StringFormat("ПОДТЯНИ SL -> %s", DoubleToString(gSTBand, _Digits));
         posCol  = clrGold;
        }
      PutLabel("L8", tx, y0 + 172,
               StringFormat("Открыто: %s %.2f | P/L: %+.2f USD",
                            (mDir > 0 ? "BUY" : "SELL"), mVol, mPnl),
               (mPnl >= 0.0) ? clrLimeGreen : clrOrange, 9, true);
      PutLabel("L9", tx, y0 + 192, posHint, posCol, 9, true);
     }
   else
     {
      ObjectDelete(0, PREFIX_OBJ + "HUD_L8");
      ObjectDelete(0, PREFIX_OBJ + "HUD_L9");
     }

   ChartRedraw(0);
  }
//+------------------------------------------------------------------+
