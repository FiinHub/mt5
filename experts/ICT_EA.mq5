#property strict
#property description "ICT Mentorship-style EA: Liquidity sweep -> MSS/Displacement -> FVG entry (+ OB/Breaker/Mitigation filters), Risk 0.5%, BE at 1R"
#property version   "1.000"

#include <Trade/Trade.mqh>

//==================== Inputs ====================
input ENUM_TIMEFRAMES InpLTF = PERIOD_M5;      // Execution timeframe
input ENUM_TIMEFRAMES InpHTF1 = PERIOD_M30;    // Bias TF 1
input ENUM_TIMEFRAMES InpHTF2 = PERIOD_H1;     // Bias TF 2
input ENUM_TIMEFRAMES InpHTF3 = PERIOD_H4;     // Bias TF 3

input bool   InpUseBias = true;                // Use HTF bias (simple BOS up/down)

// Kill Zones defined in UTC+7 (Ho Chi Minh). Provide server offset to convert
input bool   InpUseKillZones = true;
input int    InpKillZoneTZOffsetHours = 7;     // KZ timezone offset from UTC
input int    InpServerGMTOffsetHours = 0;      // Server time offset from UTC
input int    InpLondonStartHour = 14;          // 14:00-17:00 UTC+7
input int    InpLondonEndHour   = 17;
input int    InpNYStartHour     = 19;          // 19:00-23:00 UTC+7
input int    InpNYEndHour       = 23;

// Signal parameters
input int    InpSwingLen = 3;                  // Fractal wing size for swings
input int    InpLookbackBars = 100;            // Lookback for swings/OB search
input int    InpATRPeriod = 14;                // ATR for displacement
input double InpMinDispATRMult = 1.2;          // Min body >= ATR*mult
input int    InpMinFVGPoints = 10;             // Min FVG size (points)
input int    InpCancelAfterBars = 5;           // Cancel pending after N bars
input int    InpFVGLookback = 50;              // Look back N bars to find latest FVG
input int    InpSweepLookback = 5;             // Accept sweep within last K bars
input bool   InpUseLatestFVG = true;           // Use most recent FVG in lookback

// Filters
input bool   InpRequireMSS = true;             // Require Market Structure Shift
input bool   InpUseOBFilter = true;            // FVG CE must lie in last opposing OB
input bool   InpAllowWithoutOB = true;         // If OB not found, allow entry with FVG
input bool   InpUseMitigation = true;          // Require CE in OB body (not only wick)
input bool   InpUseBreakerFilter = false;      // Require presence of recent broken OB

// Risk & Mgmt
input double InpRiskPercent = 0.5;             // % of equity risked per trade
input double InpTP_R = 2.0;                    // TP in R multiples
input bool   InpBEat1R = true;                 // Move SL to BE at 1R
input int    InpSlippage = 10;                 // Max slippage
input int    InpDeviationPoints = 20;          // Deviation in points for CTrade
input bool   InpMarketOnTimeout = false;       // Market entry if limit not filled by expire

// Visualization
input bool   InpDrawObjects = true;             // Draw FVG and OB rectangles on chart
input bool   InpDrawDetects = true;             // Also draw latest detected FVG/OB regardless of signal
input bool   InpDebugVerbose = false;           // Print debug reasons for skipping

//==================== Globals ====================
CTrade trade;
int    atr_handle = INVALID_HANDLE;
MqlTick last_tick;
datetime last_bar_time = 0;
long   g_obj_counter = 0;

// Track a simple pending idea
struct PendingIdea {
  bool    active;
  bool    is_long;
  double  entry;
  double  sl;
  double  tp;
  datetime expire;
};
PendingIdea idea = {false,false,0,0,0,0};

//==================== Utils ====================
bool NewBar()
{
  datetime t = iTime(_Symbol, InpLTF, 0);
  if(t!=0 && t!=last_bar_time){ last_bar_time=t; return true; }
  return false;
}

int PointDigits(){ return (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS); }
double PipsToPrice(int p){ return p * SymbolInfoDouble(_Symbol, SYMBOL_POINT); }

bool InKillZone(datetime tserver)
{
  if(!InpUseKillZones) return true;
  // Convert server -> UTC -> KZ timezone
  datetime tutc = tserver - InpServerGMTOffsetHours*3600;
  datetime tkz  = tutc + InpKillZoneTZOffsetHours*3600;
  MqlDateTime k;
  TimeToStruct(tkz, k);
  int h = k.hour;
  bool london = (h>=InpLondonStartHour && h<InpLondonEndHour);
  bool ny     = (h>=InpNYStartHour     && h<InpNYEndHour);
  return (london || ny);
}

