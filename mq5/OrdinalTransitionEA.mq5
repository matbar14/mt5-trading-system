//+------------------------------------------------------------------+
//|                                          OrdinalTransitionEA.mq5 |
//|                                                                  |
//|  Forward-looking structure built on Renyi permutation entropy.   |
//|                                                                  |
//|  Entropy of the past window H_alpha tells how disordered the     |
//|  recent price history is, but not where price goes next. The     |
//|  predictive object used here is the transition kernel of the     |
//|  ordinal patterns:                                               |
//|                                                                  |
//|      M[i][j] = P( pattern(t+1)=j | pattern(t)=i )                |
//|                                                                  |
//|  Each pattern is a rank permutation of three consecutive closes, |
//|  so it is sign-free and scale-free, and its direction is         |
//|      up   : patterns 0,1,5   (close(t) > close(t-2))             |
//|      down : patterns 2,3,4                                       |
//|                                                                  |
//|  For the current pattern i we estimate                          |
//|      u = P_up(next) - P_down(next)                              |
//|  and its significance against the no-information null            |
//|      t = u / sqrt((1-u^2)/n_eff)                                |
//|                                                                  |
//|  The remaining uncertainty of the next pattern is the Renyi      |
//|  conditional entropy H_alpha(next|i); low H_cond with high |u|   |
//|  is exactly the state where the ordinal structure is predictive. |
//|  A trade is opened only when both the direction is significant   |
//|  and the expected move covers the spread.                        |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

input ENUM_TIMEFRAMES InpTF             = PERIOD_M15;
input double          InpBarDecay       = 0.9985; // matrix forgetting per bar
input double          InpAlpha          = 0.50;   // Renyi order for H_cond
input int             InpMinEffN        = 150;    // min effective row mass
input double          InpTMin           = 2.00;   // min |t| of direction test
input double          InpUMin           = 0.10;   // min |u|
input double          InpMinEdgeSpread  = 3.0;    // expected move >= k * spread

input double          InpBaseRiskPct    = 1.00;
input double          InpURef           = 0.20;   // |u| at which base risk is used
input double          InpMaxRiskMult    = 2.00;
input double          InpSL_ATR         = 1.50;
input double          InpTP_ATR         = 3.00;
input int             InpExitBars       = 3;

input bool            InpUseSession     = true;
input int             InpSessionStart   = 7;
input int             InpSessionEnd     = 17;
input double          InpMaxDailyLossPct= 3.0;
input int             InpMaxTradesDay   = 0;

input bool            InpDebug          = false;
input long            InpMagic          = 20261221;
input int             InpSlippage       = 15;

CTrade   trade;
int      hATR = INVALID_HANDLE;

double   M[6][6];
double   rowSum[6];
int      lastPattern = -1;
datetime lastBar     = 0;
datetime dayStamp    = 0;
double   dayStartEq  = 0.0;
bool     dayBlocked  = false;
int      tradesToday = 0;
datetime gEntryBar   = 0;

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
bool PatternUp(int p) { return(p == 0 || p == 1 || p == 5); }

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippage);
   trade.SetTypeFillingBySymbol(_Symbol);

   hATR = iATR(_Symbol, InpTF, 14);
   if(hATR == INVALID_HANDLE) return(INIT_FAILED);
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason) { if(hATR != INVALID_HANDLE) IndicatorRelease(hATR); }

//+------------------------------------------------------------------+
void WarmUp()
  {
   ArrayInitialize(rowSum, 0.0);
   for(int i = 0; i < 6; i++)
      for(int j = 0; j < 6; j++)
         M[i][j] = 0.0;

   int bars = MathMin(6000, Bars(_Symbol, InpTF) - 8);
   double c[];
   ArraySetAsSeries(c, false);
   int copied = CopyClose(_Symbol, InpTF, 0, bars + 6, c);
   if(copied < 200) return;

   ArraySetAsSeries(c, false);
   for(int k = 0; k + 3 < copied; k++)
     {
      int p0 = PatternAt(c, k);
      int p1 = PatternAt(c, k + 1);
      M[p0][p1] += 1.0;
      rowSum[p0] += 1.0;
     }
   lastPattern = PatternAt(c, copied - 3);
  }

