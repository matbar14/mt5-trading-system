//+------------------------------------------------------------------+
//|                                          ManualMultiScanner.mq5  |
//|   Multi-Symbol Read-Only H1 Scanner Dashboard v1.00              |
//|   Uses the exact proven ManualRenyiAdvisor v2.58 H1 core:        |
//|     - Flow-Weighted Renyi H_0.5 / D_0.5 (W25 & W10)              |
//|     - BV14 volatility floor (0.80 * ATR)                         |
//|     - Daily VWAP (FX/Metals) / EMA14 (24/7 Crypto)               |
//|     - Modes: M4 EarlyBox, M5 Pullback, M1 Trend                  |
//|     - Soft closed H4 D_0.5 parent gate                           |
//|     - Live Binance Futures+Spot Whale/Delta (BTC/ETH/SOL/XRP)    |
//|   Never opens trades automatically.                              |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.01"
#property description "Read-only multi-symbol H1 scanner dashboard with live Binance crypto whale/delta"
#property strict

input string InpSymbols          = "EURUSD,GBPUSD,USDJPY,XAUUSD,XAGUSD,BTCUSD,ETHUSD,SOLUSD,XRPUSD"; // Список символов через запятую
input double InpRiskPercent      = 1.0;     // Расчётный риск на сделку, %
input double InpCalmFlowThr      = 0.28;    // Порог скрытого потока M4 EarlyBox
input double InpPullTouchATR     = 0.25;    // Допуск касания VWAP/EMA14 (M5)
input double InpMinBinanceWhale  = 1.20;    // Порог Whale Size Binance (зелёная галочка)
input bool   InpUseHTFGate       = true;    // Мягкий фильтр по закрытому H4 (D_0.5)
input bool   InpAlerts           = true;    // Алерт при новом H1-сигнале
input bool   InpSound            = true;    // Звук алерта
input int    InpOffsetX          = 12;      // Отступ таблицы X
input int    InpOffsetY          = 36;      // Отступ таблицы Y
input int    InpRefreshSec       = 10;      // Обновление панели (сек)

string PREFIX = "MMS_";
string FONT_UI = "Segoe UI";
string FONT_B  = "Segoe UI Semibold";

struct BnRow
  {
   string   key;
   double   whaleH1;
   double   d12H1;
   double   spot6H1;
   int      heat;
   double   whaleLv;
   double   dLive;
   datetime updated;
  };

struct SymRow
  {
   string   sym;
   bool     ok;
   bool     isCrypto;
   int      sigDir;      // +1 BUY, -1 SELL, 0 WAIT
   int      sigMode;     // 4=EarlyBox, 5=Pullback, 1=Trend, 0=none
   double   h05;
   double   d05;
   double   h4d05;
   double   sl;
   double   lot;
   double   calmFlow;
   double   spreadPct;
   datetime barTime;
   datetime lastAlertTm;
   bool     bnOK;
   double   bnWhaleH1;
   double   bnD12;
   double   bnWhaleLv;
   double   bnDLive;
   int      bnHeat;
  };

BnRow    gBn[];
SymRow   gRows[];
datetime gLastScan = 0;

//+------------------------------------------------------------------+
int TripletPattern(double c0, double c1, double c2)
  {
   if(c0 <= c1 && c1 <= c2) return(0);
   if(c0 <= c2 && c2 <  c1) return(1);
   if(c1 <  c0 && c0 <= c2) return(2);
   if(c2 <= c0 && c0 <  c1) return(3);
   if(c1 <  c2 && c2 <  c0) return(4);
   return(5);
  }

