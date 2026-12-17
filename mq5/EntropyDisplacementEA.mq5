//+------------------------------------------------------------------+
//|                                     EntropyDisplacementEA.mq5    |
//|                                                                  |
//|  Predictive core: conditional drift of the forward return given  |
//|  the joint state of displacement and Renyi permutation entropy   |
//|                                                                  |
//|      q_t = (close_t - close_{t-k}) / ATR_t        (signed)       |
//|      H_t = Renyi entropy of ordinal patterns (window w, alpha)   |
//|      s_t = (bucket(q_t), bucket(H_t))                            |
//|      mu_s = E[ (close_{t+h} - close_t)/ATR_t | s_t ]             |
//|                                                                  |
//|  Each cell keeps exponentially weighted sums, so mu_s and its    |
//|  t-statistic are estimated causally from data available at t.    |
//|                                                                  |
//|  A trade is allowed only if three conditions hold together:      |
//|      1. |t_s| >= InpTMin       (the drift is not noise)          |
//|      2. |mu_s| >= InpCostMult * spread/ATR  (drift beats cost)   |
//|      3. the state was measured on enough effective samples       |
//|  This is the whole point of the exercise: the entropy state must |
//|  pay for the spread before a position exists.                    |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

input ENUM_TIMEFRAMES InpTF             = PERIOD_M15;
input int             InpWindow         = 25;    // entropy window
input double          InpAlpha          = 0.50;  // Renyi order
input int             InpK              = 4;     // displacement lookback (bars)
input int             InpH              = 6;     // forward horizon (bars)
input double          InpDispCut        = 1.0;   // |q| bucket edge
input double          InpDispCut2       = 2.0;   // |q| bucket edge 2
input int             InpHDiv           = 3;     // entropy buckets
input double          InpDecay          = 0.998; // forgetting per sample
input int             InpMinSamples     = 60;

input double          InpTMin           = 2.00;
input double          InpCostMult       = 2.00;  // drift must exceed k spreads
input double          InpMinMu          = 0.05;  // floor on |mu| in ATR

input double          InpBaseRiskPct    = 1.00;
input double          InpMuRef          = 0.30;
input double          InpMaxRiskMult    = 2.00;
input double          InpSL_ATR         = 1.50;
input double          InpTP_ATR         = 3.00;

input bool            InpUseSession     = true;
input int             InpSessionStart   = 7;
input int             InpSessionEnd     = 17;
input double          InpMaxDailyLossPct= 3.0;
input int             InpMaxTradesDay   = 0;

input bool            InpDebug          = false;
input long            InpMagic          = 20261222;
input int             InpSlippage       = 15;

#define ND 5
#define NH 3
#define CELLS (ND * NH)

CTrade   trade;
int      hATR = INVALID_HANDLE;

double   gSum[CELLS];
double   gSq[CELLS];
double   gN[CELLS];
bool     gInit = false;
int      gCopied = 0;

datetime lastBar = 0;
datetime dayStamp = 0;
double   dayStartEq = 0.0;
bool     dayBlocked = false;
int      tradesToday = 0;

//+------------------------------------------------------------------+
int PatternAt(const double &c[], int i)
  {
   double a = c[i + 2], b = c[i + 1], d = c[i];
   if(a <= b)
     {
      if(b <= d)      return(0);
      if(a <= d)      return(1);
      return(4);
     }
   if(a <= d)         return(2);
   if(b <= d)         return(3);
   return(5);
  }

//+------------------------------------------------------------------+
double RenyiAt(const double &c[], int i, double &outH)
  {
   int counts[6];
   ArrayInitialize(counts, 0);
   for(int k = i; k <= i + InpWindow - 1; k++)
      counts[PatternAt(c, k)]++;

   double total = InpWindow - 2.0, powSum = 0.0, hShan = 0.0;
   for(int p = 0; p < 6; p++)
     {
      if(counts[p] <= 0) continue;
      double pr = counts[p] / total;
      powSum += MathPow(pr, InpAlpha);
      hShan  -= pr * MathLog(pr);
     }
   outH = (MathAbs(InpAlpha - 1.0) < 1e-9)
          ? hShan / MathLog(6.0)
          : MathLog(MathMax(1e-12, powSum)) / (1.0 - InpAlpha) / MathLog(6.0);
   return(outH);
  }

