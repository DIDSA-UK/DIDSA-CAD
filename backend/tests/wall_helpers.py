"""Shared by the thin-wall tests of docs/extrude-scope.md (brief A): sketches made through the API, and measurements of the result."""

import math

from fastapi.testclient import TestClient
from OCC.Core.BOPAlgo import BOPAlgo_SelfIntersect
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Check
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepClass3d import BRepClass3d_SolidClassifier
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.gp import gp_Pnt
from OCC.Core.GProp import GProp_GProps
from OCC.Core.TopAbs import TopAbs_IN

from app.document.extrude import compute_part_bodies
from app.document.store import get_part_or_404
from app.main import app
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})

S_CURVE = [(0, 0), (15, 8), (30, 0), (45, 5)]


def ok(response, status: int = 201) -> dict:
    assert response.status_code == status, response.text
    return response.json()


def new_part() -> str:
    return ok(client.post("/document/parts", json={"name": "Wall"}))["id"]


def new_sketch(part_id: str, plane: str | None = "XY", **extra) -> dict:
    body = {"plane": plane, **extra} if plane else extra
    return ok(client.post(f"/document/parts/{part_id}/features/sketch", json=body))


def point(sketch: dict, x: float, y: float) -> str:
    return ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/points", json={"x": x, "y": y}))["id"]


def line(sketch: dict, a: str, b: str) -> dict:
    """The line from `a` to `b`, as a reference to it."""
    made = ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/lines", json={"start_point_id": a, "end_point_id": b}))
    return {"sketch_id": sketch["sketch_id"], "entity_type": "line", "entity_id": made["id"]}


def arc(sketch: dict, center: str, start: str, end: str) -> dict:
    """Counter-clockwise from `start` to `end`."""
    body = {"center_point_id": center, "start_point_id": start, "end_point_id": end}
    made = ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/arcs", json=body))
    return {"sketch_id": sketch["sketch_id"], "entity_type": "arc", "entity_id": made["id"]}


def spline(sketch: dict, points: list, solve: bool = True) -> dict:
    """Through `points`: (x, y) pairs, or ids of points that exist. It is a row of straight pieces until the sketch is solved."""
    ids = [p if isinstance(p, str) else point(sketch, *p) for p in points]
    made = ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/splines", json={"through_point_ids": ids}))
    if solve:
        ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/solve"), 200)
    return made


def chain(sketch: dict, points: list[tuple[float, float]], closed: bool = False) -> list[dict]:
    ids = [point(sketch, *p) for p in points]
    pairs = list(zip(ids, ids[1:])) + ([(ids[-1], ids[0])] if closed else [])
    return [line(sketch, a, b) for a, b in pairs]


def chain_sketch(part_id: str, points: list[tuple[float, float]], plane: str | None = "XY", closed: bool = False, **extra) -> dict:
    sketch = new_sketch(part_id, plane, **extra)
    chain(sketch, points, closed)
    return sketch


def post_extrude(part_id: str, sketch: dict, **extra):
    body = {"sketch_feature_id": sketch["id"], "extrude_type": "boss", "start_distance": 0.0, "end_distance": 10.0, **extra}
    return client.post(f"/document/parts/{part_id}/extrude-features", json=body)


def patch_extrude(part_id: str, feature: dict, **body):
    return client.patch(f"/document/parts/{part_id}/extrude-features/{feature['id']}", json=body)


def post_sweep(part_id: str, sketch: dict, path: list[dict], **extra):
    body = {"sketch_feature_id": sketch["id"], "path_refs": path, "mode": "boss", **extra}
    return client.post(f"/document/parts/{part_id}/sweep-features", json=body)


def bodies(part_id: str) -> dict:
    return compute_part_bodies(get_part_or_404(part_id), frozenset())


def volume(shape) -> float:
    props = GProp_GProps()
    brepgprop.VolumeProperties(shape, props)
    return props.Mass()


def only_body(part_id: str):
    (shape,) = bodies(part_id).values()
    return shape


def assert_good(shape) -> None:
    assert BRepCheck_Analyzer(shape).IsValid()
    assert volume(shape) > 0
    # Only a real self-intersection: on smooth spline walls (and on solid extrudes of the same splines) the checker gives up with
    # BOPAlgo_OperationAborted, though fusing and cutting with them is exact (test_extrude_open_wall.py).
    assert not any(found.GetCheckStatus() == BOPAlgo_SelfIntersect for found in BRepAlgoAPI_Check(shape, False, True).Result())


def inside(shape, x: float, y: float, z: float) -> bool:
    return BRepClass3d_SolidClassifier(shape, gp_Pnt(x, y, z), 1e-7).State() == TopAbs_IN


def mesh(part_id: str) -> list[dict]:
    return ok(client.get(f"/document/parts/{part_id}/mesh"), 200)


def curve_length(points: list[tuple[float, float]]) -> float:
    return sum(math.dist(a, b) for a, b in zip(points, points[1:]))


def export_native(part_id: str) -> dict:
    return ok(client.get("/document/export/native", params={"part_id": part_id}), 200)


def import_native(exported: dict) -> None:
    assert client.post("/document/import/native", json=exported).status_code in (200, 201)
