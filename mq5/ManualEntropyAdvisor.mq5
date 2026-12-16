//+------------------------------------------------------------------+
//|                                         ManualEntropyAdvisor.mq5 |
//|   Read-Only Intraday Trade Advisor (SuperTrend + Perm. Entropy)  |
//|   Draws shelves, signals, lot/SL sizing & position guidance.     |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property description "Manual trading advisor EA: displays regime, PE, entry signals, lot & SL on chart (never trades)"
#property strict

input group "=== Strategy & Entropy ==="
input bool   InpAutoTFSettings   = true;   // Auto-tune M5 (4.5 / 0.90) vs M15+ (3.5 / 0.92)
input int    InpATRPeriod        = 14;     // ATR period (Wilder)
input double InpSTMult           = 3.50;   // Manual SuperTrend ATR mult (if AutoTF=false)
input int    InpPEWindow         = 25;     // Permutation Entropy window (bars)
input double InpMaxPE            = 0.92;   // Manual Max PE for entries (if AutoTF=false)
input double InpChaosPE          = 0.94;   // PE threshold above which market is CHAOS

input group "=== Risk Calculator (for Manual Lot Sizing) ==="
input double InpRiskPercent      = 1.00;   // Target risk % of balance for suggested lot
input double InpMaxSpreadATR     = 0.30;   // Warn if Spread / ATR exceeds this ratio

input group "=== Session Filter (Server Time / UTC on Exness) ==="
input bool   InpUseSession       = true;   // Active session gate for entry signals
input int    InpSessionStartHour = 7;      // Session start hour
input int    InpSessionEndHour   = 17;     // Session end hour (exclusive)
input int    InpFlattenHour      = 19;     // Intraday EOD reminder hour (0 = off)
input bool   InpSkipRollover     = true;   // Skip 21:00..22:59 server hours

input group "=== Visuals & Alerts ==="
input ENUM_BASE_CORNER InpCorner = CORNER_LEFT_UPPER; // HUD panel corner
input int    InpOffsetX          = 10;     // Panel X offset
input int    InpOffsetY          = 94;     // Panel Y offset (94 clears One-Click Trading)
input int    InpHistoryBars      = 140;    // Bars of SuperTrend shelves & arrows to draw
input bool   InpDrawChartOverlay = true;   // Draw SuperTrend shelves, arrows & SL line
input bool   InpAlertSignals     = true;   // Popup alert on new BUY/SELL or EXIT signal
input bool   InpSoundAlert       = true;   // Play sound on signal

string   PREFIX_OBJ = "MEA_";
datetime gLastBar   = 0;
datetime gLastAlert = 0;

// Cached closed-bar analysis state
int      gDir          = 0;
double   gSTBand       = 0.0;
double   gATR          = 0.0;
double   gClosedPE     = 1.0;
double   gLivePE       = 1.0;
int      gLastSigDir   = 0;
datetime gLastSigTime  = 0;
double   gLastSigPrice = 0.0;

//+------------------------------------------------------------------+
void GetActiveParams(double &stMult, double &maxPE)
  {
   if(InpAutoTFSettings)
     {
      if(_Period <= PERIOD_M5)
        {
         stMult = 4.50;
         maxPE  = 0.90;
         return;
        }
      stMult = 3.50;
      maxPE  = 0.92;
      return;
     }
   stMult = InpSTMult;
   maxPE  = InpMaxPE;
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpATRPeriod < 2 || InpPEWindow < 6)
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
   datetime bt = iTime(_Symbol, _Period, 0);
   if(bt != 0 && bt != gLastBar)
     {
      gLastBar = bt;
      RecomputeChart();
      CheckBarAlerts();
     }
   else
     {
      UpdateLivePE();
     }
   UpdateHUD();
  }

//+------------------------------------------------------------------+
void OnTimer()
  {
   UpdateHUD();
  }