//+------------------------------------------------------------------+
int DispBucket(double q)
  {
   if(q <= -InpDispCut2) return(0);
   if(q <= -InpDispCut)  return(1);
   if(q <   InpDispCut)  return(2);
   if(q <   InpDispCut2) return(3);
   return(4);
  }

//+------------------------------------------------------------------+
int HBucketFromThresholds(double h, double lo, double hi)
  {
   if(h <= lo) return(0);
   if(h <= hi) return(1);
   return(2);
  }

//+------------------------------------------------------------------+
bool InSession()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   if(t.day_of_week == SATURDAY || t.day_of_week == SUNDAY) return(false);
   if(!InpUseSession) return(true);
   if(InpSessionStart <= InpSessionEnd)
      return(t.hour >= InpSessionStart && t.hour < InpSessionEnd);
   return(t.hour >= InpSessionStart || t.hour < InpSessionEnd);
  }

//+------------------------------------------------------------------+
void RefreshDay()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   t.hour = 0; t.min = 0; t.sec = 0;
   datetime today = StructToTime(t);
   if(today != dayStamp)
     {
      dayStamp = today;
      dayStartEq = AccountInfoDouble(ACCOUNT_EQUITY);
      dayBlocked = false;
      tradesToday = 0;
     }
   if(dayStartEq > 0.0 && InpMaxDailyLossPct > 0.0)
     {
      double dd = (dayStartEq - AccountInfoDouble(ACCOUNT_EQUITY)) / dayStartEq * 100.0;
      if(dd >= InpMaxDailyLossPct) dayBlocked = true;
     }
  }

//+------------------------------------------------------------------+
bool HasPosition(ulong &ticket)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      ticket = tk;
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
double NormalizeLot(double lot)
  {
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0.0) step = 0.01;
   lot = MathFloor(lot / step) * step;
   return(MathMax(minLot, MathMin(maxLot, NormalizeDouble(lot, 2))));
  }

//+------------------------------------------------------------------+
double CalcLot(double slDist, double mu)
  {
   double mult = MathMin(InpMaxRiskMult, MathMax(0.25, MathAbs(mu) / MathMax(1e-6, InpMuRef)));
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tickSize <= 0.0 || tickVal <= 0.0 || slDist <= 0.0) return(0.0);
   double perLot = (slDist / tickSize) * tickVal;
   if(perLot <= 0.0) return(0.0);
   return(NormalizeLot(AccountInfoDouble(ACCOUNT_BALANCE) * InpBaseRiskPct * mult / 100.0 / perLot));
  }

//+------------------------------------------------------------------+
//| State of bar idx measured on closed data only                     |
//+------------------------------------------------------------------+
int StateAt(const double &cl[], const double &at[], int idx, double lo, double hi,
            double &outQ, double &outH)
  {
   double base = at[idx];
   if(base <= 0.0 || idx + InpWindow + InpK + 2 >= gCopied) return(-1);
   outQ = (cl[idx] - cl[idx + InpK]) / base;
   RenyiAt(cl, idx, outH);
   return(DispBucket(outQ) * NH + HBucketFromThresholds(outH, lo, hi));
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippage);
   trade.SetTypeFillingBySymbol(_Symbol);
   hATR = iATR(_Symbol, InpTF, 14);
   for(int i = 0; i < CELLS; i++) { gSum[i] = 0.0; gSq[i] = 0.0; gN[i] = 0.0; }
   return(hATR == INVALID_HANDLE ? INIT_FAILED : INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason) { if(hATR != INVALID_HANDLE) IndicatorRelease(hATR); }