// ATR value on LTF
double GetATR()
{
  if(atr_handle==INVALID_HANDLE){
    atr_handle = iATR(_Symbol, InpLTF, InpATRPeriod);
  }
  double val[]; ArraySetAsSeries(val,true);
  if(CopyBuffer(atr_handle,0,0,2,val)>0) return val[0];
  return 0.0;
}

// Copy LTF rates
int GetRates(MqlRates &r[], int count)
{
  ArraySetAsSeries(r,true);
  int got = CopyRates(_Symbol, InpLTF, 0, count, r);
  return got;
}

//--- price/stop helpers (global scope)
double PointVal(){ return SymbolInfoDouble(_Symbol, SYMBOL_POINT); }
double TickSize(){ return SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE); }
double NormalizeToTick(double price)
{
  double ts = TickSize(); if(ts<=0) ts = PointVal();
  double n = MathRound(price/ts)*ts;
  return NormalizeDouble(n, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS));
}

double MinStopDistance()
{
  int lvl = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
  double ts = TickSize();
  double p  = PointVal();
  double mind = (lvl>0? lvl*p : 0.0);
  if(mind < 2*ts) mind = 2*ts; // safety margin at least 2 ticks
  return mind;
}

bool PrepareOrderPrices(bool is_long, double &entry, double &sl, double &tp)
{
  // Normalize to tick grid
  entry = NormalizeToTick(entry);
  sl    = NormalizeToTick(sl);
  tp    = NormalizeToTick(tp);

  // Correct side relations
  if(is_long){ if(!(sl<entry && tp>entry)) return false; }
  else       { if(!(sl>entry && tp<entry)) return false; }

  // Respect stop level from current price and from entry
  SymbolInfoTick(_Symbol, last_tick);
  double ref = is_long? last_tick.ask : last_tick.bid;
  double mind = MinStopDistance();
  if(MathAbs(entry - ref) < mind){ // push entry further
    if(is_long) entry = ref - mind; else entry = ref + mind;
    entry = NormalizeToTick(entry);
  }
  // SL and TP distances to entry
  if(is_long){
    if(entry - sl < mind)  { sl = entry - mind;  sl = NormalizeToTick(sl); }
    if(tp - entry < mind)  { tp = entry + mind;  tp = NormalizeToTick(tp); }
  } else {
    if(sl - entry < mind)  { sl = entry + mind;  sl = NormalizeToTick(sl); }
    if(entry - tp < mind)  { tp = entry - mind;  tp = NormalizeToTick(tp); }
  }

  // Final sanity
  if(is_long){ if(!(sl<entry && tp>entry)) return false; }
  else       { if(!(sl>entry && tp<entry)) return false; }
  return true;
}

bool IsBull(const MqlRates &b){ return b.close>b.open; }
bool IsBear(const MqlRates &b){ return b.close<b.open; }

template<typename T> T Max(T a,T b){ return a>b?a:b; }
template<typename T> T Min(T a,T b){ return a<b?a:b; }

// Swing detection: returns index of most recent swing high/low in [start..end)
int FindSwingHigh(const MqlRates &r[], int start, int end, int wing)
{
  for(int i=start; i<end; i++){
    bool ok=true; double h=r[i].high;
    for(int k=1;k<=wing;k++) if(!(r[i-k].high<h && r[i+k].high<h)){ ok=false; break; }
    if(ok) return i;
  }
  return -1;
}
int FindSwingLow(const MqlRates &r[], int start, int end, int wing)
{
  for(int i=start; i<end; i++){
    bool ok=true; double l=r[i].low;
    for(int k=1;k<=wing;k++) if(!(r[i-k].low>l && r[i+k].low>l)){ ok=false; break; }
    if(ok) return i;
  }
  return -1;
}

