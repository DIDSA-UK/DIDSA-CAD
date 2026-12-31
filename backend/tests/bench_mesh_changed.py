"""How long the picture takes after one of 200 bodies changed (docs/fabrications-worker-briefs.md, brief M). About a minute on a Pi 5. On the server:

    docker compose exec cad-backend sh -c "CAD_API_KEY=x python tests/bench_mesh_changed.py"

200 square tubes of 10 lengths, put in place of a Feature's own bodies; the requests are real ones. It touches no open document: it is a process of
its own. docs/fabrications-trials/server_trial.py is the same with a frame's own members, for a checkout of the whole repository."""

import inspect
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from fastapi.testclient import TestClient  # noqa: E402
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut  # noqa: E402
from OCC.Core.BRepFilletAPI import BRepFilletAPI_MakeFillet  # noqa: E402
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox  # noqa: E402
from OCC.Core.gp import gp_Pnt, gp_Trsf, gp_Vec  # noqa: E402
from OCC.Core.TopAbs import TopAbs_EDGE  # noqa: E402
from OCC.Core.TopExp import TopExp_Explorer  # noqa: E402
from OCC.Core.TopLoc import TopLoc_Location  # noqa: E402
from OCC.Core.TopoDS import topods  # noqa: E402

import tests.conftest  # noqa: E402, F401  (an API key, when none is set)
from app.document import body_cache, extrude, mesh_cache  # noqa: E402
from app.document.models import Produces, Sketch3DFeature  # noqa: E402
from app.document.store import get_document  # noqa: E402
from app.main import app  # noqa: E402


def rounded(x: float, size: float, radius: float, length: float):
    box = BRepPrimAPI_MakeBox(gp_Pnt(x, x, 0), size, size, length).Shape()
    fillet, edges = BRepFilletAPI_MakeFillet(box), TopExp_Explorer(box, TopAbs_EDGE)
    seen = []
    while edges.More():
        edge = topods.Edge(edges.Current())
        ends = extrude.topexp.FirstVertex(edge), extrude.topexp.LastVertex(edge)
        z = [extrude.BRep_Tool.Pnt(v).Z() for v in ends]
        if abs(z[0] - z[1]) > 1 and not any(edge.IsSame(s) for s in seen):
            seen.append(edge)
            fillet.Add(radius, edge)
        edges.Next()
    return fillet.Shape()


def tube(length: float):
    return BRepAlgoAPI_Cut(rounded(0, 50, 6, length), rounded(3, 44, 3, length)).Shape()


tubes = [tube(500 + 50 * i) for i in range(10)]
real = extrude._apply_feature_to_bodies_impl


def stand_in(*args, **kwargs):
    given = inspect.signature(real).bind(*args, **kwargs).arguments
    if not isinstance(given["feature"], Sketch3DFeature):
        return real(*args, **kwargs)
    for i in range(200):
        move = gp_Trsf()
        move.SetTranslation(gp_Vec(100 * i, 0, 0))
        given["bodies"][f"{given['feature'].id}#m{i:03d}"] = (changed or tubes[7] if i == 7 else tubes[i % 10]).Moved(TopLoc_Location(move))


extrude._apply_feature_to_bodies_impl = stand_in
Sketch3DFeature.produces = property(lambda self: Produces.BODY)
client = TestClient(app, headers={"X-API-Key": os.environ["CAD_API_KEY"]})
changed = None
part_id = client.post("/document/parts", json={"name": "bench"}).json()["id"]
assert client.post(f"/document/parts/{part_id}/sketch-3d-features", json={}).status_code == 201


def ask(what: str, known: list[str] | None = None) -> list[str]:
    url, start = f"/document/parts/{part_id}/mesh", time.perf_counter()
    response = client.get(url) if known is None else client.post(url, json={"known": known})
    print(f"{what:48} {time.perf_counter() - start:6.2f} s {len(response.content) // 1024:6} KB", flush=True)
    return [body["mesh_key"] for body in response.json()]


ask("(the bodies are built, and everything meshed)")
mesh_cache._cache.clear()
known = ask("everything, nothing kept")
ask("everything, all of it kept")
ask("nothing changed", known)
changed = tube(777)
body_cache.clear()
start = time.perf_counter()
extrude.compute_part_bodies(get_document().parts[part_id])
print(f"{'(one changed: the 200 bodies built again)':48} {time.perf_counter() - start:6.2f} s", flush=True)
ask("one of the 200 changed   <- the aim: under 0.3 s", known)
