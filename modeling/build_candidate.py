"""V1.7-A: prepare a neutral standing reference, reconstruct and inspect a genuine mesh."""
import base64,io,json,pathlib,subprocess,sys,hashlib
from PIL import Image
import trimesh
ROOT=pathlib.Path(__file__).resolve().parents[1]
out=ROOT/"modeling/output";out.mkdir(parents=True,exist_ok=True)
assets=json.loads((ROOT/"v16/assets.json").read_text())
# Sprite 2 is the standing three-quarter view from the existing room asset set.
fg=Image.open(io.BytesIO(base64.b64decode(assets["sprites"][2]["src"].split(",",1)[1]))).convert("RGBA")
bbox=fg.getchannel("A").getbbox()
if bbox is None:raise ValueError("empty foreground")
fg=fg.crop(bbox)
fg.save(out/"source-standing.png")
fg=fg.resize((round(fg.width*435/max(fg.size)),round(fg.height*435/max(fg.size))),Image.Resampling.LANCZOS)
canvas=Image.new("RGB",(512,512),(128,128,128));canvas.paste(fg,((512-fg.width)//2,(512-fg.height)//2),fg)
canvas.save(out/"input.png")
upstream=pathlib.Path(sys.argv[1]).resolve()
# Upstream does not always create the numbered output directory when --no-remove-bg is used.
(out/"raw/0").mkdir(parents=True,exist_ok=True)
subprocess.run([sys.executable,"run.py",str(out/"input.png"),"--device","cpu","--no-remove-bg","--chunk-size","2048","--mc-resolution","128","--model-save-format","glb","--output-dir",str(out/"raw")],cwd=upstream,check=True)
p=out/"raw/0/mesh.glb"
scene=trimesh.load(p,force="scene")
if not scene.geometry:raise ValueError("empty geometry")
vertices=sum(len(g.vertices) for g in scene.geometry.values()); faces=sum(len(g.faces) for g in scene.geometry.values())
if vertices<100 or faces<100:raise ValueError("invalid mesh")
dest=out/"MOCHI_candidate.glb";dest.write_bytes(p.read_bytes())
report={"status":"candidate_unrigged","source":"existing standing sprite 2; low resolution","vertices":vertices,"triangles":faces,"mesh_count":len(scene.geometry),"bounds":scene.bounds.tolist(),"sha256":hashlib.sha256(dest.read_bytes()).hexdigest(),"upstream_commit":subprocess.check_output(["git","rev-parse","HEAD"],cwd=upstream,text=True).strip(),"limitations":["single-image guessed occluded surfaces","vertex colors, not detailed fur","no skeleton or animation","visual approval required"]}
(out/"report.json").write_text(json.dumps(report,indent=2))
print(json.dumps(report,indent=2))
