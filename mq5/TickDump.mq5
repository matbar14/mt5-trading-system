//+------------------------------------------------------------------+
//|                                                      TickDump.mq5 |
//| Dumps every tester tick (time_msc, bid, ask) to a CSV in the     |
//| terminal Common\Files folder. Run in the tester with MODEL=4     |
//| over the day(s) of interest.                                     |
//+------------------------------------------------------------------+
#property copyright "Alex"
#property strict

input string InpDumpTag = "day";   // file suffix

int fh = INVALID_HANDLE;

int OnInit()
  {
   fh = FileOpen("TickDump_" + InpDumpTag + ".csv",
                 FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fh == INVALID_HANDLE)
     {
      Print("TickDump: cannot open file, err=", GetLastError());
      return(INIT_FAILED);
     }
   FileWrite(fh, "time_msc", "bid", "ask");
   return(INIT_SUCCEEDED);
  }

void OnTick()
  {
   MqlTick t;
   if(!SymbolInfoTick(_Symbol, t)) return;
   if(fh == INVALID_HANDLE) return;
   FileWrite(fh, (string)t.time_msc,
             DoubleToString(t.bid, _Digits),
             DoubleToString(t.ask, _Digits));
  }

void OnDeinit(const int reason)
  {
   if(fh != INVALID_HANDLE) FileClose(fh);
  }
