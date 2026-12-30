"""Parts for the Wrap tests: round bodies made through the API, flat sketches to lay on them, and what to ask of the result."""

import itertools
import math

from fastapi.testclient import TestClient
from OCC.Core.BRepAdaptor import BRepAdaptor_Surface
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepClass3d import BRepClass3d_SolidClassifier
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GeomAbs import GeomAbs_Cone, GeomAbs_Cylinder, GeomAbs_Sphere, GeomAbs_Torus
from OCC.Core.gp import gp_Pnt
from OCC.Core.GProp import GProp_GProps
from OCC.Core.TopAbs import TopAbs_FACE, TopAbs_IN
from OCC.Core.TopExp import topexp
from OCC.Core.TopoDS import topods
from OCC.Core.TopTools import TopTools_IndexedMapOfShape

from app.document.extrude import compute_part_bodies
from app.document.store import get_part_or_404
from app.main import app
from tests.conftest import TEST_API_KEY

client = TestClient(app, headers={"X-API-Key": TEST_API_KEY})

KINDS = {"cylinder": GeomAbs_Cylinder, "cone": GeomAbs_Cone, "sphere": GeomAbs_Sphere, "torus": GeomAbs_Torus}


def post(url: str, body: dict, status: int = 201) -> dict:
    response = client.post(url, json=body)
    assert response.status_code == status, response.text
    return response.json()


def new_part() -> str:
    return post("/document/parts", {"name": "Wrap"})["id"]


class SketchMaker:
    """One sketch of a Part, by its plane: "XY", "XZ", "YZ" or a Create Plane's id."""

    def __init__(self, part_id: str, plane: str) -> None:
        body = {"plane": plane} if plane in ("XY", "XZ", "YZ") else {"plane_feature_id": plane}
        made = post(f"/document/parts/{part_id}/features/sketch", body)
        self.id, self.url = made["id"], f"/sketch/sketches/{made['sketch_id']}"

    def point(self, x: float, y: float) -> str:
        return post(f"{self.url}/points", {"x": x, "y": y})["id"]

    def polygon(self, corners: list[tuple[float, float]]) -> list[str]:
        ids = [self.point(*c) for c in corners]
        ends = zip(ids, [*ids[1:], ids[0]], strict=True)
        return [post(f"{self.url}/lines", {"start_point_id": a, "end_point_id": b})["id"] for a, b in ends]

    def rectangle(self, x0: float, y0: float, x1: float, y1: float) -> list[str]:
        return self.polygon([(x0, y0), (x1, y0), (x1, y1), (x0, y1)])

    def circle(self, x: float, y: float, radius: float) -> str:
        return post(f"{self.url}/circles", {"center_point_id": self.point(x, y), "radius": radius})["id"]

    def text(self, content: str, x: float = 0.0, y: float = 0.0, **style) -> str:
        return post(f"{self.url}/texts", {"content": content, "anchor_point_id": self.point(x, y), **style})["id"]


def offset_plane(part_id: str, plane: str, offset: float) -> str:
    body = {"plane_type": "offset_face", "face_refs": [{"fixed_plane": plane}], "offset": offset}
    return post(f"/document/parts/{part_id}/create-plane-features", body)["id"]


def extrude(part_id: str, sketch: SketchMaker, start: float, end: float, cut: str | None = None, onto: str | None = None) -> str:
    body = {
        "sketch_feature_id": sketch.id,
        "extrude_type": "cut" if cut else "boss",
        "start_distance": start,
        "end_distance": end,
        "target_body_ids": [target for target in (cut, onto) if target],
    }
    return post(f"/document/parts/{part_id}/extrude-features", body)["id"]


def shaft(part_id: str, radius: float, length: float, bore: float | None = None) -> str:
    """A cylinder about the world Z axis, from `-length/2` to `length/2`."""
    sketch = SketchMaker(part_id, "XY")
    sketch.circle(0, 0, radius)
    if bore:
        sketch.circle(0, 0, bore)
    return extrude(part_id, sketch, -length / 2, length / 2)


def turned(part_id: str, corners: list[tuple[float, float]]) -> str:
    """The outline `(radius, height)` turned about the world Z axis."""
    sketch = SketchMaker(part_id, "YZ")
    sketch.polygon(corners)
    body = {"sketch_feature_id": sketch.id, "axis": {"fixed_axis": "z"}, "angle": 360, "mode": "boss"}
    return post(f"/document/parts/{part_id}/revolve-features", body)["id"]