//+------------------------------------------------------------------+
void DecayMatrix()
  {
   for(int i = 0; i < 6; i++)
     {
      for(int j = 0; j < 6; j++)
         M[i][j] *= InpBarDecay;
      rowSum[i] *= InpBarDecay;
     }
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
double CalcLot(double slDist, double u)
  {
   double mult = MathMin(InpMaxRiskMult, MathMax(0.25, MathAbs(u) / MathMax(1e-6, InpURef)));
   double riskPct = InpBaseRiskPct * mult;
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tickSize <= 0.0 || tickVal <= 0.0 || slDist <= 0.0) return(0.0);
   double perLot = (slDist / tickSize) * tickVal;
   if(perLot <= 0.0) return(0.0);
   return(NormalizeLot(balance * riskPct / 100.0 / perLot));
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   RefreshDay();
   if(lastPattern < 0) WarmUp();

   double atr[];
   ArraySetAsSeries(atr, true);
   if(CopyBuffer(hATR, 0, 0, 3, atr) < 3) return;

   ulong ticket = 0;
   bool  inPos  = HasPosition(ticket);
   datetime barTime = iTime(_Symbol, InpTF, 0);

   if(inPos && InpExitBars > 0 && gEntryBar > 0 && barTime != lastBar)
     {
      int held = iBarShift(_Symbol, InpTF, gEntryBar, false);
      if(held >= InpExitBars) trade.PositionClose(ticket);
     }

   if(barTime == lastBar) return;
   lastBar = barTime;

   // update the kernel with the pattern that just closed
   double c[];
   ArraySetAsSeries(c, true);
   if(CopyClose(_Symbol, InpTF, 0, 8, c) < 8) return;
   int pNew = PatternAt(c, 1);
   if(lastPattern >= 0)
     {
      DecayMatrix();
      M[lastPattern][pNew] += 1.0;
      rowSum[lastPattern] += 1.0;
     }
   lastPattern = pNew;

   double n = rowSum[pNew];
   if(n < InpMinEffN) return;

   double pUp = 0.0, pDn = 0.0, hCond = 0.0, powSum = 0.0;
   for(int j = 0; j < 6; j++)
     {
      double p = M[pNew][j] / n;
      if(p <= 0.0) continue;
      if(PatternUp(j)) pUp += p; else pDn += p;
      powSum += MathPow(p, InpAlpha);
      hCond  -= p * MathLog(p);
     }
   double u  = pUp - pDn;
   double se = MathSqrt(MathMax(1e-9, (1.0 - u * u) / n));
   double t  = u / se;
   double hRenyi = MathAbs(InpAlpha - 1.0) < 1e-9
                   ? hCond / MathLog(3.0)
                   : MathLog(MathMax(1e-12, powSum)) / (1.0 - InpAlpha) / MathLog(3.0);
   double a = atr[1];

   if(InpDebug)
      PrintFormat("OTE %s pat=%d n=%.0f u=%.3f t=%.2f Hcond=%.3f atr=%.5f spread=%.1f",
                  TimeToString(iTime(_Symbol, InpTF, 1)), pNew, n, u, t, hRenyi, a,
                  (SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID)) / _Point);

   if(inPos || !InSession() || dayBlocked) return;
   if(InpMaxTradesDay > 0 && tradesToday >= InpMaxTradesDay) return;
   if(a <= 0.0 || MathAbs(t) < InpTMin || MathAbs(u) < InpUMin) return;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double spread = ask - bid;
   double expMove = MathAbs(u) * a;
   if(spread > 0.0 && expMove < InpMinEdgeSpread * spread) return;

   double slDist = InpSL_ATR * a;
   double tpDist = InpTP_ATR * a;
   double lot = CalcLot(slDist, u);
   if(lot <= 0.0) return;

   bool ok = false;
   if(u > 0.0)
      ok = trade.Buy(lot, _Symbol, ask, NormalizeDouble(ask - slDist, _Digits),
                     InpTP_ATR > 0.0 ? NormalizeDouble(ask + tpDist, _Digits) : 0.0, "OTE");
   else
      ok = trade.Sell(lot, _Symbol, bid, NormalizeDouble(bid + slDist, _Digits),
                      InpTP_ATR > 0.0 ? NormalizeDouble(bid - tpDist, _Digits) : 0.0, "OTE");

   if(ok)
     {
      gEntryBar = barTime;
      tradesToday++;
      PrintFormat("OTE entry: %s n=%.0f u=%.3f t=%.2f Hc=%.3f", u > 0 ? "BUY" : "SELL", n, u, t, hRenyi);
     }
  }
//+------------------------------------------------------------------+
