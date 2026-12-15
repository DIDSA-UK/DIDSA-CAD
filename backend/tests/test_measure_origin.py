"""Measure with Origin items (O3a, `docs/origin-scope.md` section 7): `MeasureEntityRef.origin_item` names the Origin's point, an axis or
a plane of the open Part (`occurrence_id` "") or of a placed occurrence (placed by its transform). The point measures as a vertex; an axis
or a plane is an infinite line or plane (never a finite OCCT edge or face); a picked edge or face stays finite, so a distance is to the
sub-shape itself, and the angle and axis / plane distances come from its infinite reading. Expected values are worked out by hand from
the placements.
"""

import math

import pytest
from fastapi.testclient import TestClient

from app.main import app
from tests.conftest import TEST_API_KEY
from tests.test_origin_refs import _assembly, _box, _circular_edge, _cylinder, _face, _part, _straight_edge

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})


def _origin(item: str, occurrence_id: str = "") -> dict:
    return {"occurrence_id": occurrence_id, "origin_item": item}


def _sub(subshape_ref: dict, occurrence_id: str = "") -> dict:
    return {"occurrence_id": occurrence_id, "subshape_ref": subshape_ref}


def _measure(part_id: str, *refs: dict):
    return client.post(f"/document/parts/{part_id}/measure", json={"refs": list(refs)})


def _ok(part_id: str, *refs: dict) -> dict:
    response = _measure(part_id, *refs)
    assert response.status_code == 200, response.text
    return response.json()


def _close(a, b, tol=1e-6) -> bool:
    return all(abs(x - y) <= tol for x, y in zip(a, b))


# --- One item -----------------------------------------------------------------------------------------------------------------------------


def test_one_origin_item_reports_its_geometry():
    part_id = _part()
    point = _ok(part_id, _origin("origin"))
    assert point["point"] == [0.0, 0.0, 0.0]
    axis = _ok(part_id, _origin("y"))["axis"]
    assert _close(axis["origin"], (0, 0, 0)) and _close(axis["direction"], (0, 1, 0))
    plane = _ok(part_id, _origin("XZ"))
    assert _close(plane["normal"], (0, 1, 0)) and _close(plane["point_on_face"], (0, 0, 0))
    assert plane["body_volumes"] == {} and plane["area"] is None  # an Origin item belongs to no Body and has no area


def test_an_occurrences_origin_is_placed_by_its_transform():
    driven = _part()
    root = _assembly(driven, translation=(40.0, 30.0, 5.0))
    assert _close(_ok(root, _origin("origin", "occ-driven"))["point"], (40, 30, 5))
    axis = _ok(root, _origin("z", "occ-driven"))["axis"]
    assert _close(axis["origin"], (40, 30, 5)) and _close(axis["direction"], (0, 0, 1))


def test_a_turned_occurrences_axes_turn_with_it():
    driven = _part()
    root = _assembly(driven, translation=(10.0, 0.0, 0.0), rotation_angle_degrees=90.0)  # turned 90 degrees about +Z
    axis = _ok(root, _origin("x", "occ-driven"))["axis"]
    assert _close(axis["origin"], (10, 0, 0)) and _close(axis["direction"], (0, 1, 0))  # +X turned is +Y
    plane = _ok(root, _origin("YZ", "occ-driven"))
    assert _close(plane["normal"], (0, 1, 0))


# --- Pairs of Origin items ----------------------------------------------------------------------------------------------------------------


