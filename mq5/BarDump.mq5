//+------------------------------------------------------------------+
//|                                                      BarDump.mq5 |
//| Dumps M1 bars of the current symbol for the test range as CSV    |
//| (time;open;high;low;close;tick_vol;spread) to terminal Common    |
//| Files. Run in the tester over the period of interest.            |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property strict

int fh = INVALID_HANDLE;
datetime gLast = 0;

int OnInit()
  {
   string sym = _Symbol;
   fh = FileOpen("exp_" + sym + "_M1.csv",
                 FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fh == INVALID_HANDLE)
     {
      Print("BarDump: cannot open file, err=", GetLastError());
      return(INIT_FAILED);
     }
   FileWrite(fh, "time", "open", "high", "low", "close", "tick_vol", "spread");
   return(INIT_SUCCEEDED);
  }

void OnTick()
  {
   datetime t = iTime(_Symbol, PERIOD_M1, 0);
   if(t == 0 || t == gLast) return;
   gLast = t;
   if(fh == INVALID_HANDLE) return;
   FileWrite(fh,
             TimeToString(t, TIME_DATE | TIME_MINUTES),
             DoubleToString(iOpen(_Symbol, PERIOD_M1, 0), _Digits),
             DoubleToString(iHigh(_Symbol, PERIOD_M1, 0), _Digits),
             DoubleToString(iLow(_Symbol, PERIOD_M1, 0), _Digits),
             DoubleToString(iClose(_Symbol, PERIOD_M1, 0), _Digits),
             (string)iVolume(_Symbol, PERIOD_M1, 0),
             (string)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD));
  }

void OnDeinit(const int reason)
  {
   if(fh != INVALID_HANDLE) FileClose(fh);
  }