//+------------------------------------------------------------------+
void OnTick()
  {
   RefreshDay();

   double atr[];
   ArraySetAsSeries(atr, true);
   if(CopyBuffer(hATR, 0, 0, InpWindow + InpK + 8, atr) < InpWindow + InpK + 4) return;

   datetime barTime = iTime(_Symbol, InpTF, 0);
   if(barTime == lastBar) return;

   int needBars = InpWindow + InpK + InpH + 16;
   double cl[];
   ArraySetAsSeries(cl, true);
   int copied = CopyClose(_Symbol, InpTF, 0, needBars, cl);
   if(copied < needBars) return;
   gCopied = copied;

   lastBar = barTime;

   // entropy terciles estimated from the realised distribution of H on history
   double lo = 0.945, hi = 0.972;

   // --- feed the estimator with the sample that just matured (bar InpH) ---
   double qPrev, hPrev;
   int sPrev = StateAt(cl, atr, InpH, lo, hi, qPrev, hPrev);
   if(sPrev >= 0 && cl[InpH] > 0.0)
     {
      double atrPrev = atr[InpH];
      if(atrPrev > 0.0)
        {
         double fwd = (cl[1] - cl[InpH]) / atrPrev;
         gSum[sPrev] = gSum[sPrev] * InpDecay + fwd;
         gSq[sPrev]  = gSq[sPrev]  * InpDecay + fwd * fwd;
         gN[sPrev]   = gN[sPrev]   * InpDecay + 1.0;
        }
     }

   // --- current state and its conditional drift ---
   double q, hh;
   int s = StateAt(cl, atr, 1, lo, hi, q, hh);
   if(s < 0) return;

   double mu = 0.0, t = 0.0;
   bool have = false;
   if(gN[s] >= InpMinSamples)
     {
      double n = gN[s];
      double m = gSum[s] / n;
      double v = MathMax(1e-12, gSq[s] / n - m * m);
      double se = MathSqrt(v / n);
      mu = m;
      t  = (se > 0.0) ? m / se : 0.0;
      have = true;
     }

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double spread = ask - bid;
   double a = atr[1];
   double costAtr = (a > 0.0) ? spread / a : 9.9;

   if(InpDebug)
      PrintFormat("EDE %s disp=%+.2f H=%.3f cell=%d n=%.0f mu=%+.3f t=%+.2f cost/ATR=%.3f",
                  TimeToString(iTime(_Symbol, InpTF, 1)), q, hh, s, gN[s], mu, t, costAtr);

   ulong ticket = 0;
   if(HasPosition(ticket) || !InSession() || dayBlocked) return;
   if(InpMaxTradesDay > 0 && tradesToday >= InpMaxTradesDay) return;
   if(!have || a <= 0.0) return;
   if(MathAbs(t) < InpTMin) return;
   if(MathAbs(mu) < InpMinMu) return;
   if(MathAbs(mu) < InpCostMult * costAtr) return;

   double slDist = InpSL_ATR * a;
   double tpDist = InpTP_ATR * a;
   double lot = CalcLot(slDist, mu);
   if(lot <= 0.0) return;

   bool ok;
   if(mu > 0.0)
      ok = trade.Buy(lot, _Symbol, ask, NormalizeDouble(ask - slDist, _Digits),
                     InpTP_ATR > 0.0 ? NormalizeDouble(ask + tpDist, _Digits) : 0.0, "EDE");
   else
      ok = trade.Sell(lot, _Symbol, bid, NormalizeDouble(bid + slDist, _Digits),
                      InpTP_ATR > 0.0 ? NormalizeDouble(bid - tpDist, _Digits) : 0.0, "EDE");

   if(ok)
     {
      tradesToday++;
      PrintFormat("EDE entry %s cell=%d n=%.0f mu=%+.3f t=%+.2f cost=%.3f",
                  mu > 0 ? "BUY" : "SELL", s, gN[s], mu, t, costAtr);
     }
  }
//+------------------------------------------------------------------+