void CalcFlowRenyi(const int &pat[], const double &wFlow[], int endIdx, int win,
                   double &h05, double &d05)
  {
   double w[6]; ArrayInitialize(w, 0.0);
   double sumW = 0.0;
   for(int k = endIdx - win + 1; k <= endIdx; k++)
     {
      if(k < 0) continue;
      int p = pat[k];
      if(p >= 0 && p < 6) { double wk = wFlow[k]; w[p] += wk; sumW += wk; }
     }
   double denom = sumW + 3.0;
   double pVec[6], sHalf = 0.0;
   for(int j = 0; j < 6; j++) { pVec[j] = (w[j] + 0.5) / denom; sHalf += MathSqrt(pVec[j]); }
   h05 = (2.0 * MathLog(MathMax(sHalf, 1e-12))) / MathLog(6.0);
   h05 = MathMax(0.0, MathMin(1.0, h05));
   double pBull = pVec[0] + pVec[2] + pVec[3];
   double pBear = pVec[5] + pVec[4] + pVec[1];
   d05 = (MathSqrt(MathMax(pBull, 0.0)) - MathSqrt(MathMax(pBear, 0.0)));
  }

bool IsCryptoSym(string sym)
  {
   string u = sym; StringToUpper(u);
   return(StringFind(u, "BTC") >= 0 || StringFind(u, "ETH") >= 0 ||
          StringFind(u, "SOL") >= 0 || StringFind(u, "XRP") >= 0 ||
          StringFind(u, "LTC") >= 0 || StringFind(u, "BNB") >= 0);
  }

string BnShortKey(string sym)
  {
   string u = sym; StringToUpper(u);
   if(StringFind(u, "BTC") >= 0) return("BTC");
   if(StringFind(u, "ETH") >= 0) return("ETH");
   if(StringFind(u, "SOL") >= 0) return("SOL");
   if(StringFind(u, "XRP") >= 0) return("XRP");
   return("");
  }

void LoadBinanceCSV()
  {
   ArrayResize(gBn, 0);
   int fh = FileOpen("binance_multi_flow.csv", FILE_READ | FILE_TXT | FILE_ANSI | FILE_SHARE_READ);
   if(fh == INVALID_HANDLE) return;
   bool first = true;
   while(!FileIsEnding(fh))
     {
      string ln = FileReadString(fh);
      if(first) { first = false; continue; }
      string parts[];
      if(StringSplit(ln, ',', parts) < 8) continue;
      int sz = ArraySize(gBn);
      ArrayResize(gBn, sz + 1);
      gBn[sz].key     = parts[0];
      gBn[sz].whaleH1 = StringToDouble(parts[1]);
      gBn[sz].d12H1   = StringToDouble(parts[2]);
      gBn[sz].spot6H1 = StringToDouble(parts[3]);
      gBn[sz].heat    = (int)StringToInteger(parts[4]);
      gBn[sz].whaleLv = StringToDouble(parts[5]);
      gBn[sz].dLive   = StringToDouble(parts[6]);
      gBn[sz].updated = (datetime)StringToInteger(parts[7]);
     }
   FileClose(fh);
  }

bool LookupBn(string sym, BnRow &out)
  {
   string k = BnShortKey(sym);
   if(k == "") return(false);
   datetime now = TimeGMT();
   for(int i = 0; i < ArraySize(gBn); i++)
     {
      if(gBn[i].key == k && MathAbs((long)(now - gBn[i].updated)) <= 300)
        { out = gBn[i]; return(true); }
     }
   return(false);
  }

double CalcH4D05(string sym, double pt)
  {
   MqlRates r4[];
   ArraySetAsSeries(r4, false);
   int n4 = CopyRates(sym, PERIOD_H4, 1, 140, r4);
   if(n4 < 32) return(0.0);
   double trS = 0.0, eVol = MathMax((double)r4[0].tick_volume, 1.0), aV = 2.0 / 51.0;
   double atr4[], w4[]; int pat4[];
   ArrayResize(atr4, n4); ArrayResize(w4, n4); ArrayResize(pat4, n4);
   for(int i = 0; i < n4; i++)
     {
      double pc = (i > 0) ? r4[i - 1].close : r4[i].open;
      double tr = MathMax(r4[i].high - r4[i].low, MathMax(MathAbs(r4[i].high - pc), MathAbs(r4[i].low - pc)));
      if(i < 14) { trS += tr; atr4[i] = trS / (double)(i + 1); }
      else         atr4[i] = (atr4[i - 1] * 13.0 + tr) / 14.0;
      double tv = MathMax((double)r4[i].tick_volume, 1.0);
      eVol = (i == 0) ? tv : (eVol * (1.0 - aV) + tv * aV);
      double vr = MathMax(0.2, MathMin(5.0, tv / MathMax(eVol, 1e-9)));
      if(i >= 2)
        {
         pat4[i] = TripletPattern(r4[i - 2].close, r4[i - 1].close, r4[i].close);
         w4[i]   = ((MathAbs(r4[i].close - r4[i - 1].close) + MathAbs(r4[i - 1].close - r4[i - 2].close))
                    / MathMax(atr4[i], pt)) * vr + 1e-6;
        }
      else { pat4[i] = -1; w4[i] = 1e-6; }
     }
   double h, d;
   CalcFlowRenyi(pat4, w4, n4 - 1, 25, h, d);
   return(d);
  }

