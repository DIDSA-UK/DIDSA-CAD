"""`GET .../mesh` tells an app which `SubShapeRef.index` each edge it draws has: `edge_ref_indices[edge id]`. The mesh leaves out edges without
length (a corner where three rounded edges meet, the tip of a cone) and numbers the rest on, but a reference counts them too. So on such a body
an edge's id in the mesh names another edge, or none.
"""

import pytest
from fastapi.testclient import TestClient
from OCC.Core.BRep import BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeVertex
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.GeomAbs import GeomAbs_Circle, GeomAbs_Line
from OCC.Core.gp import gp_Pnt
from OCC.Core.TopoDS import topods

from app.document.extrude import compute_part_bodies, resolve_subshape_from_bodies
from app.document.mesh import tessellate_shape
from app.document.models import SubShapeRef, SubShapeType
from app.document.router import _mesh_vertex_data
from app.document.store import get_part_or_404
from app.main import app
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})


def _post(path: str, body: dict) -> dict:
    response = client.post(path, json=body)
    assert response.status_code == 201, response.text
    return response.json()


def _outline(part_id: str, plane: str, corners: list[tuple[float, float]]) -> tuple[dict, list[str]]:
    """A sketch with lines round `corners`, which are places in the part along the plane's two axes; the feature and the line ids."""
    feature = _post(f"/document/parts/{part_id}/features/sketch", {"plane": plane})
    sketch = f"/sketch/sketches/{feature['sketch_id']}"
    ids = [_post(f"{sketch}/points", {"x": x, "y": y})["id"] for x, y in corners]
    ends = zip(ids, ids[1:] + ids[:1])
    return feature, [_post(f"{sketch}/lines", {"start_point_id": a, "end_point_id": b})["id"] for a, b in ends]


def _mesh(part_id: str) -> dict:
    (body,) = client.get(f"/document/parts/{part_id}/mesh").json()
    return body


def _box() -> str:
    """100 x 60 x 20 mm, from the origin."""
    part_id = _post("/document/parts", {"name": "Box"})["id"]
    outline, _ = _outline(part_id, "XY", [(0, 0), (100, 0), (100, 60), (0, 60)])
    _post(
        f"/document/parts/{part_id}/extrude-features",
        {"sketch_feature_id": outline["id"], "extrude_type": "boss", "start_distance": 0, "end_distance": 20},
    )
    return part_id


def _points_by_edge(mesh: dict) -> dict[int, list[tuple[float, ...]]]:
    points: dict[int, list[tuple[float, ...]]] = {}
    for i, edge_id in enumerate(mesh["edge_ids"]):
        piece = mesh["edges"][6 * i : 6 * i + 6]
        points.setdefault(edge_id, []).extend([tuple(piece[:3]), tuple(piece[3:])])
    return points


def _round(part_id: str, numbers: list[int]) -> None:
    body_id = _mesh(part_id)["body_id"]
    refs = [{"body_id": body_id, "shape_type": "edge", "index": i} for i in numbers]
    _post(f"/document/parts/{part_id}/fillet-features", {"edge_refs": refs, "radius": 3})


def _one_corner_rounded(corner=(100, 60, 20)) -> str:
    part_id = _box()
    at_corner = [e for e, points in _points_by_edge(_mesh(part_id)["mesh"]).items() if corner in {tuple(round(v, 6) for v in p) for p in points}]
    assert len(at_corner) == 3
    _round(part_id, at_corner)
    return part_id


def _pocket_and_rounded_corner() -> str:
    """The edges of the pocket come after the rounded corner, and they are sharp: they can be rounded in their turn."""
    part_id = _one_corner_rounded()
    outline, _ = _outline(part_id, "XY", [(40, 20), (60, 20), (60, 40), (40, 40)])
    _post(
        f"/document/parts/{part_id}/extrude-features",
        {
            "sketch_feature_id": outline["id"],
            "extrude_type": "cut",
            "start_distance": 10,
            "end_distance": 30,
            "target_body_ids": [_mesh(part_id)["body_id"]],
        },
    )
    return part_id


def _all_edges_rounded() -> str:
    part_id = _box()
    _round(part_id, list(range(12)))
    return part_id


def _cone_on_it() -> str:
    part_id = _box()
    body_id = _mesh(part_id)["body_id"]
    # Half a cone, from its axis at x = 50 out to 60. Which way the plane's second axis goes is the sketch's to say.
    feature = _post(f"/document/parts/{part_id}/features/sketch", {"plane": "XZ"})
    x_axis, y_axis = feature["resolved_x_axis"], feature["resolved_y_axis"]
    sketch = f"/sketch/sketches/{feature['sketch_id']}"
    ids = [
        _post(f"{sketch}/points", {"x": x * x_axis[0] + z * x_axis[2], "y": x * y_axis[0] + z * y_axis[2]})["id"]
        for x, z in [(50, 20), (50, 40), (60, 20)]
    ]
    lines = [_post(f"{sketch}/lines", {"start_point_id": a, "end_point_id": b})["id"] for a, b in zip(ids, ids[1:] + ids[:1])]
    _post(
        f"/document/parts/{part_id}/revolve-features",
        {
            "sketch_feature_id": feature["id"],
            "axis": {"sketch_line_ref": {"sketch_id": feature["sketch_id"], "entity_type": "line", "entity_id": lines[0]}},
            "angle": 360,
            "mode": "boss",
            "target_body_ids": [body_id],
        },
    )
    return part_id


