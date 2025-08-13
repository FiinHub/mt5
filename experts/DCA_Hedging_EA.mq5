#property strict
#property description "DCA Hedging EA: volatility-adaptive grid on both sides with basket TP and risk limits"
#property version   "1.000"

#include <Trade/Trade.mqh>

//==================== Inputs ====================
input double InpInitialLot      = 0.01;      // Initial lot per side
input double InpLotMultiplier   = 1.5;       // Lot multiplier per new DCA level
input int    InpMaxOrdersSide   = 10;        // Max orders per side
input double InpTargetProfitUSD = 5.0;       // Basket target profit in USD
input double InpPerSideTPUSD    = 3.0;       // Optional per-side TP in USD (0 to disable)

input int    InpATRPeriod       = 14;        // ATR period for step sizing
input double InpATRMultiplier   = 1.0;       // Distance = ATR * Multiplier
input int    InpMinStepPoints   = 50;        // Min step (points) guard

input bool   InpUseHedgingBoth  = true;      // Trade both long and short sides
input bool   InpAllowAddLong    = true;      // Allow add on long side
input bool   InpAllowAddShort   = true;      // Allow add on short side

input double InpEquityDDStopPct = 30.0;      // Stop trading if equity drawdown exceeds % from balance
input int    InpMagic           = 20250813;  // Magic number
input bool   InpDebugVerbose    = true;      // Debug prints

//==================== Globals ====================
CTrade trade;
int atr_handle = INVALID_HANDLE;
double last_atr = 0.0;

//==================== Utils ====================
double PointVal(){ return SymbolInfoDouble(_Symbol, SYMBOL_POINT); }
int DigitsVal(){ return (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS); }

double GetATR(){
  if(atr_handle==INVALID_HANDLE) atr_handle=iATR(_Symbol, PERIOD_M5, InpATRPeriod);
  double b[]; ArraySetAsSeries(b, true);
  if(CopyBuffer(atr_handle,0,0,2,b)>0) return (last_atr=b[0]);
  return last_atr;
}

double StepPoints(){
  double atr = GetATR();
  double step = MathMax(InpMinStepPoints*PointVal(), atr*InpATRMultiplier);
  // Convert to price distance (raw)
  return step;
}