def test_axis_to_axis():
    driven = _part()
    root = _assembly(driven, translation=(40.0, 30.0, 5.0))
    crossing = _ok(root, _origin("x"), _origin("z"))
    assert crossing["axis_distance"] == pytest.approx(0.0, abs=1e-9)
    assert crossing["axes_parallel"] is False and crossing["angle_degrees"] == pytest.approx(90.0)
    assert crossing["distance"] == pytest.approx(0.0, abs=1e-9)
    parallel = _ok(root, _origin("x"), _origin("x", "occ-driven"))
    assert parallel["axes_parallel"] is True and parallel["angle_degrees"] == pytest.approx(0.0, abs=1e-6)
    assert parallel["axis_distance"] == pytest.approx(math.hypot(30.0, 5.0))
    assert parallel["distance"] == pytest.approx(math.hypot(30.0, 5.0))
    assert _close(parallel["point_a"], (0, 0, 0)) and _close(parallel["point_b"], (0, 30, 5))  # point_a on the first ref, point_b on the second
    skew = _ok(root, _origin("x"), _origin("y", "occ-driven"))  # X through (0, 0, 0); Y through (40, 30, 5): 5 apart along Z
    assert skew["axis_distance"] == pytest.approx(5.0) and skew["axes_parallel"] is False
    assert _close(skew["point_a"], (40, 0, 0)) and _close(skew["point_b"], (40, 0, 5))


def test_point_to_axis_and_point_to_plane():
    driven = _part()
    root = _assembly(driven, translation=(40.0, 30.0, 5.0))
    to_axis = _ok(root, _origin("origin", "occ-driven"), _origin("x"))
    assert to_axis["distance"] == pytest.approx(math.hypot(30.0, 5.0))
    assert _close(to_axis["point_a"], (40, 30, 5)) and _close(to_axis["point_b"], (40, 0, 0))
    to_plane = _ok(root, _origin("XY"), _origin("origin", "occ-driven"))
    assert to_plane["distance"] == pytest.approx(5.0)
    assert _close(to_plane["point_a"], (40, 30, 0)) and _close(to_plane["point_b"], (40, 30, 5))
    assert _close(to_plane["delta"], (0, 0, 5))
    points = _ok(root, _origin("origin"), _origin("origin", "occ-driven"))  # two points: as two vertices
    assert points["distance"] == pytest.approx(math.sqrt(40.0**2 + 30.0**2 + 5.0**2))


def test_axis_to_plane_and_plane_to_plane():
    driven = _part()
    root = _assembly(driven, translation=(40.0, 30.0, 5.0))
    through = _ok(root, _origin("z"), _origin("XY"))
    assert through["angle_degrees"] == pytest.approx(90.0) and through["distance"] == pytest.approx(0.0, abs=1e-9)
    assert _close(through["point_a"], (0, 0, 0))
    above = _ok(root, _origin("x", "occ-driven"), _origin("XY"))  # parallel, 5 above
    assert above["angle_degrees"] == pytest.approx(0.0, abs=1e-6) and above["distance"] == pytest.approx(5.0)
    stacked = _ok(root, _origin("XY"), _origin("XY", "occ-driven"))
    assert stacked["faces_parallel"] is True and stacked["normal_distance"] == pytest.approx(5.0)
    assert stacked["distance"] == pytest.approx(5.0) and stacked["angle_degrees"] == pytest.approx(0.0, abs=1e-6)
    square = _ok(root, _origin("XY"), _origin("XZ", "occ-driven"))
    assert square["angle_degrees"] == pytest.approx(90.0) and square["faces_parallel"] is None and square["distance"] == pytest.approx(0.0, abs=1e-9)
    assert square["point_a"][1] == pytest.approx(30.0) and square["point_a"][2] == pytest.approx(0.0, abs=1e-9)  # on both planes


# --- An Origin item against a picked sub-shape --------------------------------------------------------------------------------------------


def test_the_origin_point_against_a_face_measures_as_a_vertex():
    part_id = _part()
    body_id = _box(part_id, x0=5.0, y0=5.0, size=10.0, height=10.0)
    top = _face(part_id, body_id, cylindrical=False, normal=(0.0, 0.0, 1.0))
    result = _ok(part_id, _origin("origin"), _sub(top))
    assert result["distance"] == pytest.approx(math.sqrt(5.0**2 + 5.0**2 + 10.0**2))  # the bounded face's nearest corner, as for a vertex
    assert list(result["body_volumes"].values()) == [pytest.approx(1000.0)]  # the face's Body still reports


