"""Build a silent vertical 60-second MP4 from actual archived events, no AI API."""
import base64, datetime as dt, io, json, pathlib, re, subprocess, sys, tempfile, urllib.request
from zoneinfo import ZoneInfo
from PIL import Image, ImageDraw, ImageFont
ROOT=pathlib.Path(__file__).resolve().parents[1]
W,H=720,1280
ZONE=ZoneInfo("Asia/Taipei")
POSES={"idle":(49,75,0),"pet":(49,75,1),"feed":(27,81,8),"drink":(20.3,81,9),"play":(16,69,5),"love":(49,75,13),"rest":(13,53,15),"trade":(79,60,10)}
def read_recap(day):
    cfg=json.loads(re.search(r"window\.MOCHI_CLOUD\s*=\s*(\{.*\});", (ROOT/"v13/config.js").read_text()).group(1))
    req=urllib.request.Request(cfg["url"]+"/rest/v1/rpc/mochi_daily_recap",data=json.dumps({"p_day":day}).encode(),headers={"apikey":cfg["key"],"Content-Type":"application/json"})
    with urllib.request.urlopen(req,timeout=30) as r: data=json.load(r)
    if data.get("day")!=day or not isinstance(data.get("events"),list) or len(data["events"])>6: raise ValueError("invalid recap")
    return data
def load_img(s):
    return Image.open(io.BytesIO(base64.b64decode(s.split(",",1)[1]))).convert("RGBA")
def scenes(d):
    e=d["events"]; c=d["counts"]
    result=[(5,"今日的 Mochi","生活與交易日記｜"+("今日未結束" if d["partial"] else "已完成日期"),"idle")]
    for x in e:
        action="trade" if x["source"]=="trade" else x.get("action")
        # Replenishing bowls is not a feeding action.
        action=action if action in POSES else "idle"
        t=dt.datetime.fromisoformat(x["time"].replace("Z","+00:00")).astimezone(ZONE).strftime("%H:%M")
        result.append((48/len(e),t+"｜"+("模擬交易" if x["source"]=="trade" else "粉絲互動" if x["category"]=="guest" else "自主生活"),x["text"].replace("long","買進").replace("short","放空"),action))
    if not e: result.append((48,"今日尚無事件","沒有紀錄，不虛構交易或生活故事。","idle"))
    result.append((7,"謝謝你的陪伴",f"粉絲互動 {c['guests']} 次｜自主生活 {c['autonomous']} 次\n模擬成交 {c['fills']} 筆｜共 {c['total']} 筆事件","idle"))
    return result
def main():
    day=sys.argv[1] if len(sys.argv)>1 and sys.argv[1] else (dt.datetime.now(ZONE).date()-dt.timedelta(days=1)).isoformat()
    dt.date.fromisoformat(day)
    d=read_recap(day)
    assets=json.loads((ROOT/"v16/assets.json").read_text())
    bg=load_img(assets["bg"]); sprites=[load_img(x["src"]) for x in assets["sprites"]]
    fontpath="/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"
    fonts={n:ImageFont.truetype(fontpath,n,index=3) for n in (22,28,32,40,52)}
    def draw_text(draw, text, y, size, color="#f6e8d5", width=620, max_lines=8):
        lines=[]
        for para in text.split("\n"):
            line=""
            for ch in para:
                if draw.textlength(line+ch,font=fonts[size])>width and line: lines.append(line);line=ch
                else: line+=ch
            lines.append(line)
        for line in lines[:max_lines]:
            draw.text((W//2,y),line,font=fonts[size],fill=color,anchor="mt"); y+=int(size*1.5)
    out=ROOT/"v16/output";out.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory() as temp:
        p=pathlib.Path(temp); concat=[]
        for i,(duration,title,caption,action) in enumerate(scenes(d)):
            im=Image.new("RGBA",(W,H),"#191820");draw=ImageDraw.Draw(im)
            draw.rounded_rectangle((24,30,W-24,H-30),radius=28,fill="#24232e",outline="#80644f",width=2)
            draw_text(draw,"MOCHI TRADE",96,52,"#edbd8a");draw_text(draw,d["day"]+"｜生活日記",177,28)
            draw_text(draw,title,266,40)
            rw=668;rh=round(rw*bg.height/bg.width);rx=(W-rw)//2;ry=348
            room=bg.resize((rw,rh),Image.Resampling.LANCZOS)
            x,y,j=POSES[action];sp=sprites[j];sw=round(rw*max(10,min(20,10+(y-40)*.2))/100);sh=round(sw*sp.height/sp.width)
            room.alpha_composite(sp.resize((sw,sh),Image.Resampling.LANCZOS),(round(rw*x/100-sw/2),round(rh*y/100-sh)))
            im.alpha_composite(room,(rx,ry))
            draw=ImageDraw.Draw(im);draw_text(draw,caption,ry+rh+50,32,max_lines=7)
            draw_text(draw,"虛擬寵物｜手動模擬行情｜非投資績效",H-106,22,"#b8a7ad")
            draw_text(draw,("今日預覽" if d["partial"] else "每日回顧")+f"  {i+1}/{len(scenes(d))}",H-68,22,"#b8a7ad")
            file=p/f"{i}.png";im.convert("RGB").save(file);concat.extend([f"file '{file}'",f"duration {duration:.9f}"])
        concat.append(f"file '{file}'")
        (p/"list.txt").write_text("\n".join(concat)+"\n")
        video=out/f"mochi-{day}.mp4"
        subprocess.run(["ffmpeg","-v","error","-y","-f","concat","-safe","0","-i",str(p/"list.txt"),"-t","60","-vf","fps=24","-c:v","libx264","-pix_fmt","yuv420p","-preset","fast","-crf","23","-movflags","+faststart",str(video)],check=True)
        duration=float(subprocess.check_output(["ffprobe","-v","error","-show_entries","format=duration","-of","default=noprint_wrappers=1:nokey=1",str(video)]))
        if abs(duration-60)>0.1:raise ValueError(f"duration mismatch: {duration}")
    (out/f"mochi-{day}.json").write_text(json.dumps(d,ensure_ascii=False,indent=2))
    print("Verified 60-second MP4:",video.name,video.stat().st_size,"bytes")
if __name__=="__main__":main()
