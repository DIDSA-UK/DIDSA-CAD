"""Trial for docs/fabrications-scope.md (30 Dec 2026): 200 square tubes as separate bodies through the real rebuild and `GET .../mesh`.
A 3D sketch stands in for the feature. Run from backend/: OPENBLAS_NUM_THREADS=1 python ../docs/fabrications-trials/server_trial.py"""
import inspect, os, sys, time
sys.path[:0] = [os.getcwd(), os.path.dirname(os.path.abspath(__file__))]
import tests.conftest
from fastapi.testclient import TestClient
import app.document.extrude as X
import app.document.mesh as M
from app.document.models import Produces, Sketch3DFeature
from app.main import app
from OCC.Core.TopLoc import TopLoc_Location
import frame_trial as F

c = TestClient(app); c.headers.update({'X-API-Key': tests.conftest.TEST_API_KEY})
real, s2, sec = X._apply_feature_to_bodies_impl, .5**.5, F.tube(50, 50, 3)
def piece(L):
    ends = [F.beyond((0, 0, 0), (s2, 0, -s2)), F.beyond((0, 0, L), (s2, 0, s2))]
    return F.cut_all(F.prism(F.face(sec), (0, 0, 0), (0, 0, L), 60, 60, up=(0, 1, 0)), ends)
kinds = [piece(500+50*i) for i in range(10)]
def stand_in(*a, **k):
    b = inspect.signature(real).bind(*a, **k).arguments
    if not isinstance(b['feature'], Sketch3DFeature): return real(*a, **k)
    for i in range(200):
        b['bodies'][f"{b['feature'].id}#m{i:03d}"] = kinds[i % 10].Moved(TopLoc_Location(F.place((i*100, 0, 0), (0, 1, 0), (1, 0, 0))))
X._apply_feature_to_bodies_impl = stand_in
Sketch3DFeature.produces = property(lambda s: Produces.BODY)
pid = c.post('/document/parts', json={'name': 't'}).json()['id']
c.post(f'/document/parts/{pid}/sketch-3d-features', json={})
for what in ('mesh', 'mesh', 'features', 'mass-properties', 'export/step'):
    t = time.time(); r = c.get(f'/document/parts/{pid}/{what}'); n = r.json() if what == 'mesh' else ()
    print('%-16s %s %.2f s, %d KB, %d bodies' % (what, r.status_code, time.time()-t, len(r.content)//1024, len(n)), flush=True)
t = time.time(); [M.tessellate_shape(s) for s in kinds]; print('the 10 different pieces, meshed once: %.2f s' % (time.time()-t))