double BasketProfitUSD(){
  double profit=0;
  int total=PositionsTotal();
  for(int i=0;i<total;i++){
    ulong ticket = PositionGetTicket(i);
    if(!PositionSelectByTicket(ticket)) continue;
    if((long)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
    if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
    profit += PositionGetDouble(POSITION_PROFIT);
  }
  return profit;
}

double SideProfitUSD(int type){ // POSITION_TYPE_BUY or POSITION_TYPE_SELL
  double profit=0;
  int total=PositionsTotal();
  for(int i=0;i<total;i++){
    ulong ticket = PositionGetTicket(i);
    if(!PositionSelectByTicket(ticket)) continue;
    if((long)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
    if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
    if((int)PositionGetInteger(POSITION_TYPE)==type) profit += PositionGetDouble(POSITION_PROFIT);
  }
  return profit;
}

int CountSide(int type){
  int c=0; int total=PositionsTotal();
  for(int i=0;i<total;i++){
    ulong ticket = PositionGetTicket(i);
    if(!PositionSelectByTicket(ticket)) continue;
    if((long)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
    if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
    if((int)PositionGetInteger(POSITION_TYPE)==type) c++;
  }
  return c;
}

double NextLot(int type){
  // compute next lot for a given side
  int cnt = CountSide(type);
  double lot = InpInitialLot;
  for(int i=1;i<cnt;i++) lot*=InpLotMultiplier;
  // clamp to volume limits
  double minv = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
  double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
  double maxv = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
  lot = MathMax(minv, MathMin(lot, maxv));
  lot = MathFloor(lot/step)*step;
  return lot;
}

double DistanceFromLast(int type){
  // distance from price to last position on that side (in price units)
  double last_price = 0.0; bool found=false;
  int total=PositionsTotal();
  for(int i=0;i<total;i++){
    ulong ticket = PositionGetTicket(i);
    if(!PositionSelectByTicket(ticket)) continue;
    if((long)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
    if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
    if((int)PositionGetInteger(POSITION_TYPE)==type){
      double p = PositionGetDouble(POSITION_PRICE_OPEN);
      if(!found){ last_price=p; found=true; }
      else{
        if(type==POSITION_TYPE_BUY)  last_price = MathMax(last_price,p);
        if(type==POSITION_TYPE_SELL) last_price = MathMin(last_price,p);
      }
    }
  }
  if(!found) return 1e9; // no position, treat as infinite
  MqlTick tk; SymbolInfoTick(_Symbol, tk);
  return MathAbs((type==POSITION_TYPE_BUY? tk.bid : tk.ask) - last_price);
}

bool EquityGuardTriggered(){
  double bal = AccountInfoDouble(ACCOUNT_BALANCE);
  double eq  = AccountInfoDouble(ACCOUNT_EQUITY);
  double ddpct = (bal>0? 100.0*(bal-eq)/bal : 0.0);
  return (ddpct >= InpEquityDDStopPct);
}

//==================== Core ====================
void TryOpenLong()
{
  if(!InpAllowAddLong) return;
  int cnt = CountSide(POSITION_TYPE_BUY);
  if(cnt>=InpMaxOrdersSide) return;
  double dist = DistanceFromLast(POSITION_TYPE_BUY);
  double step = StepPoints();
  if(dist < step) return;
  double lot = NextLot(POSITION_TYPE_BUY);
  MqlTick tk; SymbolInfoTick(_Symbol, tk);
  trade.Buy(lot, _Symbol, 0.0, 0.0, 0.0, "DCA long");
}

void TryOpenShort()
{
  if(!InpAllowAddShort) return;
  int cnt = CountSide(POSITION_TYPE_SELL);
  if(cnt>=InpMaxOrdersSide) return;
  double dist = DistanceFromLast(POSITION_TYPE_SELL);
  double step = StepPoints();
  if(dist < step) return;
  double lot = NextLot(POSITION_TYPE_SELL);
  MqlTick tk; SymbolInfoTick(_Symbol, tk);
  trade.Sell(lot, _Symbol, 0.0, 0.0, 0.0, "DCA short");
}

void CloseByBasketTargets()
{
  double bask = BasketProfitUSD();
  if(bask >= InpTargetProfitUSD){
    // close all magic positions
    int total=PositionsTotal();
    for(int i=total-1;i>=0;i--){
      ulong ticket = PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket)) continue;
      if((long)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      int typ = (int)PositionGetInteger(POSITION_TYPE);
      if(typ==POSITION_TYPE_BUY)  trade.PositionClose(ticket);
      else if(typ==POSITION_TYPE_SELL) trade.PositionClose(ticket);
    }
    if(InpDebugVerbose) Print("Basket TP hit:", bask);
    return;
  }
  if(InpPerSideTPUSD>0){
    double bl = SideProfitUSD(POSITION_TYPE_BUY);
    double sl = SideProfitUSD(POSITION_TYPE_SELL);
    if(bl >= InpPerSideTPUSD){ // close all buys
      int total=PositionsTotal();
      for(int i=total-1;i>=0;i--){
        ulong ticket = PositionGetTicket(i);
        if(!PositionSelectByTicket(ticket)) continue;
        if((long)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
        if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
        if((int)PositionGetInteger(POSITION_TYPE)==POSITION_TYPE_BUY) trade.PositionClose(ticket);
      }
      if(InpDebugVerbose) Print("Per-side BUY TP hit:", bl);
    }
    if(sl >= InpPerSideTPUSD){ // close all sells
      int total=PositionsTotal();
      for(int i=total-1;i>=0;i--){
        ulong ticket = PositionGetTicket(i);
        if(!PositionSelectByTicket(ticket)) continue;
        if((long)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
        if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
        if((int)PositionGetInteger(POSITION_TYPE)==POSITION_TYPE_SELL) trade.PositionClose(ticket);
      }
      if(InpDebugVerbose) Print("Per-side SELL TP hit:", sl);
    }
  }
}

//==================== Events ====================
int OnInit(){
  trade.SetExpertMagicNumber(InpMagic);
  trade.SetDeviationInPoints(30);
  atr_handle = iATR(_Symbol, PERIOD_M5, InpATRPeriod);
  return (atr_handle==INVALID_HANDLE? INIT_FAILED : INIT_SUCCEEDED);
}

void OnDeinit(const int reason){}

void OnTick(){
  if(EquityGuardTriggered()) return;
  CloseByBasketTargets();
  if(InpUseHedgingBoth){ TryOpenLong(); TryOpenShort(); }
  else{
    // choose direction by simple momentum: price vs SMA(50)
    static int ma_handle = INVALID_HANDLE;
    if(ma_handle==INVALID_HANDLE) ma_handle=iMA(_Symbol, PERIOD_M5, 50, 0, MODE_SMA, PRICE_CLOSE);
    double ma[]; ArraySetAsSeries(ma,true); if(CopyBuffer(ma_handle,0,0,2,ma)<=0) return;
    MqlTick tk; SymbolInfoTick(_Symbol, tk);
    if(tk.bid>ma[0]) TryOpenLong(); else TryOpenShort();
  }
}