//-------------------- Drawing helpers --------------------
string NextName(const string prefix){ g_obj_counter++; return prefix+"_"+(string)g_obj_counter; }
void DrawRect(const string name, datetime t1, double p1, datetime t2, double p2, color clr, bool back=true)
{
  if(ObjectFind(0,name)>=0) ObjectDelete(0,name);
  ObjectCreate(0, name, OBJ_RECTANGLE, 0, t1, p1, t2, p2);
  ObjectSetInteger(0, name, OBJPROP_COLOR, clr);
  ObjectSetInteger(0, name, OBJPROP_STYLE, STYLE_SOLID);
  ObjectSetInteger(0, name, OBJPROP_WIDTH, 1);
  ObjectSetInteger(0, name, OBJPROP_BACK, back);
  ObjectSetInteger(0, name, OBJPROP_FILL, true);
  ObjectSetInteger(0, name, OBJPROP_ZORDER, 0);
  ObjectSetInteger(0, name, OBJPROP_SELECTED, false);
}
void DrawFVG(bool bullish, double low, double high)
{
  datetime t1=iTime(_Symbol, InpLTF, 1);
  datetime t2=TimeCurrent()+PeriodSeconds(InpLTF)*5;
  color c = bullish? clrGreen: clrTomato;
  string nm = NextName(bullish?"FVG_B":"FVG_S");
  DrawRect(nm, t1, high, t2, low, c, true);
}
void DrawOB(bool bullish, double lo, double hi)
{
  datetime t1=iTime(_Symbol, InpLTF, 2);
  datetime t2=TimeCurrent()+PeriodSeconds(InpLTF)*5;
  color c = bullish? clrTeal: clrMaroon;
  string nm = NextName(bullish?"OB_B":"OB_S");
  DrawRect(nm, t1, hi, t2, lo, c, true);
}

// Simple bias via HTF BOS: return 1 bull, -1 bear, 0 neutral
int HTFBias()
{
  if(!InpUseBias) return 0;
  ENUM_TIMEFRAMES tfs[3]={InpHTF1,InpHTF2,InpHTF3};
  int score=0;
  for(int i=0;i<3;i++){
    MqlRates rr[]; ArraySetAsSeries(rr,true);
    if(CopyRates(_Symbol, tfs[i], 0, 200, rr)<50) continue;
    // Use last two swings
    int sh=FindSwingHigh(rr, 5, 120, 3);
    int sl=FindSwingLow(rr, 5, 120, 3);
    if(sh!=-1 && sl!=-1){
      // If last close > last swing high -> bull; < last swing low -> bear
      if(rr[0].close > rr[sh].high) score++;
      else if(rr[0].close < rr[sl].low) score--;
    }
  }
  if(score>=2) return 1;
  if(score<=-2) return -1;
  return 0;
}

struct FVG { bool ok; double low; double high; double ce; int index; };
bool FindBullFVG(const MqlRates &r[], FVG &out)
{
  // Default
  out.ok=false; out.low=0; out.high=0; out.ce=0; out.index=-1;
  // Check last trio [3,2,1] (most recent closed is [1])
  if(r[1].low > r[3].high){
    double low = r[3].high; // lower bound of gap
    double high= r[1].low;  // upper bound of gap
    if((high-low)/SymbolInfoDouble(_Symbol, SYMBOL_POINT) >= InpMinFVGPoints){
      out.ok=true; out.low=low; out.high=high; out.ce=(low+high)/2.0; out.index=1;
      return true;
    }
  }
  return false;
}
bool FindBearFVG(const MqlRates &r[], FVG &out)
{
  out.ok=false; out.low=0; out.high=0; out.ce=0; out.index=-1;
  if(r[3].low > r[1].high){
    double high = r[3].low; // upper bound of gap (bearish)
    double low  = r[1].high; // lower bound
    if((high-low)/SymbolInfoDouble(_Symbol, SYMBOL_POINT) >= InpMinFVGPoints){
      out.ok=true; out.low=low; out.high=high; out.ce=(low+high)/2.0; out.index=1;
      return true;
    }
  }
  return false;
}

// OB: last opposing candle before displacement (bull needs last bearish before bar1)
bool GetLastOpposingOB(const MqlRates &r[], bool for_long, int search_from, int search_to, double &ob_low, double &ob_high, bool body_only)
{
  for(int i=search_from; i<=search_to; i++){
    if(for_long && IsBear(r[i])){
      if(body_only){ ob_low = Min(r[i].open, r[i].close); ob_high= Max(r[i].open, r[i].close); }
      else         { ob_low = r[i].low; ob_high = r[i].high; }
      return true;
    }
    if(!for_long && IsBull(r[i])){
      if(body_only){ ob_low = Min(r[i].open, r[i].close); ob_high= Max(r[i].open, r[i].close); }
      else         { ob_low = r[i].low; ob_high = r[i].high; }
      return true;
    }
  }
  return false;
}

