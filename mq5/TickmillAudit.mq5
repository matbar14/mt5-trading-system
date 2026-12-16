//+------------------------------------------------------------------+
//|                                                TickmillAudit.mq5 |
//|     Prints matching Tickmill symbols, spreads, and contract specs |
//+------------------------------------------------------------------+
#property strict

int OnInit()
  {
   int fh = FileOpen("TickmillAudit.csv", FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ';');
   if(fh != INVALID_HANDLE)
     {
      FileWrite(fh, "symbol", "digits", "point", "spread_pts", "bid", "ask",
                "contract_size", "tick_size", "tick_value", "vol_min", "vol_step");
      int total = SymbolsTotal(false);
      for(int i = 0; i < total; i++)
        {
         string s = SymbolName(i, false);
         if(s == "XAUUSD" || s == "XAUUSDm" || s == "EURUSD" || s == "EURUSDm" ||
            s == "BTCUSD" || s == "BTCUSDm" || s == "USTEC" || s == "USTECm" ||
            s == "XAUUSDc" || s == "EURUSDc")
           {
            SymbolSelect(s, true);
            FileWrite(fh, s,
                      IntegerToString((int)SymbolInfoInteger(s, SYMBOL_DIGITS)),
                      DoubleToString(SymbolInfoDouble(s, SYMBOL_POINT), 8),
                      IntegerToString((int)SymbolInfoInteger(s, SYMBOL_SPREAD)),
                      DoubleToString(SymbolInfoDouble(s, SYMBOL_BID), 5),
                      DoubleToString(SymbolInfoDouble(s, SYMBOL_ASK), 5),
                      DoubleToString(SymbolInfoDouble(s, SYMBOL_TRADE_CONTRACT_SIZE), 2),
                      DoubleToString(SymbolInfoDouble(s, SYMBOL_TRADE_TICK_SIZE), 8),
                      DoubleToString(SymbolInfoDouble(s, SYMBOL_TRADE_TICK_VALUE), 4),
                      DoubleToString(SymbolInfoDouble(s, SYMBOL_VOLUME_MIN), 2),
                      DoubleToString(SymbolInfoDouble(s, SYMBOL_VOLUME_STEP), 2));
           }
        }
      FileClose(fh);
     }
   return(INIT_SUCCEEDED);
  }
void OnTick() {}
//+------------------------------------------------------------------+
