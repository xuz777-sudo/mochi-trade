"""Trusted end-of-day collector. Never use stale snapshots as today's close."""
import datetime as dt
from decimal import Decimal, InvalidOperation
import json, os, re, urllib.request
from zoneinfo import ZoneInfo

SOURCES = (
    ("TWSE", "https://openapi.twse.com.tw/v1/exchangeReport/STOCK_DAY_ALL", "Code", "ClosingPrice", "TradeVolume"),
    ("TPEx", "https://www.tpex.org.tw/openapi/v1/tpex_mainboard_daily_close_quotes", "SecuritiesCompanyCode", "Close", "TradingShares"),
)
def request(url, payload=None, headers=None):
    h = {"Accept":"application/json", "User-Agent":"Mochi-EOD/1.2 (public open data)"}
    if headers: h.update(headers)
    data = None if payload is None else json.dumps(payload).encode()
    if data is not None: h["Content-Type"]="application/json"
    with urllib.request.urlopen(urllib.request.Request(url, data=data, headers=h), timeout=40) as r:
        return json.load(r)
def parse_date(s):
    s = re.sub(r"[-/]", "", str(s).strip())
    if re.fullmatch(r"\d{7}", s): return dt.date(int(s[:3])+1911,int(s[3:5]),int(s[5:]))
    if re.fullmatch(r"\d{8}", s): return dt.date(int(s[:4]),int(s[4:6]),int(s[6:]))
    raise ValueError("Unknown exchange date")
def normalize(rows, day, code_key, price_key, volume_key):
    if not isinstance(rows,list) or len(rows)<100: raise ValueError("Incomplete market snapshot")
    if {parse_date(r["Date"]) for r in rows}!={day}: raise ValueError("Snapshot date mismatch; do not advance cursor")
    result={}
    for r in rows:
        sym=str(r[code_key]).strip().upper()
        if not re.fullmatch(r"[0-9]{4}[A-Z]?",sym): continue
        try:
            p=Decimal(str(r[price_key]).replace(",","").strip())
            volume=Decimal(str(r[volume_key]).replace(",","").strip())
            if not p.is_finite() or not volume.is_finite() or volume<=0 or p<=0 or p>1000000 or p!=p.quantize(Decimal(".01")): continue
        except (InvalidOperation,ValueError): continue
        if sym in result: raise ValueError("Duplicate symbol")
        result[sym]=float(p)
    if len(result)<100: raise ValueError("Too few valid closing prices")
    return result
def main():
    url=os.environ["MOCHI_SUPABASE_URL"].rstrip("/")
    key=os.environ["MOCHI_SERVICE_ROLE_KEY"]
    if not url.startswith("https://") or not key: raise ValueError("Missing trusted backend configuration")
    headers={"apikey":key,"Authorization":"Bearer "+key}
    def rpc(name,payload): return request(url+"/rest/v1/rpc/"+name,payload,headers)
    now=dt.datetime.now(ZoneInfo("Asia/Taipei"))
    if now.hour<16: raise ValueError("Wait until after daily close publication")
    today=now.date()
    # Operator-maintained official closure dates with source URLs. Never infer holidays from stale data.
    closures=json.loads(os.environ.get("MOCHI_CLOSED_DAYS") or "{}")
    if not isinstance(closures,dict): raise ValueError("Invalid official closure map")
    state=rpc("mochi_eod_state",{})
    day=dt.date.fromisoformat(state["cursor"])+dt.timedelta(days=1)
    while day<=today:
        if day.isoformat() in closures:
            source=closures[day.isoformat()]
            if not isinstance(source,str) or not source.startswith(("https://www.twse.com.tw/","https://www.tpex.org.tw/","https://eshop.twse.com.tw/")): raise ValueError("Official closure citation required")
            state=rpc("mochi_eod_settle",{"p_day":day.isoformat(),"p_session":"closed","p_quotes":{},"p_source":source})
        elif day.weekday()>=5:
            state=rpc("mochi_eod_settle",{"p_day":day.isoformat(),"p_session":"closed","p_quotes":{},"p_source":"Regular Saturday/Sunday closure; TWSE trading calendar"})
        else:
            quotes={}
            for name,endpoint,code,close,vol in SOURCES:
                part=normalize(request(endpoint),day,code,close,vol)
                if quotes.keys() & part.keys(): raise ValueError("Cross-market symbol conflict")
                quotes.update(part)
            # Send only the active or due symbol, not full-market prices.
            p,q=state.get("position"),state.get("pending")
            symbol=p["symbol"] if p else (q["symbol"] if q and q["earliest"]<=day.isoformat() else None)
            if symbol and symbol not in quotes: raise ValueError("Missing valid close for "+symbol)
            subset={symbol:quotes[symbol]} if symbol else {}
            state=rpc("mochi_eod_settle",{"p_day":day.isoformat(),"p_session":"open","p_quotes":subset,"p_source":"TWSE / TPEx official daily close; data.gov.tw 11549 / 11371"})
        print("Processed",day.isoformat())
        if state["cursor"]!=day.isoformat(): raise ValueError("Settlement did not advance exactly one day")
        day+=dt.timedelta(days=1)
if __name__=="__main__": main()