def ball(part_id: str, radius: float, height: float = 0.0) -> str:
    sketch = SketchMaker(part_id, "YZ")
    centre, low, high = sketch.point(0, height), sketch.point(0, height - radius), sketch.point(0, height + radius)
    post(f"{sketch.url}/lines", {"start_point_id": low, "end_point_id": high})
    post(f"{sketch.url}/arcs", {"center_point_id": centre, "start_point_id": low, "end_point_id": high})
    body = {"sketch_feature_id": sketch.id, "axis": {"fixed_axis": "z"}, "angle": 360, "mode": "boss"}
    return post(f"/document/parts/{part_id}/revolve-features", body)["id"]


def filleted_boss(part_id: str, height: float) -> str:
    """A plate with a boss of radius 20 on it, and a hollow rounding of 5 mm at its foot, whose circle has its centre at `height`."""
    sketch = SketchMaker(part_id, "XZ")
    corners = [sketch.point(*at) for at in ((25, height - 5), (40, height - 5), (40, height - 10), (0, height - 10), (0, height + 20), (20, height + 20), (20, height))]
    for start, end in itertools.pairwise(corners):
        post(f"{sketch.url}/lines", {"start_point_id": start, "end_point_id": end})
    centre = sketch.point(25, height)
    post(f"{sketch.url}/arcs", {"center_point_id": centre, "start_point_id": corners[-1], "end_point_id": corners[0]})
    body = {"sketch_feature_id": sketch.id, "axis": {"fixed_axis": "z"}, "angle": 360, "mode": "boss"}
    return post(f"/document/parts/{part_id}/revolve-features", body)["id"]


def ring(part_id: str, large: float, small: float) -> str:
    sketch = SketchMaker(part_id, "YZ")
    sketch.circle(large, 0, small)
    body = {"sketch_feature_id": sketch.id, "axis": {"fixed_axis": "z"}, "angle": 360, "mode": "boss"}
    return post(f"/document/parts/{part_id}/revolve-features", body)["id"]


def bodies(part_id: str) -> dict:
    return compute_part_bodies(get_part_or_404(part_id))


def faces_of(shape) -> list:
    found = TopTools_IndexedMapOfShape()
    topexp.MapShapes(shape, TopAbs_FACE, found)
    return [topods.Face(found.FindKey(i + 1)) for i in range(found.Size())]


def area(shape) -> float:
    props = GProp_GProps()
    brepgprop.SurfaceProperties(shape, props, 1e-6)
    return abs(props.Mass())


def volume(shape) -> float:
    props = GProp_GProps()
    brepgprop.VolumeProperties(shape, props, 1e-6)  # the default is 1% out for a wrapped disc
    return props.Mass()


def round_face(part_id: str, body_id: str, kind: str = "cylinder", radius: float | None = None) -> dict:
    """The largest face of that kind (and radius), as a reference."""

    def fits(face) -> bool:
        surface = BRepAdaptor_Surface(face)
        return surface.GetType() == KINDS[kind] and (radius is None or math.isclose(surface.Cylinder().Radius(), radius, abs_tol=1e-6))

    faces = faces_of(bodies(part_id)[body_id])
    index = max((i for i, face in enumerate(faces) if fits(face)), key=lambda i: area(faces[i]))
    return {"body_id": body_id, "shape_type": "face", "index": index}


def try_wrap(part_id: str, sketch: SketchMaker, face: dict, output: str, height: float = 1.0, **more):
    body = {"sketch_feature_id": sketch.id, "face_ref": face, "output": output, "height": height, **more}
    return client.post(f"/document/parts/{part_id}/wrap-features", json=body)


def wrap(part_id: str, sketch: SketchMaker, face: dict, output: str, height: float = 1.0, **more) -> dict:
    response = try_wrap(part_id, sketch, face, output, height, **more)
    assert response.status_code == 201, response.text
    assert response.json()["warnings"] == [], response.text
    return response.json()


def is_valid(shape) -> bool:
    return BRepCheck_Analyzer(shape).IsValid()


def is_inside(shape, point: tuple[float, float, float]) -> bool:
    return BRepClass3d_SolidClassifier(shape, gp_Pnt(*point), 1e-7).State() == TopAbs_IN