// Scan for most recent FVG within lookback
bool FindLatestFVG(const MqlRates &r[], bool for_long, int lookback, FVG &out)
{
  out.ok=false; out.low=out.high=out.ce=0; out.index=-1;
  int start = 1; int end = MathMin(lookback, ArraySize(r)-3);
  for(int i=start; i<=end; i++){
    if(for_long){
      if(r[i].low > r[i+2].high){
        double low=r[i+2].high, high=r[i].low;
        if((high-low)/SymbolInfoDouble(_Symbol,SYMBOL_POINT) >= InpMinFVGPoints){
          out.ok=true; out.low=low; out.high=high; out.ce=(low+high)/2.0; out.index=i;
          if(InpUseLatestFVG) return true; // take nearest first
        }
      }
    } else {
      if(r[i+2].low > r[i].high){
        double high=r[i+2].low, low=r[i].high;
        if((high-low)/SymbolInfoDouble(_Symbol,SYMBOL_POINT) >= InpMinFVGPoints){
          out.ok=true; out.low=low; out.high=high; out.ce=(low+high)/2.0; out.index=i;
          if(InpUseLatestFVG) return true;
        }
      }
    }
  }
  return out.ok;
}

// Sweep within K bars
bool HasSweepWindow(const MqlRates &r[], bool for_long, int window, int &swing_idx, double &swing_px)
{
  for(int off=1; off<=window; off++){
    if(for_long){
      swing_idx = FindSwingLow(r, InpSwingLen+2, InpLookbackBars, InpSwingLen);
      if(swing_idx!=-1){ swing_px=r[swing_idx].low; if(r[off].low < swing_px && r[off].close > swing_px) return true; }
    } else {
      swing_idx = FindSwingHigh(r, InpSwingLen+2, InpLookbackBars, InpSwingLen);
      if(swing_idx!=-1){ swing_px=r[swing_idx].high; if(r[off].high > swing_px && r[off].close < swing_px) return true; }
    }
  }
  return false;
}

bool HasRecentBrokenOB(const MqlRates &r[], bool for_long, int bars_range)
{
  // crude: look for opposing OB then check a full close beyond its extreme
  for(int i=3; i<bars_range; i++){
    if(for_long && IsBear(r[i])){
      double high = r[i].high;
      // any bar between i-1..1 closing above high?
      for(int k=i-1; k>=1 && k>=i-5; k--) if(r[k].close>high) return true;
    }
    if(!for_long && IsBull(r[i])){
      double low = r[i].low;
      for(int k=i-1; k>=1 && k>=i-5; k--) if(r[k].close<low) return true;
    }
  }
  return false;
}

// MSS & displacement check on bar1
bool HasMSSAndDisplacement(const MqlRates &r[], bool for_long, double atr)
{
  MqlRates b = r[1];
  double body = MathAbs(b.close - b.open);
  bool disp = (atr>0 && body >= atr*InpMinDispATRMult);
  // simple structure: close beyond nearest swing
  int sh = FindSwingHigh(r, 3, 30, InpSwingLen);
  int sl = FindSwingLow(r, 3, 30, InpSwingLen);
  bool mss=false;
  // Optional: draw latest detected FVG/OB for visibility even if signal incomplete
  if(InpDrawDetects){
    FVG tf;
    if(FindBullFVG(r,tf)) DrawFVG(true, tf.low, tf.high);
    if(FindBearFVG(r,tf)) DrawFVG(false, tf.low, tf.high);
  }

  if(for_long && sh!=-1) mss = (b.close > r[sh].high);
  if(!for_long && sl!=-1) mss = (b.close < r[sl].low);
  return (disp && (!InpRequireMSS || mss));
}

// Liquidity sweep on bar1 relative to prior swing
bool HasSweep(const MqlRates &r[], bool for_long, int &swing_idx, double &swing_px)
{
  if(for_long){ // sweep SSL => take out prior swing low
    swing_idx = FindSwingLow(r, InpSwingLen+2, InpLookbackBars, InpSwingLen);
    if(swing_idx!=-1){ swing_px = r[swing_idx].low; if(r[1].low < swing_px && r[1].close > swing_px) return true; }
  } else { // sweep BSL
    swing_idx = FindSwingHigh(r, InpSwingLen+2, InpLookbackBars, InpSwingLen);
    if(swing_idx!=-1){ swing_px = r[swing_idx].high; if(r[1].high > swing_px && r[1].close < swing_px) return true; }
  }
  return false;
}

