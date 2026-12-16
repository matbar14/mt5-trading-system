//+------------------------------------------------------------------+
//|                                                    ExportM5.mq5  |
//+------------------------------------------------------------------+
#property strict
int OnInit()
  {
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(_Symbol, PERIOD_M5, D'2026.01.01 00:00', D'2026.12.12 00:00', r);
   string fname = "Exness_" + _Symbol + "_M5.csv";
   int fh = FileOpen(fname, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fh != INVALID_HANDLE)
     {
      FileWrite(fh, "time", "open", "high", "low", "close", "tick_vol", "spread");
      for(int i = 0; i < n; i++)
         FileWrite(fh, TimeToString(r[i].time, TIME_DATE | TIME_SECONDS),
                   DoubleToString(r[i].open, _Digits),
                   DoubleToString(r[i].high, _Digits),
                   DoubleToString(r[i].low, _Digits),
                   DoubleToString(r[i].close, _Digits),
                   IntegerToString((long)r[i].tick_volume),
                   IntegerToString((long)r[i].spread));
      FileClose(fh);
     }
   return(INIT_SUCCEEDED);
  }
void OnTick() {}
//+------------------------------------------------------------------+