double CalcLotForRisk(string sym, double slDist)
  {
   double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskUsd = bal * (InpRiskPercent / 100.0);
   double tv = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_VALUE);
   double ts = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_SIZE);
   double vmin = SymbolInfoDouble(sym, SYMBOL_VOLUME_MIN);
   double vmax = SymbolInfoDouble(sym, SYMBOL_VOLUME_MAX);
   double vstep = SymbolInfoDouble(sym, SYMBOL_VOLUME_STEP);
   if(slDist <= 0.0 || tv <= 0.0 || ts <= 0.0 || vstep <= 0.0) return(0.0);
   double lossPerLot = (slDist / ts) * tv;
   if(lossPerLot <= 0.0) return(0.0);
   double raw = riskUsd / lossPerLot;
   double lot = MathFloor(raw / vstep) * vstep;
   return(MathMax(vmin, MathMin(vmax, lot)));
  }

void ScanSymbol(SymRow &sr)
  {
   sr.ok = false; sr.sigDir = 0; sr.sigMode = 0; sr.sl = 0.0; sr.lot = 0.0;
   if(!SymbolSelect(sr.sym, true)) return;
   double pt = SymbolInfoDouble(sr.sym, SYMBOL_POINT);
   int digits = (int)SymbolInfoInteger(sr.sym, SYMBOL_DIGITS);
   if(pt <= 0.0) return;

   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(sr.sym, PERIOD_H1, 1, 220, r); // STRICTLY closed H1 bars!
   if(n < 80) return;

   double atr[], bv[], wFlow[]; int pat[];
   ArrayResize(atr, n); ArrayResize(bv, n); ArrayResize(wFlow, n); ArrayResize(pat, n);
   double bpArr[]; ArrayResize(bpArr, n); ArrayInitialize(bpArr, 0.0);
   double trS = 0.0, bpSum = 0.0, eVol = MathMax((double)r[0].tick_volume, 1.0), e14 = r[0].close;
   double aV = 2.0 / 51.0, a14 = 2.0 / 15.0;
   int curDay = -1; double dayTV = 0.0, dayV = 0.0, curVWAP = r[0].close;

   for(int i = 0; i < n; i++)
     {
      double pc = (i > 0) ? r[i - 1].close : r[i].open;
      double tr = MathMax(r[i].high - r[i].low, MathMax(MathAbs(r[i].high - pc), MathAbs(r[i].low - pc)));
      if(i < 14) { trS += tr; atr[i] = trS / (double)(i + 1); }
      else         atr[i] = (atr[i - 1] * 13.0 + tr) / 14.0;
      if(i >= 2) bpArr[i] = 1.57079632679 * MathAbs(r[i].close - r[i - 1].close) * MathAbs(r[i - 1].close - r[i - 2].close);
      bpSum += bpArr[i];
      if(i >= 14) bpSum -= bpArr[i - 14];
      double bvRaw = MathSqrt(MathMax(bpSum / MathMin((double)(i + 1), 14.0), 1e-18)) * 1.25;
      bv[i] = (i >= 14 && bvRaw > pt) ? MathMax(bvRaw, 0.80 * atr[i]) : atr[i];

      double tv = MathMax((double)r[i].tick_volume, 1.0);
      eVol = (i == 0) ? tv : (eVol * (1.0 - aV) + tv * aV);
      e14  = (i == 0) ? r[i].close : (e14 * (1.0 - a14) + r[i].close * a14);
      MqlDateTime dtv; TimeToStruct(r[i].time, dtv);
      if(dtv.day_of_year != curDay) { curDay = dtv.day_of_year; dayTV = 0.0; dayV = 0.0; }
      dayTV += ((r[i].high + r[i].low + r[i].close) / 3.0) * tv; dayV += tv;
      curVWAP = (dayV > 0.0) ? (dayTV / dayV) : r[i].close;

      double vr = MathMax(0.2, MathMin(5.0, tv / MathMax(eVol, 1e-9)));
      if(i >= 2)
        {
         pat[i] = TripletPattern(r[i - 2].close, r[i - 1].close, r[i].close);
         wFlow[i] = ((MathAbs(r[i].close - r[i - 1].close) + MathAbs(r[i - 1].close - r[i - 2].close))
                     / MathMax(atr[i], pt)) * vr + 1e-6;
        }
      else { pat[i] = -1; wFlow[i] = 1e-6; }
     }

   int idx = n - 1;
   double h25, d25, h10, d10;
   CalcFlowRenyi(pat, wFlow, idx, 25, h25, d25);
   CalcFlowRenyi(pat, wFlow, idx, 10, h10, d10);

   // 10-bar box & calm flow
   double pHi = r[idx - 10].high, pLo = r[idx - 10].low;
   for(int k = idx - 9; k < idx; k++)
     { if(r[k].high > pHi) pHi = r[k].high; if(r[k].low < pLo) pLo = r[k].low; }
   bool inBox = (r[idx].close <= pHi && r[idx].close >= pLo);
   double sVC = 0.0, sV = 0.0;
   for(int k = idx - 9; k <= idx; k++)
     {
      double vvk = MathMax((double)r[k].tick_volume, 1.0);
      double rngk = MathMax(r[k].high - r[k].low, pt);
      double clvk = ((r[k].close - r[k].low) - (r[k].high - r[k].close)) / rngk;
      sVC += vvk * clvk; sV += vvk;
     }
   double calmFlow = 0.55 * (sV > 0.0 ? sVC / sV : 0.0) + 0.45 * d10;
   double clv = ((r[idx].close - r[idx].low) - (r[idx].high - r[idx].close)) / MathMax(r[idx].high - r[idx].low, pt);
   double pullLvl = sr.isCrypto ? e14 : curVWAP;

   double h4d = CalcH4D05(sr.sym, pt);
   bool allowUp = (!InpUseHTFGate || h4d > -0.06);
   bool allowDn = (!InpUseHTFGate || h4d <  0.06);
   bool upExh = (h25 <= 0.92 && d25 >=  0.12);
   bool dnExh = (h25 <= 0.92 && d25 <= -0.12);

   // Check M5 Pullback, M4 EarlyBox, M1 Trend
   if(h25 <= 0.93 && d25 >= 0.12 && r[idx].low <= pullLvl + InpPullTouchATR * atr[idx] && r[idx].close > pullLvl && clv >= 0.20 && allowUp)
     { sr.sigDir = 1; sr.sigMode = 5; }
   else if(h25 <= 0.93 && d25 <= -0.12 && r[idx].high >= pullLvl - InpPullTouchATR * atr[idx] && r[idx].close < pullLvl && clv <= -0.20 && allowDn)
     { sr.sigDir = -1; sr.sigMode = 5; }
   else if(inBox && calmFlow >= InpCalmFlowThr && !upExh && allowUp)
     { sr.sigDir = 1; sr.sigMode = 4; }
   else if(inBox && calmFlow <= -InpCalmFlowThr && !dnExh && allowDn)
     { sr.sigDir = -1; sr.sigMode = 4; }
   else if(h25 <= 0.92 && MathAbs(d25) >= 0.14)
     { sr.sigDir = (d25 > 0.0) ? 1 : -1; sr.sigMode = 1; }

   double sp = (double)SymbolInfoInteger(sr.sym, SYMBOL_SPREAD) * pt;
   sr.h05       = h25;
   sr.d05       = d25;
   sr.h4d05     = h4d;
   sr.calmFlow  = calmFlow;
   sr.barTime   = r[idx].time;
   sr.spreadPct = (atr[idx] > pt) ? (sp / atr[idx] * 100.0) : 0.0;
   if(sr.sigDir != 0)
     {
      double slDist = 2.0 * bv[idx];
      sr.sl  = NormalizeDouble((sr.sigDir > 0) ? (r[idx].close + sp - slDist) : (r[idx].close + slDist), digits);
      sr.lot = CalcLotForRisk(sr.sym, slDist);
     }

   BnRow br;
   sr.bnOK = LookupBn(sr.sym, br);
   if(sr.bnOK)
     { sr.bnWhaleH1 = br.whaleH1; sr.bnD12 = br.d12H1; sr.bnWhaleLv = br.whaleLv; sr.bnDLive = br.dLive; sr.bnHeat = br.heat; }
   sr.ok = true;

   // Alert on fresh signal
   if(InpAlerts && sr.sigDir != 0 && sr.lastAlertTm != sr.barTime && gLastScan > 0)
     {
      sr.lastAlertTm = sr.barTime;
      string mNm = (sr.sigMode == 5) ? "M5 Откат" : ((sr.sigMode == 4) ? "M4 Box" : "M1 Тренд");
      string wS  = sr.bnOK ? StringFormat(" | Кит ×%.2f", sr.bnWhaleH1) : "";
      Alert(StringFormat("[MultiScanner H1] %s %s (%s)%s | SL=%s | Лот=%.2f",
                         sr.sym, (sr.sigDir > 0 ? "BUY" : "SELL"), mNm, wS, DoubleToString(sr.sl, digits), sr.lot));
      if(InpSound) PlaySound("alert.wav");
     }
  }

