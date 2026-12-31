"""Trial for docs/fabrications-scope.md (30 Dec 2026): 200 square tubes as separate bodies through the real rebuild and `GET .../mesh`.
Then with one of them changed, asked for by `mesh_key` (brief M), and a part with one large body (a plate with 1600 holes) beside a small one.
A 3D sketch stands in for the feature. Run from backend/: OPENBLAS_NUM_THREADS=1 python ../docs/fabrications-trials/server_trial.py
`quick` leaves out the STEP export, which prints a lot. The bodies are built again before the mesh is asked for, as the call that changes a feature does."""
import inspect, os, sys, time
sys.path[:0] = [os.getcwd(), os.path.dirname(os.path.abspath(__file__))]
import tests.conftest
from fastapi.testclient import TestClient
import app.document.body_cache as B
import app.document.extrude as X
import app.document.mesh as M
from app.document.models import Produces, Sketch3DFeature
from app.document.store import get_document
from app.main import app
from OCC.Core.TopLoc import TopLoc_Location
import frame_trial as F

c = TestClient(app); c.headers.update({'X-API-Key': tests.conftest.TEST_API_KEY})
real, s2, sec = X._apply_feature_to_bodies_impl, .5**.5, F.tube(50, 50, 3)
def piece(L):
    ends = [F.beyond((0, 0, 0), (s2, 0, -s2)), F.beyond((0, 0, L), (s2, 0, s2))]
    return F.cut_all(F.prism(F.face(sec), (0, 0, 0), (0, 0, L), 60, 60, up=(0, 1, 0)), ends)
kinds = [piece(500+50*i) for i in range(10)]
def plate(n=40):
    from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeEdge, BRepBuilderAPI_MakeFace, BRepBuilderAPI_MakeWire
    from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakePrism
    from OCC.Core.gp import gp_Ax2, gp_Circ, gp_Dir, gp_Pln, gp_Pnt, gp_Vec
    f = BRepBuilderAPI_MakeFace(gp_Pln(), 0., n*10., 0., n*10.)
    for i in range(n*n):
        ring = gp_Circ(gp_Ax2(gp_Pnt(5+10*(i%n), 5+10*(i//n), 0), gp_Dir(0, 0, -1)), 3)
        f.Add(BRepBuilderAPI_MakeWire(BRepBuilderAPI_MakeEdge(ring).Edge()).Wire())
    return BRepPrimAPI_MakePrism(f.Face(), gp_Vec(0, 0, 5)).Shape()
big, extra, changed = plate(), 0, None
def stand_in(*a, **k):
    b = inspect.signature(real).bind(*a, **k).arguments
    if not isinstance(b['feature'], Sketch3DFeature): return real(*a, **k)
    if b['part'].name == 'large':
        b['bodies'][f"{b['feature'].id}#m0"], b['bodies'][f"{b['feature'].id}#m1"] = big, piece(500 + extra)
        return
    for i in range(200):
        b['bodies'][f"{b['feature'].id}#m{i:03d}"] = (changed if changed and i == 7 else kinds[i % 10]).Moved(TopLoc_Location(F.place((i*100, 0, 0), (0, 1, 0), (1, 0, 0))))
X._apply_feature_to_bodies_impl = stand_in
Sketch3DFeature.produces = property(lambda s: Produces.BODY)
pid = c.post('/document/parts', json={'name': 't'}).json()['id']
c.post(f'/document/parts/{pid}/sketch-3d-features', json={})
def ask(pid, what, known=None):
    t = time.time(); u = f'/document/parts/{pid}/{what}'
    r = c.get(u) if known is None else c.post(u, json={'known': known}); n = r.json() if r.status_code == 200 and what == 'mesh' else ()
    print('%-16s %s %.3f s, %d KB, %d bodies' % (what + ('' if known is None else ' (POST)'), r.status_code, time.time()-t, len(r.content)//1024, len(n)), flush=True)
    return [x['mesh_key'] for x in n if 'mesh_key' in x] or keys
def rebuild(pid):
    B.clear(); t = time.time(); X.compute_part_bodies(get_document().parts[pid]); print('built again in %.2f s, then:' % (time.time()-t))
quick, keys = 'quick' in sys.argv, []
for what in ('mesh', 'mesh', 'features', 'mass-properties') + (() if quick else ('export/step',)): keys = ask(pid, what)
if keys:
    ask(pid, 'mesh', keys)
    changed = piece(777); print('one of the 200 changed,', end=' '); rebuild(pid); ask(pid, 'mesh', keys)
large = c.post('/document/parts', json={'name': 'large'}).json()['id']; c.post(f'/document/parts/{large}/sketch-3d-features', json={})
print('one large body and a small one:'); ask(large, 'mesh'); keys = ask(large, 'mesh')
extra = 33; print('the small one changed,', end=' '); rebuild(large); ask(large, 'mesh', keys) if keys else ask(large, 'mesh')
t = time.time(); [M.tessellate_shape(s) for s in kinds]; print('the 10 different pieces, meshed once: %.2f s' % (time.time()-t))