@pytest.mark.parametrize("make, numbers_differ", [(_box, False), (_one_corner_rounded, True), (_pocket_and_rounded_corner, True), (_all_edges_rounded, True), (_cone_on_it, True)])
def test_each_number_sent_leads_to_the_edge_that_is_drawn(make, numbers_differ):
    part_id = make()
    body = _mesh(part_id)
    mesh, numbers = body["mesh"], body["mesh"]["edge_ref_indices"]
    drawn = _points_by_edge(mesh)
    assert sorted(drawn) == list(range(len(numbers)))
    assert (numbers != list(range(len(numbers)))) is numbers_differ
    assert len(set(numbers)) == len(numbers)
    assert len(mesh["edge_kinds"]) == len(numbers)

    bodies = compute_part_bodies(get_part_or_404(part_id))
    for edge_id, points in drawn.items():
        ref = SubShapeRef(body_id=body["body_id"], shape_type=SubShapeType.EDGE, index=numbers[edge_id])
        edge = topods.Edge(resolve_subshape_from_bodies(bodies, ref))
        assert not BRep_Tool.Degenerated(edge)
        for point in points:
            apart = BRepExtrema_DistShapeShape(BRepBuilderAPI_MakeVertex(gp_Pnt(*point)).Vertex(), edge).Value()
            assert apart < 1e-6, f"edge {edge_id}, number {numbers[edge_id]}: {point} is {apart} mm from it"
        # All of it, not a longer edge that only passes there.
        curve = BRepAdaptor_Curve(edge)
        for end, at in [(points[0], curve.FirstParameter()), (points[-1], curve.LastParameter())]:
            assert curve.Value(at).Distance(gp_Pnt(*end)) < 1e-6
        kind = {GeomAbs_Line: "line", GeomAbs_Circle: "circle"}.get(curve.GetType())
        assert mesh["edge_kinds"][edge_id] == kind if kind else mesh["edge_kinds"][edge_id] not in ("line", "circle")


def test_the_edges_round_a_face_have_the_same_ids_as_before():
    """An app without the new lists still finds `face_edge_ids` and `edge_ids` in step, numbered on without gaps."""
    mesh = _mesh(_one_corner_rounded())["mesh"]
    assert set(mesh["edge_ids"]) == set(range(21))
    assert {e for ids in mesh["face_edge_ids"] for e in ids} == set(range(21))


def test_the_edge_picked_by_the_number_sent_is_the_edge_that_is_rounded():
    part_id = _pocket_and_rounded_corner()
    mesh = _mesh(part_id)["mesh"]
    # An upright edge of the pocket.
    (picked,) = [e for e, points in _points_by_edge(mesh).items() if {p[:2] for p in points} == {(60, 40)}]
    number = mesh["edge_ref_indices"][picked]
    assert number != picked

    def from_the_body(at: tuple[float, float, float]) -> float:
        (shape,) = compute_part_bodies(get_part_or_404(part_id)).values()
        return BRepExtrema_DistShapeShape(BRepBuilderAPI_MakeVertex(gp_Pnt(*at)).Vertex(), shape).Value()

    # In the middle of where the round face comes, 3 mm from its axis.
    off = 3 - 3 / 2**0.5
    on_the_round = (60 - off, 40 - off, 15)
    assert from_the_body(on_the_round) == pytest.approx(off)
    _round(part_id, [number])
    assert from_the_body(on_the_round) == pytest.approx(0, abs=1e-6)


def test_an_assembly_sends_them_too():
    part_id = _one_corner_rounded()
    geometry = client.get(f"/document/parts/{part_id}/assembly-mesh").json()["geometry"]
    assert geometry[0]["bodies"][0]["mesh"]["edge_ref_indices"] == _mesh(part_id)["mesh"]["edge_ref_indices"]


def test_a_body_that_is_only_a_mesh_has_none():
    """Its drawn edges are made up from its triangles: no reference can name one."""
    from OCC.Core.BRep import BRep_Builder
    from OCC.Core.Poly import Poly_Triangle, Poly_Triangulation
    from OCC.Core.TopoDS import TopoDS_Face

    triangles = Poly_Triangulation(3, 1, False)
    for i, at in enumerate([(0, 0, 0), (10, 0, 0), (0, 10, 0)], start=1):
        triangles.SetNode(i, gp_Pnt(*at))
    triangles.SetTriangle(1, Poly_Triangle(1, 2, 3))
    face = TopoDS_Face()
    BRep_Builder().MakeFace(face, triangles)
    mesh = _mesh_vertex_data(tessellate_shape(face))
    assert mesh.edges
    assert (mesh.edge_ref_indices, mesh.edge_kinds) == ([], [])