void PutRect(string id, int x, int y, int w, int h, color bg, color brd)
  {
   string n = PREFIX + id;
   if(ObjectFind(0, n) < 0)
     { ObjectCreate(0, n, OBJ_RECTANGLE_LABEL, 0, 0, 0); ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false); }
   ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, n, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, n, OBJPROP_YSIZE, h);
   ObjectSetInteger(0, n, OBJPROP_BGCOLOR, bg);
   ObjectSetInteger(0, n, OBJPROP_COLOR, brd);
   ObjectSetInteger(0, n, OBJPROP_BORDER_TYPE, BORDER_FLAT);
   ObjectSetInteger(0, n, OBJPROP_WIDTH, 1);
  }

void PutLbl(string id, int x, int y, string txt, color col, int fsz, string fn)
  {
   string n = PREFIX + id;
   if(ObjectFind(0, n) < 0)
     { ObjectCreate(0, n, OBJ_LABEL, 0, 0, 0); ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false); }
   ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_ANCHOR, ANCHOR_LEFT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, y);
   ObjectSetString(0, n, OBJPROP_FONT, fn);
   ObjectSetInteger(0, n, OBJPROP_FONTSIZE, fsz);
   ObjectSetInteger(0, n, OBJPROP_COLOR, col);
   ObjectSetString(0, n, OBJPROP_TEXT, txt);
  }

