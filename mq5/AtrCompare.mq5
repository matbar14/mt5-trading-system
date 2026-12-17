//+------------------------------------------------------------------+
//|                                                   AtrCompare.mq5 |
//| Writes iATR(shift=1) vs self-written Wilder ATR per closed M5    |
//| bar to Common\Files for numeric comparison.                      |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property strict

input int InpATRPeriod = 14;

int      fh   = INVALID_HANDLE;
int      hATR = INVALID_HANDLE;
datetime lastBar = 0;

double SelfATR(ENUM_TIMEFRAMES tf, int period, int shift, int warm)
  {
   int need = warm + 2;
   double hi[], lo[], cl[];
   ArraySetAsSeries(hi, true); ArraySetAsSeries(lo, true); ArraySetAsSeries(cl, true);
   if(CopyHigh(_Symbol, tf, shift, need, hi) < need) return(0.0);
   if(CopyLow(_Symbol, tf, shift, need, lo) < need) return(0.0);
   if(CopyClose(_Symbol, tf, shift, need, cl) < need) return(0.0);
   double a = 0.0, sum = 0.0;
   for(int i = need - 2; i >= need - 1 - period; i--)
      sum += MathMax(hi[i] - lo[i], MathMax(MathAbs(hi[i] - cl[i + 1]), MathAbs(lo[i] - cl[i + 1])));
   a = sum / period;
   for(int i = need - 2 - period; i >= 0; i--)
     {
      double tr = MathMax(hi[i] - lo[i], MathMax(MathAbs(hi[i] - cl[i + 1]), MathAbs(lo[i] - cl[i + 1])));
      a = (a * (period - 1) + tr) / period;
     }
   return(a);
  }

int OnInit()
  {
   hATR = iATR(_Symbol, PERIOD_M5, InpATRPeriod);
   fh = FileOpen("AtrCompare.csv", FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   FileWrite(fh, "bar_time", "iATR_shift1", "self_w14", "self_w100", "self_w300");
   return(INIT_SUCCEEDED);
  }

void OnTick()
  {
   datetime bt = iTime(_Symbol, PERIOD_M5, 0);
   if(bt == lastBar) return;
   if(lastBar == 0) { lastBar = bt; return; }   // skip the very first
   lastBar = bt;
   double buf[];
   ArraySetAsSeries(buf, true);
   if(CopyBuffer(hATR, 0, 0, 2, buf) < 2) return;
   FileWrite(fh, TimeToString(bt, TIME_DATE | TIME_MINUTES),
             DoubleToString(buf[1], 6),
             DoubleToString(SelfATR(PERIOD_M5, InpATRPeriod, 1, InpATRPeriod), 6),
             DoubleToString(SelfATR(PERIOD_M5, InpATRPeriod, 1, 100), 6),
             DoubleToString(SelfATR(PERIOD_M5, InpATRPeriod, 1, 300), 6));
  }

void OnDeinit(const int reason)
  {
   if(fh != INVALID_HANDLE) FileClose(fh);
  }
