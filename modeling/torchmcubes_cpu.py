"""CPU marching-cubes adapter for TripoSR; no native extension build.
TripoSR reverses the coordinate columns returned by torchmcubes, so the
adapter returns reversed scikit-image coordinates to preserve grid axes.
"""
import numpy as np
import torch
from skimage.measure import marching_cubes as _march

def marching_cubes(level, threshold):
    a=level.detach().cpu().numpy().astype(np.float32,copy=False)
    verts, faces, _, _ = _march(a, level=float(threshold), allow_degenerate=False)
    faces=faces.astype(np.int64)
    tri=verts[faces]
    signed_volume=np.einsum("ij,ij->i",tri[:,0],np.cross(tri[:,1],tri[:,2])).sum()/6
    if signed_volume < 0:
        faces=faces[:,[0,2,1]]
    return torch.from_numpy(verts[:,::-1].copy()).to(level.device), torch.from_numpy(faces.copy()).to(level.device)

if __name__=="__main__":
    x,y,z=np.meshgrid(np.arange(32),np.arange(32),np.arange(32),indexing="ij")
    field=1-((x-9)/4)**2-((y-15)/6)**2-((z-22)/3)**2
    v,f=marching_cubes(torch.tensor(field,dtype=torch.float32),0)
    p=v.numpy()[:,::-1]
    assert np.allclose((p.min(0)+p.max(0))/2,[9,15,22],atol=.1)
    tri=p[f.numpy()]
    assert np.einsum("ij,ij->i",tri[:,0],np.cross(tri[:,1],tri[:,2])).sum()>0
    assert len(p)>100 and len(f)>100
    print("CPU mesh adapter: axes, outward winding, nonempty mesh verified")
