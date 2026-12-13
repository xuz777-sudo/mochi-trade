"""Retrieve the selected CC0 model via its official public download button."""
import pathlib, hashlib, json, struct
from playwright.sync_api import sync_playwright
import trimesh

URL="https://www.innerscene.com/tools/library/3d-parts/dog-corgi-standing-28-cm-9eeb2114"
out=pathlib.Path("modeling/option-a")
out.mkdir(parents=True,exist_ok=True)
dest=out/"corgi.glb"
with sync_playwright() as p:
    browser=p.chromium.launch(headless=True)
    page=browser.new_page(accept_downloads=True)
    page.goto(URL,wait_until="domcontentloaded",timeout=45000)
    page.get_by_text("Download GLB",exact=True).first.wait_for(timeout=20000)
    if "CC0" not in page.locator("body").inner_text():
        raise RuntimeError("CC0 license not confirmed on source page")
    with page.expect_download(timeout=45000) as download:
        page.get_by_text("Download GLB",exact=True).first.click()
    download.value.save_as(str(dest))
    browser.close()
b=dest.read_bytes()
if len(b)<1000 or len(b)>8*1024*1024:raise ValueError("unexpected file size")
magic,version,length=struct.unpack_from("<4sII",b)
if magic!=b"glTF" or version!=2 or length!=len(b):raise ValueError("invalid GLB")
n,kind=struct.unpack_from("<I4s",b,12)
if kind!=b"JSON":raise ValueError("GLB JSON chunk missing")
g=json.loads(b[20:20+n])
if any("uri" in x and not x["uri"].startswith("data:") for x in g.get("buffers",[])+g.get("images",[])):
    raise ValueError("external GLB resources not allowed")
sc=trimesh.load(dest,force="scene")
if not sc.geometry:raise ValueError("empty geometry")
report={"source":URL,"license":"CC0 as stated by source","sha256":hashlib.sha256(b).hexdigest(),"bytes":len(b),"mesh_count":len(sc.geometry),"vertices":sum(len(x.vertices) for x in sc.geometry.values()),"triangles":sum(len(x.faces) for x in sc.geometry.values()),"bounds":sc.bounds.tolist(),"extents":sc.extents.tolist(),"skins":len(g.get("skins",[])),"animations":len(g.get("animations",[])),"status":"candidate; visual approval required"}
(out/"report.json").write_text(json.dumps(report,indent=2))
print(json.dumps(report,indent=2))