// Position sizing
double CalcVolumeByRisk(double entry, double sl)
{
  double stop = MathAbs(entry - sl);
  if(stop<=0) return 0.0;
  double tick_value = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
  double tick_size  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
  double contract_size = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_CONTRACT_SIZE);
  double equity = AccountInfoDouble(ACCOUNT_EQUITY);
  double risk_money = equity * (InpRiskPercent/100.0);
  // Approximate: per 1 lot, price move of 'stop' gives PnL = stop/tick_size * tick_value
  double pnl_per_lot = (stop/tick_size) * tick_value;
  if(pnl_per_lot<=0) return 0.0;
  double lots = risk_money / pnl_per_lot;
  double vol_step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
  double vol_min  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
  double vol_max  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
  double rounded = MathFloor(lots/vol_step)*vol_step;
  rounded = MathMax(rounded, vol_min);
  rounded = MathMin(rounded, vol_max);
  if(InpDebugVerbose){ Print("CalcVolumeByRisk lots=", DoubleToString(rounded,2), " risk%=", InpRiskPercent); }

  return rounded;
}

void CancelIdeaIfExpired()
{
  if(!idea.active) return;
  if(TimeCurrent()>=idea.expire){
    if(InpMarketOnTimeout){
      // try market order with current price and previously set SL/TP
      trade.SetDeviationInPoints(InpDeviationPoints);
      double vol = CalcVolumeByRisk(idea.entry, idea.sl);
      bool ok=false;
      if(idea.is_long){ ok = trade.Buy(vol, _Symbol, 0.0, idea.sl, idea.tp, "ICT mkt on timeout"); }
      else            { ok = trade.Sell(vol, _Symbol, 0.0, idea.sl, idea.tp, "ICT mkt on timeout"); }
      if(InpDebugVerbose) Print("MarketOnTimeout:", ok);
    }
    idea.active=false;
  }
}

void PlacePendingIfNeeded()
{
  if(!idea.active) return;
  // If price already crossed beyond CE invalidating? Keep simple: skip
  // Place a limit order if none for symbol
  if(PositionsTotal()>0 || OrdersTotal()>0) return;
  trade.SetDeviationInPoints(InpDeviationPoints);
  double vol = CalcVolumeByRisk(idea.entry, idea.sl);
  if(vol<=0) { idea.active=false; return; }
  bool ok=false;
  if(idea.is_long){
    double e=idea.entry, s=idea.sl, t=idea.tp;
    if(!PrepareOrderPrices(true, e, s, t)){ idea.active=false; return; }
    if(e < last_tick.ask)
      ok = trade.BuyLimit(vol, e, _Symbol, s, t, ORDER_TIME_GTC, 0, "ICT long");
  } else {
    double e=idea.entry, s=idea.sl, t=idea.tp;
    if(!PrepareOrderPrices(false, e, s, t)){ idea.active=false; return; }
    if(e > last_tick.bid)
      ok = trade.SellLimit(vol, e, _Symbol, s, t, ORDER_TIME_GTC, 0, "ICT short");
  }
  if(ok){ idea.active=false; }
}

void ManageOpenPosition()
{
  // BE at 1R and TP already set
  if(!InpBEat1R) return;
  if(!PositionSelect(_Symbol)) return;
  long type = (long)PositionGetInteger(POSITION_TYPE);
  double entry = PositionGetDouble(POSITION_PRICE_OPEN);
  double sl    = PositionGetDouble(POSITION_SL);
  double tp    = PositionGetDouble(POSITION_TP);
  double r = MathAbs(entry - sl);
  if(r<=0) return;
  if(type==POSITION_TYPE_BUY){
    if(last_tick.bid >= entry + r){
      if(sl < entry) trade.PositionModify(_Symbol, entry, tp);
    }
  } else if(type==POSITION_TYPE_SELL){
    if(last_tick.ask <= entry - r){
      if(sl > entry) trade.PositionModify(_Symbol, entry, tp);
    }
  }
}