//+------------------------------------------------------------------+
double CalcPE3(const MqlRates &r[], int endIdx, int win)
  {
   int counts[6];
   ArrayInitialize(counts, 0);
   int startIdx = endIdx - win + 1;
   int total    = win - 2;
   if(startIdx < 0 || total <= 0) return(1.0);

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
void UpdateLivePE()
  {
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int need = InpPEWindow + 2;
   int n = CopyRates(_Symbol, _Period, 0, need, r);
   if(n >= InpPEWindow)
      gLivePE = CalcPE3(r, n - 1, InpPEWindow);
  }

//+------------------------------------------------------------------+
void RecomputeChart()
  {
   double stMult = 3.5, maxPE = 0.92;
   GetActiveParams(stMult, maxPE);

   int totalAvail = Bars(_Symbol, _Period);
   int calcBars   = MathMin(totalAvail, MathMax(InpHistoryBars + InpATRPeriod + InpPEWindow + 60, 250));
   if(calcBars < InpATRPeriod + InpPEWindow + 5) return;

   MqlRates r[];
   ArraySetAsSeries(r, false); // chronological: 0 oldest .. n-1 current forming bar
   int n = CopyRates(_Symbol, _Period, 0, calcBars, r);
   if(n < InpATRPeriod + InpPEWindow + 5) return;

   double atr[];
   double pe[];
   double stVal[];
   int    stDir[];
   ArrayResize(atr, n);
   ArrayResize(pe, n);
   ArrayResize(stVal, n);
   ArrayResize(stDir, n);

   double trSum = 0.0;
   double upper = 0.0, lower = 0.0;
   int    dir   = 1;

   gLastSigDir   = 0;
   gLastSigTime  = 0;
   gLastSigPrice = 0.0;

   if(InpDrawChartOverlay)
      ObjectsDeleteAll(0, PREFIX_OBJ + "OV_");

   int drawFrom = MathMax(InpATRPeriod + InpPEWindow, n - InpHistoryBars);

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

      pe[i] = (i >= InpPEWindow - 1) ? CalcPE3(r, i, InpPEWindow) : 1.0;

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

      if(prevD == 1 && r[i].close < lower)
         dir = -1;
      else if(prevD == -1 && r[i].close > upper)
         dir = 1;

      stDir[i] = dir;
      stVal[i] = (dir > 0) ? lower : upper;

      // Only closed bars (i <= n - 2) trigger arrows & historical signal memory
      if(i <= n - 2 && dir != prevD && i >= InpPEWindow && pe[i] <= maxPE && AllowSessionBar(r[i].time))
        {
         gLastSigDir   = dir;
         gLastSigTime  = r[i].time;
         gLastSigPrice = r[i].close;

         if(InpDrawChartOverlay && i >= drawFrom)
           {
            string aName = StringFormat("%sOV_AR_%d", PREFIX_OBJ, (long)r[i].time);
            double pad   = 0.35 * atr[i];
            if(dir > 0)
              {
               ObjectCreate(0, aName, OBJ_ARROW_BUY, 0, r[i].time, r[i].low - pad);
               ObjectSetInteger(0, aName, OBJPROP_COLOR, clrLimeGreen);
               ObjectSetInteger(0, aName, OBJPROP_WIDTH, 2);
               ObjectSetInteger(0, aName, OBJPROP_ANCHOR, ANCHOR_TOP);
              }
            else
              {
               ObjectCreate(0, aName, OBJ_ARROW_SELL, 0, r[i].time, r[i].high + pad);
               ObjectSetInteger(0, aName, OBJPROP_COLOR, clrTomato);
               ObjectSetInteger(0, aName, OBJPROP_WIDTH, 2);
               ObjectSetInteger(0, aName, OBJPROP_ANCHOR, ANCHOR_BOTTOM);
              }
           }
        }
     }

   // Draw clean SuperTrend shelves without vertical jumps across flips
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
   gDir      = stDir[closed];
   gSTBand   = NormalizeDouble(stVal[closed], _Digits);
   gATR      = atr[closed];
   gClosedPE = pe[closed];
   gLivePE   = pe[n - 1];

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

//+------------------------------------------------------------------+
void CheckBarAlerts()
  {
   if(!InpAlertSignals) return;
   datetime closedTime = iTime(_Symbol, _Period, 1);
   if(closedTime == 0 || closedTime == gLastAlert) return;

   if(gLastSigTime == closedTime && gLastSigDir != 0)
     {
      gLastAlert = closedTime;
      string side = (gLastSigDir > 0) ? "BUY" : "SELL";
      double lot  = CalcSuggestedLot(MathAbs(SymbolInfoDouble(_Symbol, SYMBOL_BID) - gSTBand));
      Alert(StringFormat("[Советник] %s %s: СИГНАЛ %s | Лот=%.2f | SL=%s | PE=%.3f",
                         _Symbol, EnumToString(_Period), side, lot,
                         DoubleToString(gSTBand, _Digits), gClosedPE));
      if(InpSoundAlert) PlaySound("alert.wav");
      return;
     }

   // Also alert if trader holds a manual position against current SuperTrend!
   int mDir = 0; double mVol = 0, mPnl = 0, mSL = 0;
   InspectManualPositions(mDir, mVol, mPnl, mSL);
   if(mDir != 0 && mDir != gDir)
     {
      gLastAlert = closedTime;
      Alert(StringFormat("[Советник] %s %s: ВНИМАНИЕ! Разворот тренда против позиции (%s %.2f, P/L=%.2f)",
                         _Symbol, EnumToString(_Period), (mDir > 0 ? "BUY" : "SELL"), mVol, mPnl));
      if(InpSoundAlert) PlaySound("alert2.wav");
     }
  }

//+------------------------------------------------------------------+
double CalcSuggestedLot(double stopDistPrice)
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

   double riskMoney   = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0);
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
      ObjectSetInteger(0, name, OBJPROP_ANCHOR,
                       (InpCorner == CORNER_RIGHT_UPPER || InpCorner == CORNER_RIGHT_LOWER)
                       ? ANCHOR_RIGHT_UPPER : ANCHOR_LEFT_UPPER);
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
   double stMult = 3.5, maxPE = 0.92;
   GetActiveParams(stMult, maxPE);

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
   double lot      = CalcSuggestedLot(slDist);
   double riskUsd  = AccountInfoDouble(ACCOUNT_BALANCE) * (InpRiskPercent / 100.0);

   datetime srvNow = TimeCurrent();
   MqlDateTime dt;
   TimeToStruct(srvNow, dt);
   bool inSess     = AllowSessionBar(srvNow);
   bool eodWarn    = (InpFlattenHour > 0 && dt.hour >= InpFlattenHour);
   bool spreadWarn = (gATR > 0.0 && InpMaxSpreadATR > 0.0 && spread > gATR * InpMaxSpreadATR);
   bool freshFlip  = (gLastSigTime == iTime(_Symbol, _Period, 1));

   // Main action verdict
   string verdict = "ЖДАТЬ";
   color  vColor  = clrGold;

   if(eodWarn)
     {
      verdict = StringFormat("КОНЕЦ ДНЯ (%02d:00+) — ЗАКРЫВАТЬ", InpFlattenHour);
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
      verdict = (gDir > 0) ? "НОВЫЙ СИГНАЛ: ВХОД BUY!" : "НОВЫЙ СИГНАЛ: ВХОД SELL!";
      vColor  = (gDir > 0) ? clrLimeGreen : clrTomato;
     }
   else if(gClosedPE <= maxPE)
     {
      verdict = (gDir > 0) ? "СТРУКТУРА OK | ТРЕНД BUY" : "СТРУКТУРА OK | ТРЕНД SELL";
      vColor  = (gDir > 0) ? clrLimeGreen : clrTomato;
     }
   else if(gClosedPE >= InpChaosPE)
     {
      verdict = "ХАОС (ПИЛА) — НОВЫХ ВХОДОВ НЕТ";
      vColor  = clrTomato;
     }
   else
     {
      verdict = "НЕЙТРАЛЬНО — ЖДЁМ СТРУКТУРУ";
      vColor  = clrGold;
     }

   int mDir = 0; double mVol = 0.0, mPnl = 0.0, mSL = 0.0;
   InspectManualPositions(mDir, mVol, mPnl, mSL);

   // Background box
   int boxW = 435;
   int boxH = (mDir != 0) ? 185 : 145;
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

   int tx = (InpCorner == CORNER_RIGHT_UPPER || InpCorner == CORNER_RIGHT_LOWER)
            ? (InpOffsetX + 12) : (InpOffsetX + 12);
   int y0 = InpOffsetY + 10;

   PutLabel("L1", tx, y0,
            StringFormat("СОВЕТНИК %s %s | ST(%.1f) PE<=%.2f",
                         _Symbol, EnumToString(_Period), stMult, maxPE),
            clrWhite, 9, true);

   PutLabel("L2", tx, y0 + 20, verdict, vColor, 10, true);

   string peTxt = (gClosedPE <= maxPE) ? "СТРУКТУРА" : ((gClosedPE >= InpChaosPE) ? "ХАОС" : "НЕЙТРАЛ");
   color  peCol = (gClosedPE <= maxPE) ? clrLimeGreen : ((gClosedPE >= InpChaosPE) ? clrTomato : clrGold);
   PutLabel("L3", tx, y0 + 44,
            StringFormat("PE(закр): %.3f [%s] | Живая: %.3f", gClosedPE, peTxt, gLivePE),
            peCol, 9, false);

   PutLabel("L4", tx, y0 + 64,
            StringFormat("ATR: %.1f п. | Спред: %.2f п. (%.0f%% ATR)", atrPip, spPips, spRat),
            spreadWarn ? clrTomato : clrSilver, 9, false);

   PutLabel("L5", tx, y0 + 84,
            StringFormat("Расчёт (%s): Лот %.2f (риск %.1f%% = $%.0f)",
                         (gDir > 0 ? "BUY" : "SELL"), lot, InpRiskPercent, riskUsd),
            clrAqua, 9, true);

   PutLabel("L6", tx, y0 + 104,
            StringFormat("Стоп по SuperTrend: %s (%.1f п.)",
                         DoubleToString(gSTBand, _Digits), slPips),
            (gDir > 0) ? clrLimeGreen : clrTomato, 9, false);

   if(mDir != 0)
     {
      string posHint = "ДЕРЖАТЬ ПОЗИЦИЮ";
      color  posCol  = clrLimeGreen;
      if(mDir != gDir)
        {
         posHint = "СТОП/ТРЕНД РАЗВЕРНУЛСЯ -> ВЫХОД!";
         posCol  = clrTomato;
        }
      else if((mDir > 0 && (mSL == 0.0 || gSTBand > mSL + 2.0 * _Point)) ||
              (mDir < 0 && (mSL == 0.0 || gSTBand < mSL - 2.0 * _Point)))
        {
         posHint = StringFormat("ПОДТЯНИ SL -> %s", DoubleToString(gSTBand, _Digits));
         posCol  = clrGold;
        }
      PutLabel("L7", tx, y0 + 128,
               StringFormat("Открыто: %s %.2f | P/L: %+.2f USD",
                            (mDir > 0 ? "BUY" : "SELL"), mVol, mPnl),
               (mPnl >= 0.0) ? clrLimeGreen : clrOrange, 9, true);
      PutLabel("L8", tx, y0 + 148, posHint, posCol, 9, true);
     }
   else
     {
      ObjectDelete(0, PREFIX_OBJ + "HUD_L7");
      ObjectDelete(0, PREFIX_OBJ + "HUD_L8");
     }

   ChartRedraw(0);
  }
//+------------------------------------------------------------------+
