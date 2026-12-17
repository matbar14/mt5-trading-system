//+------------------------------------------------------------------+
//|                                                   ExportBars.mq5 |
//|        Dump OHLCV of one period to a CSV in the terminal's Common |
//+------------------------------------------------------------------+
#property strict
#property description "Exports bars for a date range to Common\\Files for research"

input ENUM_TIMEFRAMES InpPeriod = PERIOD_M5;
input int           InpCount  = 200000;
input string        InpName   = "bars";

bool done = false;

int OnInit()
  {
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   if(done)
      return;
   done = true;
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int total = Bars(_Symbol, InpPeriod);
   int want = MathMin(InpCount, total);
   int n = CopyRates(_Symbol, InpPeriod, 0, want, r);
   string fname = InpName + "_" + _Symbol + ".csv";
   int fh = FileOpen(fname, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fh == INVALID_HANDLE)
     {
      PrintFormat("ExportBars: cannot open %s (err %d)", fname, GetLastError());
      return;
     }
   FileWrite(fh, "time", "open", "high", "low", "close", "tick_vol", "spread");
   for(int i = 0; i < n; i++)
      FileWrite(fh, TimeToString(r[i].time, TIME_DATE | TIME_MINUTES),
                DoubleToString(r[i].open, _Digits),
                DoubleToString(r[i].high, _Digits),
                DoubleToString(r[i].low, _Digits),
                DoubleToString(r[i].close, _Digits),
                IntegerToString((long)r[i].tick_volume),
                IntegerToString((long)r[i].spread));
   FileClose(fh);
   PrintFormat("ExportBars: wrote %d bars to %s", n, fname);
  }
//+------------------------------------------------------------------+