void PutBtn(string id, int x, int y, int w, int h, string txt, color bg, color fg)
  {
   string n = PREFIX + id;
   if(ObjectFind(0, n) < 0)
     { ObjectCreate(0, n, OBJ_BUTTON, 0, 0, 0); ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false); }
   ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, n, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, n, OBJPROP_YSIZE, h);
   ObjectSetInteger(0, n, OBJPROP_BGCOLOR, bg);
   ObjectSetInteger(0, n, OBJPROP_COLOR, fg);
   ObjectSetInteger(0, n, OBJPROP_BORDER_COLOR, C'51,65,85');
   ObjectSetString(0, n, OBJPROP_FONT, FONT_B);
   ObjectSetInteger(0, n, OBJPROP_FONTSIZE, 9);
   ObjectSetString(0, n, OBJPROP_TEXT, txt);
   ObjectSetInteger(0, n, OBJPROP_STATE, false);
  }

void Render()
  {
   int nRows = ArraySize(gRows);
   int W = 790, rowH = 26, hdrH = 56;
   int H = hdrH + nRows * rowH + 14;
   int x0 = InpOffsetX, y0 = InpOffsetY;

   PutRect("BG", x0, y0, W, H, C'13,18,28', C'45,58,78');
   PutRect("HDR", x0, y0, W, 32, C'20,28,42', C'45,58,78');
   PutLbl("TITLE", x0 + 14, y0 + 7,
          StringFormat("СКАНЕР H1 · %d симв. · Риск %.1f%% · Клик → график H1",
                       nRows, InpRiskPercent),
          C'226,232,240', 10, FONT_B);
   PutLbl("CLK", x0 + W - 92, y0 + 9, TimeToString(TimeLocal(), TIME_SECONDS), C'94,234,212', 9, FONT_UI);

   int yc = y0 + 38;
   PutLbl("C0", x0 + 14,  yc, "СИМВОЛ",  C'148,163,184', 8, FONT_B);
   PutLbl("C1", x0 + 106, yc, "СИГНАЛ",  C'148,163,184', 8, FONT_B);
   PutLbl("C2", x0 + 236, yc, "H0.5",    C'148,163,184', 8, FONT_B);
   PutLbl("C3", x0 + 286, yc, "D0.5",    C'148,163,184', 8, FONT_B);
   PutLbl("C4", x0 + 344, yc, "H4",      C'148,163,184', 8, FONT_B);
   PutLbl("C5", x0 + 404, yc, "BINANCE КИТ / Δ12 / ЛАЙВ", C'148,163,184', 8, FONT_B);
   PutLbl("C6", x0 + 622, yc, "СТОП / ЛОТ", C'148,163,184', 8, FONT_B);

   for(int i = 0; i < nRows; i++)
     {
      int y = y0 + hdrH + i * rowH;
      color rbg = (i % 2 == 0) ? C'17,24,39' : C'13,18,28';
      if(gRows[i].sigDir > 0) rbg = C'14,34,28';
      else if(gRows[i].sigDir < 0) rbg = C'38,18,24';
      PutRect("R_" + IntegerToString(i), x0 + 4, y, W - 8, rowH - 2, rbg, C'30,41,59');

      PutBtn("BTN_" + gRows[i].sym, x0 + 10, y + 2, 86, rowH - 6, gRows[i].sym, C'30,41,59', C'226,232,240');

      if(!gRows[i].ok)
        {
         PutLbl("S_" + IntegerToString(i), x0 + 106, y + 5, "нет данных", C'100,116,139', 9, FONT_UI);
         continue;
        }

      string sigT = "ЖДЁМ";
      color  sigC = C'100,116,139';
      if(gRows[i].sigDir != 0)
        {
         string mNm = (gRows[i].sigMode == 5) ? "M5 Откат" : ((gRows[i].sigMode == 4) ? "M4 Box" : "M1 Тренд");
         sigT = StringFormat("%s %s", (gRows[i].sigDir > 0 ? "BUY " : "SELL"), mNm);
         sigC = (gRows[i].sigDir > 0) ? C'74,222,128' : C'251,113,133';
        }
      PutLbl("S_" + IntegerToString(i), x0 + 106, y + 5, sigT, sigC, 9, FONT_B);
      PutLbl("H_" + IntegerToString(i), x0 + 236, y + 5, DoubleToString(gRows[i].h05, 2), (gRows[i].h05 <= 0.92 ? C'94,234,212' : C'148,163,184'), 9, FONT_UI);
      PutLbl("D_" + IntegerToString(i), x0 + 286, y + 5, StringFormat("%+.2f", gRows[i].d05), (gRows[i].d05 >= 0.12 ? C'74,222,128' : (gRows[i].d05 <= -0.12 ? C'251,113,133' : C'148,163,184')), 9, FONT_UI);
      PutLbl("F_" + IntegerToString(i), x0 + 344, y + 5, StringFormat("%+.2f", gRows[i].h4d05), (gRows[i].h4d05 >= 0.06 ? C'74,222,128' : (gRows[i].h4d05 <= -0.06 ? C'251,113,133' : C'148,163,184')), 9, FONT_UI);

      if(gRows[i].bnOK)
        {
         bool wOk = (gRows[i].bnWhaleH1 >= InpMinBinanceWhale || gRows[i].bnWhaleLv >= InpMinBinanceWhale);
         string bt = StringFormat("×%.2f%s Δ%+.2f | lv ×%.2f %+.2f%s",
                                  gRows[i].bnWhaleH1, (gRows[i].bnWhaleH1 >= InpMinBinanceWhale ? "+" : ""),
                                  gRows[i].bnD12, gRows[i].bnWhaleLv, gRows[i].bnDLive,
                                  (gRows[i].bnHeat > 0 ? " HOT" : ""));
         PutLbl("B_" + IntegerToString(i), x0 + 404, y + 5, bt, (wOk ? C'74,222,128' : C'250,204,21'), 9, FONT_UI);
        }
      else if(gRows[i].isCrypto)
         PutLbl("B_" + IntegerToString(i), x0 + 404, y + 5, "мост Binance не активен", C'148,163,184', 8, FONT_UI);
      else
         PutLbl("B_" + IntegerToString(i), x0 + 404, y + 5, StringFormat("FX/VWAP · спред %.0f%%", gRows[i].spreadPct), C'148,163,184', 8, FONT_UI);

      if(gRows[i].sigDir != 0)
        {
         int dg = (int)SymbolInfoInteger(gRows[i].sym, SYMBOL_DIGITS);
         PutLbl("L_" + IntegerToString(i), x0 + 622, y + 5,
                StringFormat("%s (%.2f)", DoubleToString(gRows[i].sl, dg), gRows[i].lot),
                C'226,232,240', 9, FONT_B);
        }
      else
         PutLbl("L_" + IntegerToString(i), x0 + 622, y + 5, "—", C'71,85,105', 9, FONT_UI);
     }
   ChartRedraw(0);
  }