//==================== Core Signal Logic ====================
void EvaluateSignals()
{
  if(InpUseKillZones && !InKillZone(TimeCurrent())) { if(InpDebugVerbose) Print("Skip: outside KZ"); return; }
  // Bias
  int bias = HTFBias();

  MqlRates r[]; if(GetRates(r, Max(200, InpLookbackBars))<50){ if(InpDebugVerbose) Print("Skip: insufficient bars"); return; }
  double atr = GetATR(); if(atr<=0 && InpDebugVerbose) Print("Warn: ATR not ready");

  // Update tick
  SymbolInfoTick(_Symbol, last_tick);

  // Long side
  if(bias>=0){
    int sw_idx; double sw_px;
    bool swept = HasSweepWindow(r,true,InpSweepLookback,sw_idx,sw_px);
    bool mss_ok = HasMSSAndDisplacement(r,true,atr);
    if(!InpRequireMSS) mss_ok = (atr>0);
    FVG f; bool fvg_ok = FindLatestFVG(r,true,InpFVGLookback,f);
    if(swept && mss_ok && fvg_ok){
      if(InpDrawObjects) DrawFVG(true, f.low, f.high);
      bool obok=true; bool have_ob=false; double ob_lo=0.0, ob_hi=0.0; bool brk_ok=true;
      if(InpUseOBFilter){
        have_ob = GetLastOpposingOB(r, true, 2, 20, ob_lo, ob_hi, InpUseMitigation);
        if(have_ob){ if(!(f.ce>=ob_lo && f.ce<=ob_hi)) obok=false; }
        else { obok = InpAllowWithoutOB; }
      }
      if(InpUseBreakerFilter){ brk_ok = HasRecentBrokenOB(r,true,30); }
      if(obok && brk_ok){
        if(InpDrawObjects && have_ob) DrawOB(true, ob_lo, ob_hi);
        double entry = f.ce;
        double sl = sw_px - PipsToPrice(2); // small buffer
        double rr = MathAbs(entry - sl);
        if(rr>0){ double tp = entry + InpTP_R*rr; idea.active=true; idea.is_long=true; idea.entry=entry; idea.sl=sl; idea.tp=tp; idea.expire = iTime(_Symbol, InpLTF, 0) + InpCancelAfterBars*PeriodSeconds(InpLTF); }
      }
    }
  }
  // Short side
  if(bias<=0){
    int sw_idx; double sw_px;
    bool swept = HasSweepWindow(r,false,InpSweepLookback,sw_idx,sw_px);
    bool mss_ok = HasMSSAndDisplacement(r,false,atr);
    if(!InpRequireMSS) mss_ok = (atr>0);
    FVG f; bool fvg_ok = FindLatestFVG(r,false,InpFVGLookback,f);
    if(swept && mss_ok && fvg_ok){
      if(InpDrawObjects) DrawFVG(false, f.low, f.high);
      bool obok=true; bool have_ob=false; double ob_lo=0.0, ob_hi=0.0; bool brk_ok=true;
      if(InpUseOBFilter){
        have_ob = GetLastOpposingOB(r, false, 2, 20, ob_lo, ob_hi, InpUseMitigation);
        if(have_ob){ if(!(f.ce>=ob_lo && f.ce<=ob_hi)) obok=false; }
        else { obok = InpAllowWithoutOB; }
      }
      if(InpUseBreakerFilter){ brk_ok = HasRecentBrokenOB(r,false,30); }
      if(obok && brk_ok){
        if(InpDrawObjects && have_ob) DrawOB(false, ob_lo, ob_hi);
        double entry = f.ce;
        double sl = sw_px + PipsToPrice(2);
        double rr = MathAbs(entry - sl);
        if(rr>0){ double tp = entry - InpTP_R*rr; idea.active=true; idea.is_long=false; idea.entry=entry; idea.sl=sl; idea.tp=tp; idea.expire = iTime(_Symbol, InpLTF, 0) + InpCancelAfterBars*PeriodSeconds(InpLTF); }
      }
    }
  }
}

//==================== Standard Events ====================
int OnInit()
{
  trade.SetDeviationInPoints(InpDeviationPoints);
  SymbolInfoTick(_Symbol, last_tick);
  last_bar_time = iTime(_Symbol, InpLTF, 0);
  atr_handle = iATR(_Symbol, InpLTF, InpATRPeriod);
  if(atr_handle==INVALID_HANDLE) return(INIT_FAILED);
  return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
}

void OnTick()
{
  SymbolInfoTick(_Symbol, last_tick);
  ManageOpenPosition();
  CancelIdeaIfExpired();
  if(NewBar()){
    EvaluateSignals();
    PlacePendingIfNeeded();
  }
}