def test_a_plane_against_a_planar_face_and_an_axis_against_a_cylinder():
    part_id = _part()
    body_id = _box(part_id, x0=5.0, y0=5.0, size=10.0, height=10.0)
    top = _face(part_id, body_id, cylindrical=False, normal=(0.0, 0.0, 1.0))
    gap = _ok(part_id, _origin("XY"), _sub(top))
    assert gap["faces_parallel"] is True and gap["normal_distance"] == pytest.approx(10.0)
    assert gap["distance"] == pytest.approx(10.0) and gap["point_b"][2] == pytest.approx(10.0)  # point_b on the face
    side = _ok(part_id, _origin("z"), _sub(top))  # Z crosses the top face's plane at (0, 0, 10), outside the face: still 90 degrees
    assert side["angle_degrees"] == pytest.approx(90.0)
    assert side["distance"] == pytest.approx(math.hypot(5.0, 5.0))  # to the face's nearest corner (5, 5, 10), not 0 at the crossing
    assert _close(side["point_a"], (0, 0, 10), 1e-5) and _close(side["point_b"], (5, 5, 10), 1e-5)

    cyl_part = _part()
    cyl_body = _cylinder(cyl_part, radius=3.0, height=10.0)
    wall = _face(cyl_part, cyl_body, cylindrical=True)
    coaxial = _ok(cyl_part, _sub(wall), _origin("z"))
    assert coaxial["axes_parallel"] is True and coaxial["axis_distance"] == pytest.approx(0.0, abs=1e-6)
    assert coaxial["distance"] == pytest.approx(3.0, abs=1e-6)  # to the wall, not its axis
    root = _assembly(cyl_part, translation=(40.0, 30.0, 5.0))
    apart = _ok(root, _origin("z"), _sub(wall, "occ-driven"))
    assert apart["axes_parallel"] is True and apart["axis_distance"] == pytest.approx(50.0)


def test_a_vertex_against_an_axis_and_a_body_against_a_plane():
    part_id = _part()
    body_id = _box(part_id, x0=5.0, y0=5.0, size=10.0, height=10.0)
    for index in range(8):
        vertex = {"body_id": body_id, "shape_type": "vertex", "index": index}
        point = _ok(part_id, _sub(vertex))["point"]
        result = _ok(part_id, _origin("x"), _sub(vertex))
        assert result["distance"] == pytest.approx(math.hypot(point[1], point[2]))
        assert _close(result["point_a"], (point[0], 0, 0))
    body = {"body_id": body_id, "shape_type": "body", "index": 0}
    result = _ok(part_id, _sub(body), _origin("YZ"))  # no simple reading: measured against a large stand-in plane
    assert result["distance"] == pytest.approx(5.0, abs=1e-6)


def test_a_picked_edge_or_face_stays_finite_against_an_origin_axis_or_plane():
    """Code review: an edge whose line crosses an Origin plane far from the edge is not at distance 0 from it."""
    driven = _part()
    body_id = _box(driven, x0=5.0, y0=5.0, size=10.0, height=10.0)
    upright = _straight_edge(driven, body_id, (0.0, 0.0, 1.0), through=(5.0, 5.0, 0.0))
    top = _face(driven, body_id, cylindrical=False, normal=(0.0, 0.0, 1.0))
    root = _assembly(driven, translation=(0.0, 0.0, 50.0))  # the box from z 50 to 60
    edge = _ok(root, _origin("XY"), _sub(upright, "occ-driven"))  # its line meets XY at (5, 5, 0); the edge starts 50 above
    assert edge["distance"] == pytest.approx(50.0) and edge["angle_degrees"] == pytest.approx(90.0)
    assert _close(edge["point_a"], (5, 5, 0), 1e-5) and _close(edge["point_b"], (5, 5, 50), 1e-5)
    face = _ok(root, _sub(top, "occ-driven"), _origin("XY"))  # point_a on the first ref, the face
    assert face["distance"] == pytest.approx(60.0) and face["point_a"][2] == pytest.approx(60.0) and face["point_b"][2] == pytest.approx(0.0, abs=1e-6)