void RunScan()
  {
   LoadBinanceCSV();
   for(int i = 0; i < ArraySize(gRows); i++)
      ScanSymbol(gRows[i]);
   gLastScan = TimeLocal();
   Render();
  }

int OnInit()
  {
   string parts[];
   int cnt = StringSplit(InpSymbols, ',', parts);
   ArrayResize(gRows, 0);
   for(int i = 0; i < cnt; i++)
     {
      string s = parts[i]; StringTrimLeft(s); StringTrimRight(s);
      if(s == "") continue;
      int sz = ArraySize(gRows);
      ArrayResize(gRows, sz + 1);
      gRows[sz].sym = s;
      gRows[sz].ok = false;
      gRows[sz].isCrypto = IsCryptoSym(s);
      gRows[sz].sigDir = 0; gRows[sz].sigMode = 0;
      gRows[sz].lastAlertTm = 0; gRows[sz].bnOK = false;
     }
   ObjectsDeleteAll(0, PREFIX);
   RunScan();
   EventSetTimer(MathMax(3, InpRefreshSec));
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   ObjectsDeleteAll(0, PREFIX);
  }

void OnTimer() { RunScan(); }
void OnTick()  {}

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
  {
   if(id == CHARTEVENT_OBJECT_CLICK && StringFind(sparam, PREFIX + "BTN_") == 0)
     {
      string sym = StringSubstr(sparam, StringLen(PREFIX + "BTN_"));
      ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      if(SymbolSelect(sym, true))
         ChartOpen(sym, PERIOD_H1);
     }
  }
//+------------------------------------------------------------------+