def test_a_circle_edge_against_an_origin_axis_measures_from_its_centre():
    """Code review: a hole's edge measures from its centre (as `_measure_pair` does), not from its axis line."""
    cyl_part = _part()
    cyl_body = _cylinder(cyl_part, radius=3.0, height=10.0)
    rim = _circular_edge(cyl_part, cyl_body)
    centre_z = _ok(cyl_part, _sub(rim))["center"][2]  # 0 or 10, the bottom or the top rim
    root = _assembly(cyl_part, translation=(30.0, 0.0, 50.0))
    result = _ok(root, _origin("x"), _sub(rim, "occ-driven"))  # the centre (30, 0, 50 + centre_z); its axis line would meet X
    assert result["distance"] == pytest.approx(50.0 + centre_z)
    assert _close(result["point_a"], (30, 0, 0), 1e-6) and _close(result["point_b"], (30, 0, 50 + centre_z), 1e-6)
    assert result["angle_degrees"] == pytest.approx(90.0) and result["axes_parallel"] is False
    coaxial = _ok(cyl_part, _sub(rim), _origin("z"))  # the rim about the part's own Z axis (code review: its axis readings kept)
    assert coaxial["axes_parallel"] is True and coaxial["axis_distance"] == pytest.approx(0.0, abs=1e-6)
    assert coaxial["angle_degrees"] == pytest.approx(0.0, abs=1e-6) and coaxial["distance"] == pytest.approx(0.0, abs=1e-6)


# --- The request ----------------------------------------------------------------------------------------------------------------------


def test_exactly_one_of_subshape_ref_and_origin_item():
    part_id = _part()
    body_id = _box(part_id)
    both = {"occurrence_id": "", "origin_item": "x", "subshape_ref": {"body_id": body_id, "shape_type": "face", "index": 0}}
    for ref in (both, {"occurrence_id": ""}):
        response = _measure(part_id, ref)
        assert response.status_code == 422
        assert response.json()["detail"]["type"] == "invalid_measure_selection"
    assert _measure(part_id, _origin("w")).status_code == 422  # not an Origin item
    assert _measure(part_id, _origin("x", "no-such-occurrence")).json()["detail"]["type"] == "missing_reference"


def test_the_routes_sharing_the_ref_shape_answer_422_not_500_for_an_origin_item():
    """Code review: `face-owner-features` and `component-pattern-direction` take Measure's ref shape, now with `origin_item`."""
    part_id = _part()
    body_id = _box(part_id)
    for face in ({"occurrence_id": "", "origin_item": "XY"}, {"occurrence_id": ""}):
        response = client.post(f"/document/parts/{part_id}/face-owner-features", json={"faces": [face]})
        assert response.status_code == 422, response.text
        assert response.json()["detail"] == {"type": "invalid_measure_selection", "reason": "subshape_ref_required"}
    route = f"/document/parts/{part_id}/component-pattern-direction"
    assert client.post(route, json={"ref": _origin("y")}).json() == {"direction": [0.0, 1.0, 0.0]}  # an Origin axis has a direction
    for item in ("origin", "XZ"):
        response = client.post(route, json={"ref": _origin(item)})
        assert response.status_code == 422, response.text
        assert response.json()["detail"] == {"type": "invalid_direction_ref", "occurrence_id": "", "origin_item": item}
    face = client.post(route, json={"ref": _sub({"body_id": body_id, "shape_type": "face", "index": 0})})
    assert face.status_code == 422 and face.json()["detail"]["body_id"] == body_id  # a sub-shape's detail as before


def test_health_advertises_origin_measure():
    assert "origin.measure" in client.get("/health").json()["api_features"]
