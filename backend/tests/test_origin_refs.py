"""The origin references (O1, `docs/origin-scope.md` sections 4 and 12): `AxisRef` (an Origin axis, a Body edge, a cylindrical Body face or a
Sketch Line) in every axis field, `PointRef.fixed_point`, a mate's `axis_ref`, the Revolve `axis` with its transition field `axis_ref` and the
in-plane rule, `Part.hidden_origin_items` with the visibility PATCH's old and new fields, the native round trip (format version 2) and the
graph's `_axis_dependency`.

Each consumer is driven through its real route: Pattern (directions and axis), Surface and Move Face (direction), Move Body (rotation axis),
Revolve and Revolve surface (axis), create-plane THREE_POINTS, a Sketch origin and mates (point and axis). Geometry is checked from the mesh
bounding boxes, so a test fails if a reference resolves to the wrong line, not only if it is refused.
"""

import copy
import math

import pytest
from fastapi.testclient import TestClient

from app.document.graph import _axis_dependency, build_feature_graph
from app.document.models import (
    AxisRef,
    CreatePlaneFeature,
    Document,
    FixedAxis,
    FixedPoint,
    Mate,
    MateEntityRef,
    MateType,
    MoveBodyFeature,
    MoveFaceFeature,
    Part,
    PatternFeature,
    PatternType,
    PlaneType,
    PointRef,
    RevolveFeature,
    RevolveMode,
    RevolveSurfaceFeature,
    SketchFeature,
    SubShapeRef,
    SubShapeType,
    SurfaceFeature,
)
from app.document.native_format import SCHEMA_VERSION, NativeFormatError, export_native, import_native
from app.main import app
from app.sketch.models import SketchEntityRef, SketchEntityType
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})

_TOL = 1e-3


# --- Helpers ------------------------------------------------------------------------------------------------------------------------------


def _part() -> str:
    response = client.post("/document/parts", json={"name": "Origin refs"})
    assert response.status_code == 201
    return response.json()["id"]


def _sketch(part_id: str, plane: str = "XY", **extra) -> dict:
    response = client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": plane, **extra})
    assert response.status_code == 201, response.text
    return response.json()


def _point(sketch_id: str, x: float, y: float) -> dict:
    response = client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": x, "y": y})
    assert response.status_code == 201
    return response.json()


def _line(sketch_id: str, a: tuple[float, float], b: tuple[float, float]) -> dict:
    p0, p1 = _point(sketch_id, *a), _point(sketch_id, *b)
    response = client.post(f"/sketch/sketches/{sketch_id}/lines", json={"start_point_id": p0["id"], "end_point_id": p1["id"]})
    assert response.status_code == 201
    return response.json()


def _rectangle(sketch_id: str, x0: float, y0: float, x1: float, y1: float) -> None:
    corners = [_point(sketch_id, x, y) for x, y in ((x0, y0), (x1, y0), (x1, y1), (x0, y1))]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        assert client.post(f"/sketch/sketches/{sketch_id}/lines", json={"start_point_id": a["id"], "end_point_id": b["id"]}).status_code == 201


def _extrude(part_id: str, sketch_feature_id: str, depth: float) -> dict:
    response = client.post(
        f"/document/parts/{part_id}/extrude-features",
        json={"sketch_feature_id": sketch_feature_id, "extrude_type": "boss", "start_distance": 0.0, "end_distance": depth, "target_body_ids": []},
    )
    assert response.status_code == 201, response.text
    return response.json()


def _box(part_id: str, x0: float = 0.0, y0: float = 0.0, size: float = 10.0, height: float = 10.0) -> str:
    """A box on XY, `size` square from (x0, y0), `height` tall: returns its body id."""
    sketch = _sketch(part_id)
    _rectangle(sketch["sketch_id"], x0, y0, x0 + size, y0 + size)
    return _extrude(part_id, sketch["id"], height)["id"]


def _cylinder(part_id: str, radius: float = 3.0, height: float = 10.0) -> str:
    """A cylinder about the world Z axis (a circle at the XY origin, extruded): returns its body id."""
    sketch = _sketch(part_id)
    center = _point(sketch["sketch_id"], 0.0, 0.0)
    response = client.post(
        f"/sketch/sketches/{sketch['sketch_id']}/circles", json={"center_point_id": center["id"], "radius": radius, "angle": 0.0}
    )
    assert response.status_code == 201
    return _extrude(part_id, sketch["id"], height)["id"]


def _measure(part_id: str, body_id: str, shape_type: str, index: int) -> dict | None:
    response = client.post(
        f"/document/parts/{part_id}/measure", json={"refs": [{"body_id": body_id, "shape_type": shape_type, "index": index}]}
    )
    return response.json() if response.status_code == 200 else None


def _parallel(a, b) -> bool:
    return abs(abs(sum(x * y for x, y in zip(a, b))) - 1.0) < _TOL


def _straight_edge(part_id: str, body_id: str, direction, through=None) -> dict:
    """A straight edge of `body_id` along `direction` (either sense), optionally through the point `through`."""
    for index in range(24):
        result = _measure(part_id, body_id, "edge", index)
        if not result or result.get("axis") is None or result.get("radius") is not None:
            continue
        if not _parallel(result["axis"]["direction"], direction):
            continue
        if through is not None:
            origin, d = result["axis"]["origin"], result["axis"]["direction"]
            offset = [t - o for t, o in zip(through, origin)]
            along = sum(x * y for x, y in zip(offset, d))
            if math.dist(offset, [along * x for x in d]) > _TOL:
                continue
        return {"body_id": body_id, "shape_type": "edge", "index": index}
    raise AssertionError(f"no straight edge along {direction}")


def _circular_edge(part_id: str, body_id: str) -> dict:
    for index in range(12):
        result = _measure(part_id, body_id, "edge", index)
        if result and result.get("radius") is not None and result.get("axis") is not None:
            return {"body_id": body_id, "shape_type": "edge", "index": index}
    raise AssertionError("no circular edge")


def _face(part_id: str, body_id: str, *, cylindrical: bool, normal=None) -> dict:
    for index in range(12):
        result = _measure(part_id, body_id, "face", index)
        if not result:
            continue
        if cylindrical and result.get("axis") is not None and result.get("radius") is not None:
            return {"body_id": body_id, "shape_type": "face", "index": index}
        if not cylindrical and result.get("normal") is not None and (normal is None or _parallel(result["normal"], normal)):
            if normal is None or sum(x * y for x, y in zip(result["normal"], normal)) > 0:
                return {"body_id": body_id, "shape_type": "face", "index": index}
    raise AssertionError("no such face")


def _line_ref(sketch_id: str, entity_id: str, entity_type: str = "line") -> dict:
    return {"sketch_id": sketch_id, "entity_type": entity_type, "entity_id": entity_id}


def _axis(**kind) -> dict:
    return {"fixed_axis": None, "edge_ref": None, "face_ref": None, "sketch_line_ref": None, "sketch_3d_ref": None, **kind}


def _bbox(part_id: str, body_id: str) -> list[tuple[float, float]]:
    mesh = next(entry for entry in client.get(f"/document/parts/{part_id}/mesh").json() if entry["body_id"] == body_id)["mesh"]
    return [(min(v[i] for v in mesh["vertices"]), max(v[i] for v in mesh["vertices"])) for i in range(3)]


def _centre_xy(part_id: str, body_id: str) -> tuple[float, float]:
    box = _bbox(part_id, body_id)
    return (round((box[0][0] + box[0][1]) / 2, 2) + 0.0, round((box[1][0] + box[1][1]) / 2, 2) + 0.0)


def _body_ids(part_id: str) -> list[str]:
    return [entry["body_id"] for entry in client.get(f"/document/parts/{part_id}/mesh").json()]


def _detail(response) -> dict:
    assert response.status_code == 422, response.text
    return response.json()["detail"]


# --- AxisRef in each consumer ------------------------------------------------------------------------------------------------------------


@pytest.fixture
def scene() -> dict:
    """A box (the seed, from (20, 20), 10 square, 10 tall) and a cylinder about the world Z axis (r 3, 10 tall), with one reference of each
    kind along X, Y and Z: the box's edges, the cylinder's face and its circular edge, and Sketch Lines along X (on XY) and Z (on XZ)."""
    part_id = _part()
    box = _box(part_id, 20.0, 20.0)
    cylinder = _cylinder(part_id)
    xy = _sketch(part_id, "XY")
    x_line = _line(xy["sketch_id"], (0.0, -40.0), (10.0, -40.0))
    xz = _sketch(part_id, "XZ")
    z_line = _line(xz["sketch_id"], (0.0, 0.0), (0.0, 10.0))  # XZ's local y is world +Z, through the origin
    return {
        "part_id": part_id,
        "box": box,
        "cylinder": cylinder,
        "edge_x": _straight_edge(part_id, box, (1, 0, 0)),
        "edge_y": _straight_edge(part_id, box, (0, 1, 0)),
        "edge_z": _straight_edge(part_id, box, (0, 0, 1)),
        "circle_edge": _circular_edge(part_id, cylinder),
        "cylinder_face": _face(part_id, cylinder, cylindrical=True),
        "top_face": _face(part_id, box, cylindrical=False, normal=(0, 0, 1)),
        "x_line": _line_ref(xy["sketch_id"], x_line["id"]),
        "z_line": _line_ref(xz["sketch_id"], z_line["id"]),
        "z_point": _line_ref(xz["sketch_id"], z_line["start_point_id"], "point"),
    }


def _rectangular(s: dict, direction: dict):
    return client.post(
        f"/document/parts/{s['part_id']}/pattern-features",
        json={"source_body_ids": [s["box"]], "pattern_type": "rectangular", "direction_1": direction, "count_1": 2, "spacing_1": 20.0},
    )


def _shift(s: dict, before: list[str]) -> tuple[float, float, float]:
    new = [b for b in _body_ids(s["part_id"]) if b not in before]
    assert len(new) == 1
    seed, copy_ = _bbox(s["part_id"], s["box"]), _bbox(s["part_id"], new[0])
    return tuple(round(abs(copy_[i][0] - seed[i][0]), 2) + 0.0 for i in range(3))


@pytest.mark.parametrize(
    ("kind", "expected"),
    [("fixed", (20.0, 0.0, 0.0)), ("edge", (0.0, 20.0, 0.0)), ("face", (0.0, 0.0, 20.0)), ("sketch_line", (20.0, 0.0, 0.0))],
)
def test_rectangular_pattern_direction_takes_each_kind(scene, kind, expected):
    direction = {
        "fixed": _axis(fixed_axis="x"),
        "edge": _axis(edge_ref=scene["edge_y"]),
        "face": _axis(face_ref=scene["cylinder_face"]),  # new in O1: a cylinder's axis as a direction
        "sketch_line": _axis(sketch_line_ref=scene["x_line"]),
    }[kind]
    before = _body_ids(scene["part_id"])
    response = _rectangular(scene, direction)
    assert response.status_code == 201, response.text
    assert response.json()["direction_1"] == direction
    assert _shift(scene, before) == expected


_QUARTER_TURNS = {(25.0, 25.0), (-25.0, 25.0), (-25.0, -25.0), (25.0, -25.0)}


@pytest.mark.parametrize("kind", ["fixed", "edge", "face", "sketch_line"])
def test_circular_pattern_axis_takes_each_kind_and_turns_about_world_z(scene, kind):
    axis = {
        "fixed": _axis(fixed_axis="z"),  # new in O1: a circular pattern about an Origin axis
        "edge": _axis(edge_ref=scene["circle_edge"]),
        "face": _axis(face_ref=scene["cylinder_face"]),
        "sketch_line": _axis(sketch_line_ref=scene["z_line"]),
    }[kind]
    before = _body_ids(scene["part_id"])
    response = client.post(
        f"/document/parts/{scene['part_id']}/pattern-features",
        json={"source_body_ids": [scene["box"]], "pattern_type": "circular", "axis": axis, "count_angular": 4},
    )
    assert response.status_code == 201, response.text
    assert response.json()["axis"] == axis
    copies = [b for b in _body_ids(scene["part_id"]) if b not in before]
    assert {_centre_xy(scene["part_id"], b) for b in [scene["box"], *copies]} == _QUARTER_TURNS


@pytest.mark.parametrize("kind", ["fixed", "edge", "face", "sketch_line"])
def test_surface_direction_takes_each_kind(scene, kind):
    sketch = _sketch(scene["part_id"], "XY")
    _line(sketch["sketch_id"], (-60.0, 0.0), (-60.0, 10.0))
    direction = {
        "fixed": _axis(fixed_axis="z"),
        "edge": _axis(edge_ref=scene["edge_z"]),
        "face": _axis(face_ref=scene["cylinder_face"]),
        "sketch_line": _axis(sketch_line_ref=scene["z_line"]),
    }[kind]
    response = client.post(
        f"/document/parts/{scene['part_id']}/surface-features",
        json={"sketch_feature_id": sketch["id"], "start_distance": 0.0, "end_distance": 5.0, "direction_ref": direction},
    )
    assert response.status_code == 201, response.text
    assert response.json()["direction_ref"] == direction
    z_range = _bbox(scene["part_id"], response.json()["id"])[2]
    assert z_range[1] - z_range[0] == pytest.approx(5.0, abs=_TOL)  # along Z whichever kind named it


@pytest.mark.parametrize("kind", ["fixed", "edge", "face", "sketch_line"])
def test_move_face_direction_takes_each_kind(scene, kind):
    direction = {
        "fixed": _axis(fixed_axis="z"),
        "edge": _axis(edge_ref=scene["edge_z"]),
        "face": _axis(face_ref=scene["cylinder_face"]),
        "sketch_line": _axis(sketch_line_ref=scene["z_line"]),
    }[kind]
    response = client.post(
        f"/document/parts/{scene['part_id']}/move-face-features",
        json={"face_refs": [scene["top_face"]], "direction_ref": direction, "direction_distance": 2.0},
    )
    assert response.status_code == 201, response.text
    assert response.json()["direction_ref"] == direction
    z_range = _bbox(scene["part_id"], scene["box"])[2]
    assert z_range[1] - z_range[0] == pytest.approx(12.0, abs=_TOL) or z_range[1] - z_range[0] == pytest.approx(8.0, abs=_TOL)


@pytest.mark.parametrize("kind", ["fixed", "edge", "face", "sketch_line"])
def test_move_body_rotation_axis_takes_each_kind(scene, kind):
    axis = {
        "fixed": _axis(fixed_axis="z"),  # new in O1
        "edge": _axis(edge_ref=scene["circle_edge"]),
        "face": _axis(face_ref=scene["cylinder_face"]),
        "sketch_line": _axis(sketch_line_ref=scene["z_line"]),
    }[kind]
    response = client.post(
        f"/document/parts/{scene['part_id']}/move-body-features",
        json={"body_id": scene["box"], "rotation_axis": axis, "rotation_angle_degrees": 90.0},
    )
    assert response.status_code == 201, response.text
    assert response.json()["rotation_axis"] == axis
    assert _centre_xy(scene["part_id"], scene["box"]) in {(-25.0, 25.0), (25.0, -25.0)}


def test_an_axis_naming_two_kinds_or_none_is_422(scene):
    for bad in (_axis(fixed_axis="x", edge_ref=scene["edge_x"]), _axis()):
        assert _rectangular(scene, bad).status_code == 422
        response = client.post(
            f"/document/parts/{scene['part_id']}/move-body-features",
            json={"body_id": scene["box"], "rotation_axis": bad, "rotation_angle_degrees": 90.0},
        )
        assert response.status_code == 422
    wrong_slot = _axis(face_ref={**scene["edge_x"]})  # an edge in the face slot
    assert _rectangular(scene, wrong_slot).status_code == 422


# --- The kept error types ----------------------------------------------------------------------------------------------------------------


def test_the_kept_error_types(scene):
    # invalid_direction_ref: a direction's Sketch Line that is a Point.
    assert _detail(_rectangular(scene, _axis(sketch_line_ref=scene["z_point"])))["type"] == "invalid_direction_ref"
    # non_linear_edge: a direction along a circular edge.
    assert _detail(_rectangular(scene, _axis(edge_ref=scene["circle_edge"])))["type"] == "non_linear_edge"
    # non_cylindrical_face: a planar face, as a direction and as an axis.
    assert _detail(_rectangular(scene, _axis(face_ref=scene["top_face"])))["type"] == "non_cylindrical_face"

    def circular(axis):
        return client.post(
            f"/document/parts/{scene['part_id']}/pattern-features",
            json={"source_body_ids": [scene["box"]], "pattern_type": "circular", "axis": axis, "count_angular": 4},
        )

    assert _detail(circular(_axis(face_ref=scene["top_face"])))["type"] == "non_cylindrical_face"
    # invalid_axis_ref: an axis's Sketch Line that is a Point (it names the reference, as the Revolve error always did).
    detail = _detail(circular(_axis(sketch_line_ref=scene["z_point"])))
    assert detail["type"] == "invalid_axis_ref" and detail["entity_type"] == "point"


def test_an_elliptical_edge_is_unsupported_axis_edge():
    part_id = _part()
    sketch = _sketch(part_id)
    center = _point(sketch["sketch_id"], 0.0, 0.0)
    assert client.post(
        f"/sketch/sketches/{sketch['sketch_id']}/ellipses",
        json={"center_point_id": center["id"], "major_radius": 10.0, "angle": 0.0, "minor_radius": 5.0},
    ).status_code == 201
    body = _extrude(part_id, sketch["id"], 5.0)["id"]
    seed = _box(part_id, 30.0, 0.0)
    for index in range(8):
        result = _measure(part_id, body, "edge", index)
        if result and result.get("axis") is None and result.get("length", 0) > 20:
            break
    response = client.post(
        f"/document/parts/{part_id}/move-body-features",
        json={"body_id": seed, "rotation_axis": _axis(edge_ref={"body_id": body, "shape_type": "edge", "index": index}), "rotation_angle_degrees": 10.0},
    )
    assert _detail(response)["type"] == "unsupported_axis_edge"


# --- Revolve and Revolve surface ---------------------------------------------------------------------------------------------------------


@pytest.fixture
def revolve_scene() -> dict:
    """A profile on XZ, local (5..10, 1..10): world x -5..-10, z 1..10, plus a box (0..10 square, 10 tall), a cylinder about world Z and a
    Sketch Line along world Z in the profile's own Sketch."""
    part_id = _part()
    box = _box(part_id, 0.0, 0.0)
    cylinder = _cylinder(part_id, radius=2.0)
    profile = _sketch(part_id, "XZ")
    _rectangle(profile["sketch_id"], 5.0, 1.0, 10.0, 10.0)
    axis_line = _line(profile["sketch_id"], (0.0, 0.0), (0.0, 10.0))
    return {
        "part_id": part_id,
        "profile": profile,
        "axis_line": _line_ref(profile["sketch_id"], axis_line["id"]),
        "z_edge_in_plane": _straight_edge(part_id, box, (0, 0, 1), through=(10.0, 0.0, 0.0)),
        "z_edge_off_plane": _straight_edge(part_id, box, (0, 0, 1), through=(0.0, 10.0, 0.0)),
        "cylinder_face": _face(part_id, cylinder, cylindrical=True),
    }


def _revolve(s: dict, **axis_fields):
    return client.post(
        f"/document/parts/{s['part_id']}/revolve-features",
        json={"sketch_feature_id": s["profile"]["id"], "angle": 360.0, "mode": "boss", **axis_fields},
    )


def _ring_ok(s: dict, body_id: str, centre_x: float = 0.0) -> None:
    x_range, y_range, z_range = _bbox(s["part_id"], body_id)
    assert (x_range[0] + x_range[1]) / 2 == pytest.approx(centre_x, abs=0.05)
    assert (y_range[0] + y_range[1]) / 2 == pytest.approx(0.0, abs=0.05)
    assert z_range == pytest.approx((1.0, 10.0), abs=_TOL)


def test_a_revolve_about_the_z_axis_builds_with_no_sketch_line(revolve_scene):
    response = _revolve(revolve_scene, axis=_axis(fixed_axis="z"))
    assert response.status_code == 201, response.text
    body = response.json()
    assert body["axis"] == _axis(fixed_axis="z")
    assert "axis_ref" not in body  # the transition field is gone (O5a's cleanup)
    _ring_ok(revolve_scene, body["id"])
    assert _bbox(revolve_scene["part_id"], body["id"])[0] == pytest.approx((-10.0, 10.0), abs=0.05)


@pytest.mark.parametrize("kind", ["edge", "face", "sketch_line"])
def test_a_revolve_axis_of_each_other_kind(revolve_scene, kind):
    axis = {
        "edge": _axis(edge_ref=revolve_scene["z_edge_in_plane"]),
        "face": _axis(face_ref=revolve_scene["cylinder_face"]),
        "sketch_line": _axis(sketch_line_ref=revolve_scene["axis_line"]),
    }[kind]
    response = _revolve(revolve_scene, axis=axis)
    assert response.status_code == 201, response.text
    assert response.json()["axis"] == axis
    _ring_ok(revolve_scene, response.json()["id"], centre_x=10.0 if kind == "edge" else 0.0)


def test_a_revolve_given_only_the_old_axis_ref_is_422(revolve_scene):
    # O5a's cleanup (`docs/origin-scope.md` 4.2): `axis_ref` is no longer read, so a body with only it has no axis.
    response = _revolve(revolve_scene, axis_ref=revolve_scene["axis_line"])
    assert response.status_code == 422, response.text
    assert "`axis_ref` was removed" in response.text and "send `axis`" in response.text  # it says what replaced it
    assert _revolve(revolve_scene).status_code == 422
    # ...and next to an `axis` it is refused too, not quietly dropped
    assert _revolve(revolve_scene, axis=_axis(fixed_axis="z"), axis_ref=revolve_scene["axis_line"]).status_code == 422


def test_a_sketch_line_axis_is_answered_as_axis_only(revolve_scene):
    response = _revolve(revolve_scene, axis=_axis(sketch_line_ref=revolve_scene["axis_line"]))
    assert response.status_code == 201, response.text
    assert response.json()["axis"] == _axis(sketch_line_ref=revolve_scene["axis_line"])
    assert "axis_ref" not in response.json()


def test_a_revolve_update_given_no_axis_keeps_it_and_an_old_axis_ref_is_refused(revolve_scene):
    created = _revolve(revolve_scene, axis=_axis(fixed_axis="z")).json()
    url = f"/document/parts/{revolve_scene['part_id']}/revolve-features/{created['id']}"
    kept = client.patch(url, json={"angle": 180.0})
    assert kept.status_code == 200, kept.text
    assert kept.json()["axis"] == _axis(fixed_axis="z") and kept.json()["angle"] == 180.0
    refused = client.patch(url, json={"axis_ref": revolve_scene["axis_line"]})
    assert refused.status_code == 422 and "`axis_ref` was removed" in refused.text
    assert client.get(f"/document/parts/{revolve_scene['part_id']}/features").json()[-1]["axis"] == _axis(fixed_axis="z")  # nothing changed
    changed = client.patch(url, json={"axis": _axis(sketch_line_ref=revolve_scene["axis_line"])})
    assert changed.status_code == 200 and changed.json()["axis"] == _axis(sketch_line_ref=revolve_scene["axis_line"])
    back = client.patch(url, json={"axis": _axis(edge_ref=revolve_scene["z_edge_in_plane"])})
    assert back.status_code == 200 and back.json()["axis"] == _axis(edge_ref=revolve_scene["z_edge_in_plane"])


def test_a_revolve_axis_not_in_the_sketch_plane_is_refused(revolve_scene):
    # Y is the XZ plane's normal; the box's edge through (0, 10) is parallel to the plane but 10 mm off it.
    for axis in (_axis(fixed_axis="y"), _axis(edge_ref=revolve_scene["z_edge_off_plane"])):
        detail = _detail(_revolve(revolve_scene, axis=axis))
        assert detail == {"type": "invalid_axis_ref", "reason": "axis_not_in_sketch_plane"}
    created = _revolve(revolve_scene, axis=_axis(fixed_axis="z")).json()
    url = f"/document/parts/{revolve_scene['part_id']}/revolve-features/{created['id']}"
    assert _detail(client.patch(url, json={"axis": _axis(fixed_axis="y")}))["reason"] == "axis_not_in_sketch_plane"
    stored = next(f for f in client.get(f"/document/parts/{revolve_scene['part_id']}/features").json() if f["id"] == created["id"])
    assert stored["axis"] == _axis(fixed_axis="z")  # nothing changed


def test_a_sketch_line_from_another_sketch_must_lie_in_the_profile_plane(revolve_scene):
    """A Line from another Sketch is allowed when it lies in the profile's plane (XY's x axis is world X, in XZ) and refused when it does
    not (XY's y axis is world Y, the XZ plane's normal)."""
    other = _sketch(revolve_scene["part_id"], "XY")
    along_x = _line_ref(other["sketch_id"], _line(other["sketch_id"], (0.0, 0.0), (10.0, 0.0))["id"])
    along_y = _line_ref(other["sketch_id"], _line(other["sketch_id"], (0.0, 0.0), (0.0, 10.0))["id"])
    refused = _detail(_revolve(revolve_scene, axis=_axis(sketch_line_ref=along_y)))
    assert refused["type"] == "invalid_axis_ref" and refused["reason"] == "axis_not_in_sketch_plane"
    assert _revolve(revolve_scene, axis=_axis(sketch_line_ref=along_x)).status_code == 201


def test_a_revolve_surface_takes_axis_and_the_in_plane_rule(revolve_scene):
    part_id = revolve_scene["part_id"]
    chain = _sketch(part_id, "XZ")
    _line(chain["sketch_id"], (5.0, 1.0), (8.0, 10.0))
    url = f"/document/parts/{part_id}/revolve-surface-features"
    base = {"sketch_feature_id": chain["id"], "angle": 360.0}
    assert client.post(url, json=base).status_code == 422
    assert client.post(url, json={**base, "axis_ref": revolve_scene["axis_line"]}).status_code == 422  # the old field is not read
    assert _detail(client.post(url, json={**base, "axis": _axis(fixed_axis="y")}))["reason"] == "axis_not_in_sketch_plane"
    created = client.post(url, json={**base, "axis": _axis(fixed_axis="z")})
    assert created.status_code == 201, created.text
    assert created.json()["axis"] == _axis(fixed_axis="z") and "axis_ref" not in created.json()
    line = client.post(url, json={**base, "axis": _axis(sketch_line_ref=revolve_scene["axis_line"])})
    assert line.status_code == 201 and line.json()["axis"] == _axis(sketch_line_ref=revolve_scene["axis_line"])
    feature_url = f"{url}/{created.json()['id']}"
    assert client.patch(feature_url, json={"angle": 90.0}).json()["axis"] == _axis(fixed_axis="z")
    assert _detail(client.patch(feature_url, json={"axis": _axis(fixed_axis="y")}))["reason"] == "axis_not_in_sketch_plane"


def test_a_revolve_sketch_line_axis_that_is_not_a_line_keeps_its_error(revolve_scene):
    point = {**revolve_scene["axis_line"], "entity_type": "point"}
    detail = _detail(_revolve(revolve_scene, axis=_axis(sketch_line_ref=point)))
    assert detail["type"] == "invalid_axis_ref" and detail["sketch_id"] == point["sketch_id"]


def test_a_revolve_surface_refuses_a_stale_axis_ref_too_and_tolerates_a_null_one(revolve_scene):
    part_id = revolve_scene["part_id"]
    chain = _sketch(part_id, "XZ")
    _line(chain["sketch_id"], (5.0, 1.0), (8.0, 10.0))
    url = f"/document/parts/{part_id}/revolve-surface-features"
    base = {"sketch_feature_id": chain["id"], "angle": 360.0, "axis": _axis(fixed_axis="z")}
    refused = client.post(url, json={**base, "axis_ref": revolve_scene["axis_line"]})
    assert refused.status_code == 422 and "`axis_ref` was removed" in refused.text
    created = client.post(url, json={**base, "axis_ref": None})  # an older build's empty field: nothing to ignore
    assert created.status_code == 201, created.text
    feature_url = f"{url}/{created.json()['id']}"
    stale = client.patch(feature_url, json={"axis_ref": revolve_scene["axis_line"]})
    assert stale.status_code == 422 and "`axis_ref` was removed" in stale.text
    assert client.patch(feature_url, json={"angle": 90.0, "axis_ref": None}).status_code == 200


# --- PointRef.fixed_point ----------------------------------------------------------------------------------------------------------------


def test_a_three_point_plane_through_the_origin():
    part_id = _part()
    sketch = _sketch(part_id, "XZ")
    a, b = _point(sketch["sketch_id"], 10.0, 0.0), _point(sketch["sketch_id"], 0.0, 10.0)
    response = client.post(
        f"/document/parts/{part_id}/create-plane-features",
        json={
            "plane_type": "three_points",
            "point_refs": [
                {"fixed_point": "origin"},
                {"sketch_point_ref": _line_ref(sketch["sketch_id"], a["id"], "point")},
                {"sketch_point_ref": _line_ref(sketch["sketch_id"], b["id"], "point")},
            ],
        },
    )
    assert response.status_code == 201, response.text
    body = response.json()
    assert body["point_refs"][0] == {"vertex_ref": None, "sketch_point_ref": None, "fixed_point": "origin", "sketch_3d_ref": None}
    assert _parallel(body["normal"], (0, 1, 0))
    assert abs(body["origin"][1]) < _TOL  # the plane is XZ itself


def test_a_point_ref_naming_two_kinds_or_none_is_422():
    part_id = _part()
    sketch = _sketch(part_id, "XY")
    a = _point(sketch["sketch_id"], 10.0, 0.0)
    both = {"fixed_point": "origin", "sketch_point_ref": _line_ref(sketch["sketch_id"], a["id"], "point")}
    for bad in (both, {}):
        response = client.post(
            f"/document/parts/{part_id}/create-plane-features",
            json={"plane_type": "three_points", "point_refs": [bad, {"fixed_point": "origin"}, {"fixed_point": "origin"}]},
        )
        assert response.status_code == 422
    assert client.post(
        f"/document/parts/{part_id}/create-plane-features",
        json={"plane_type": "three_points", "point_refs": [{"fixed_point": "centre"}] * 3},
    ).status_code == 422


def test_a_sketch_origin_at_the_part_origin_is_its_projection():
    part_id = _part()
    plane = client.post(
        f"/document/parts/{part_id}/create-plane-features",
        json={"plane_type": "offset_face", "face_refs": [{"fixed_plane": "XY"}], "offset": 7.0},
    )
    assert plane.status_code == 201, plane.text
    sketch = _sketch(part_id, None, plane_feature_id=plane.json()["id"])
    response = client.patch(
        f"/document/parts/{part_id}/features/{sketch['id']}/sketch-origin", json={"origin": {"point_ref": {"fixed_point": "origin"}}}
    )
    assert response.status_code == 200, response.text
    assert response.json()["origin"]["point_ref"]["fixed_point"] == "origin"
    assert response.json()["resolved_frame_origin"] == pytest.approx((0.0, 0.0, 7.0), abs=_TOL)
    both = {"point_ref": {"fixed_point": "origin", "vertex_ref": {"body_id": "x", "shape_type": "vertex", "index": 0}}}
    assert client.patch(f"/document/parts/{part_id}/features/{sketch['id']}/sketch-origin", json={"origin": both}).status_code == 422


# --- Mates -------------------------------------------------------------------------------------------------------------------------------


def _assembly(driven_part_id: str, translation=(40.0, 30.0, 5.0), rotation_angle_degrees: float = 0.0) -> str:
    """A root Part placing `driven_part_id` once (`occ-driven`, not grounded) at `translation`, turned about +Z by
    `rotation_angle_degrees` (test_measure_origin.py)."""
    root_id = _part()
    root = client.get("/document/export/native", params={"part_id": root_id}).json()
    driven = client.get("/document/export/native", params={"part_id": driven_part_id}).json()
    root_part = root["document"]["parts"][0]
    root_part["occurrences"] = [
        {
            "id": "occ-driven",
            "external_ref": f"parts/{driven_part_id}.didsa",
            "resolved_part_id": driven_part_id,
            "name_override": None,
            "transform": {"translation": list(translation), "rotation_axis": [0.0, 0.0, 1.0], "rotation_angle_degrees": rotation_angle_degrees},
            "suppressed": False,
            "hidden": False,
        }
    ]
    payload = {
        "schema_version": SCHEMA_VERSION,
        "document": {"id": "origin-mates", "root_part_id": root_id, "parts": [root_part, driven["document"]["parts"][0]]},
        "sketches": [*root["sketches"], *driven["sketches"]],
    }
    assert client.post("/document/import/native", json=payload).status_code == 200
    return root_id


def _mate(root_id: str, mate_type: str, driven: dict, fixed: dict):
    return client.post(
        f"/document/parts/{root_id}/mates",
        json={"type": mate_type, "references": [{"occurrence_id": "occ-driven", **driven}, {"occurrence_id": "", **fixed}]},
    )


def _solved_translation(root_id: str) -> list[float]:
    response = client.post(f"/document/parts/{root_id}/occurrences/occ-driven/solve")
    assert response.status_code == 200, response.text
    return response.json()["transform"]["translation"]


def test_a_mate_to_the_origin_point():
    driven_id = _part()
    box = _box(driven_id)
    corner = next(
        i for i in range(8) if (_measure(driven_id, box, "vertex", i) or {}).get("point") == pytest.approx((0.0, 0.0, 0.0), abs=_TOL)
    )
    root_id = _assembly(driven_id)
    response = _mate(
        root_id, "coincident", {"subshape_ref": {"body_id": box, "shape_type": "vertex", "index": corner}}, {"point_ref": {"fixed_point": "origin"}}
    )
    assert response.status_code == 201, response.text
    assert response.json()["references"][1]["point_ref"]["fixed_point"] == "origin"
    assert _solved_translation(root_id) == pytest.approx([0.0, 0.0, 0.0], abs=_TOL)


def test_a_concentric_mate_to_an_origin_axis():
    driven_id = _part()
    cylinder = _cylinder(driven_id)
    face = _face(driven_id, cylinder, cylindrical=True)
    root_id = _assembly(driven_id)
    response = _mate(root_id, "concentric", {"subshape_ref": face}, {"axis_ref": _axis(fixed_axis="z")})
    assert response.status_code == 201, response.text
    assert response.json()["references"][1]["axis_ref"] == _axis(fixed_axis="z")
    translation = _solved_translation(root_id)
    assert translation[:2] == pytest.approx([0.0, 0.0], abs=_TOL)  # the cylinder's axis is now the world Z axis


def test_a_mate_reference_naming_an_axis_and_another_kind_or_a_bad_point_is_422():
    driven_id = _part()
    cylinder = _cylinder(driven_id)
    face = _face(driven_id, cylinder, cylindrical=True)
    root_id = _assembly(driven_id)
    assert _mate(root_id, "concentric", {"subshape_ref": face}, {"axis_ref": _axis(), "plane_ref": {"fixed_plane": "XY"}}).status_code == 422
    assert _mate(root_id, "concentric", {"subshape_ref": face}, {"axis_ref": _axis(fixed_axis="z", face_ref=face)}).status_code == 422
    two_points = {"point_ref": {"fixed_point": "origin", "vertex_ref": {"body_id": cylinder, "shape_type": "vertex", "index": 0}}}
    assert _mate(root_id, "coincident", {"subshape_ref": face}, two_points).status_code == 422


# --- Visibility ----------------------------------------------------------------------------------------------------------------------------


def _visibility(part_id: str, **body):
    return client.patch(f"/document/parts/{part_id}/visibility", json=body)


def test_visibility_takes_origin_item_ids_in_the_origin_order():
    part_id = _part()
    response = _visibility(part_id, hidden=True, origin_item_ids=["YZ", "origin", "z"])
    assert response.status_code == 200, response.text
    assert response.json() == {
        "hidden_feature_ids": [],
        "hidden_body_ids": [],
        "hidden_origin_items": ["origin", "z", "YZ"],
    }
    part = client.get(f"/document/parts/{part_id}").json()
    assert part["hidden_origin_items"] == ["origin", "z", "YZ"]
    shown = _visibility(part_id, hidden=False, origin_item_ids=["origin"]).json()
    assert shown["hidden_origin_items"] == ["z", "YZ"]
    assert _visibility(part_id, hidden=True, origin_item_ids=["w"]).status_code == 422
    assert _visibility(part_id, hidden=True, origin_item_ids=[]).status_code == 422


def test_visibility_no_longer_takes_the_old_plane_fields():
    # O5a's cleanup (`docs/origin-scope.md` 4.2): `reference_planes` / `reference_plane_ids` are not read and the answers do not carry
    # `hidden_reference_planes` / `reference_planes_hidden`; only `origin_item_ids` names planes now.
    part_id = _part()
    # (a 422 that names the field, alone or next to a real target, not a 200 that quietly ignores it)
    assert _visibility(part_id, hidden=True, reference_planes=True).status_code == 422
    assert _visibility(part_id, hidden=True, reference_plane_ids=["XZ"]).status_code == 422
    refused = _visibility(part_id, hidden=True, reference_planes=True, origin_item_ids=["x"])
    assert refused.status_code == 422 and "`reference_planes` was removed" in refused.text
    assert client.get(f"/document/parts/{part_id}").json()["hidden_origin_items"] == []  # nothing changed
    # a field that says nothing (what a build before the cleanup sent on every request) is tolerated
    tolerated = _visibility(part_id, hidden=True, reference_planes=False, reference_plane_ids=[], origin_item_ids=["x"])
    assert tolerated.status_code == 200 and tolerated.json()["hidden_origin_items"] == ["x"]
    assert _visibility(part_id, hidden=False, reference_planes=False, origin_item_ids=["x"]).json()["hidden_origin_items"] == []
    response = _visibility(part_id, hidden=True, origin_item_ids=["x", "XY", "XZ", "YZ"])
    assert response.json()["hidden_origin_items"] == ["x", "XY", "XZ", "YZ"]
    assert "reference_planes_hidden" not in response.json() and "hidden_reference_planes" not in response.json()
    response = _visibility(part_id, hidden=False, origin_item_ids=["x", "XZ"])
    assert response.json()["hidden_origin_items"] == ["XY", "YZ"]
    exported = client.get("/document/export/native", params={"part_id": part_id}).json()
    assert exported["document"]["parts"][0]["hidden_origin_items"] == ["XY", "YZ"]


# --- Native round trip (version 2) -------------------------------------------------------------------------------------------------------


def _edge(index: int) -> SubShapeRef:
    return SubShapeRef(body_id="body-1", shape_type=SubShapeType.EDGE, index=index)


def _face_ref(index: int) -> SubShapeRef:
    return SubShapeRef(body_id="body-1", shape_type=SubShapeType.FACE, index=index)


_LINE = SketchEntityRef(sketch_id="sketch-1", entity_type=SketchEntityType.LINE, entity_id="line-1")


def test_every_changed_field_survives_the_native_round_trip():
    part = Part(id="part-1", name="Round trip")
    part.features = [
        SketchFeature(id="sf-1", sketch_id="sketch-1"),
        PatternFeature(
            id="pattern-1",
            source_body_ids=["body-1"],
            direction_1=AxisRef(fixed_axis=FixedAxis.X),
            direction_2=AxisRef(face_ref=_face_ref(2)),
            axis=AxisRef(edge_ref=_edge(3)),
        ),
        SurfaceFeature(id="surface-1", sketch_feature_id="sf-1", start_distance=0.0, end_distance=1.0, direction_ref=AxisRef(sketch_line_ref=_LINE)),
        MoveFaceFeature(id="move-face-1", face_refs=[_face_ref(1)], direction_ref=AxisRef(face_ref=_face_ref(4)), direction_distance=2.0),
        MoveBodyFeature(id="move-body-1", body_id="body-1", rotation_axis=AxisRef(fixed_axis=FixedAxis.Z), rotation_angle_degrees=30.0),
        RevolveFeature(id="revolve-1", sketch_feature_id="sf-1", axis=AxisRef(fixed_axis=FixedAxis.Y), angle=90.0, mode=RevolveMode.BOSS),
        RevolveSurfaceFeature(id="revolve-surface-1", sketch_feature_id="sf-1", axis=AxisRef(edge_ref=_edge(5)), angle=45.0),
        CreatePlaneFeature(
            id="plane-1",
            plane_type=PlaneType.THREE_POINTS,
            point_refs=[
                PointRef(fixed_point=FixedPoint.ORIGIN),
                PointRef(vertex_ref=SubShapeRef(body_id="body-1", shape_type=SubShapeType.VERTEX, index=0)),
                PointRef(sketch_point_ref=SketchEntityRef(sketch_id="sketch-1", entity_type=SketchEntityType.POINT, entity_id="p-1")),
            ],
        ),
    ]
    part.mates = [
        Mate(
            id="mate-1",
            type=MateType.CONCENTRIC,
            references=[
                MateEntityRef(occurrence_id="occ-1", axis_ref=AxisRef(sketch_line_ref=_LINE)),
                MateEntityRef(occurrence_id="", point_ref=PointRef(fixed_point=FixedPoint.ORIGIN)),
            ],
        )
    ]
    part.hidden_origin_items = {"YZ", "origin", "y"}
    document = Document(id="doc-1")
    document.parts[part.id] = part
    exported = export_native(document, {})
    assert exported["schema_version"] == SCHEMA_VERSION == 2
    part_data = exported["document"]["parts"][0]
    assert part_data["hidden_origin_items"] == ["origin", "y", "YZ"]
    assert "hidden_reference_planes" not in part_data and "reference_planes_hidden" not in part_data
    revolve_data = next(f for f in part_data["features"] if f["id"] == "revolve-1")
    assert "axis_ref" not in revolve_data
    assert revolve_data["axis"] == {"fixed_axis": "y", "edge_ref": None, "face_ref": None, "sketch_line_ref": None}

    imported, _sketches = import_native(copy.deepcopy(exported))
    round_tripped = imported.parts["part-1"]
    for original, read in zip(part.features, round_tripped.features):
        assert read == original
    assert [m.references for m in round_tripped.mates] == [m.references for m in part.mates]
    assert round_tripped.hidden_origin_items == part.hidden_origin_items


def test_version_1_and_a_revolve_without_axis_are_refused():
    document = Document(id="doc-1")
    document.parts["part-1"] = Part(id="part-1", name="P")
    exported = export_native(document, {})
    with pytest.raises(NativeFormatError, match="schema_version"):
        import_native({**exported, "schema_version": 1})
    old_revolve = {"type": "revolve", "id": "r", "sketch_feature_id": "s", "axis_ref": {"sketch_id": "s", "entity_type": "line", "entity_id": "l"}, "angle": 90.0, "mode": "boss"}
    exported["document"]["parts"][0]["features"] = [old_revolve]
    with pytest.raises(NativeFormatError):
        import_native(exported)


def test_an_unknown_fixed_point_or_fixed_axis_in_a_file_is_a_format_error():
    """Not a bare ValueError: the import route answers `NativeFormatError` with a 422, anything else with a 500."""
    document = Document(id="doc-1")
    document.parts["part-1"] = Part(id="part-1", name="P")
    exported = export_native(document, {})
    revolve = {"type": "revolve", "id": "r", "sketch_feature_id": "s", "angle": 90.0, "mode": "boss",
               "axis": {"fixed_axis": "w", "edge_ref": None, "face_ref": None, "sketch_line_ref": None}}
    exported["document"]["parts"][0]["features"] = [revolve]
    with pytest.raises(NativeFormatError, match="fixed_axis"):
        import_native(copy.deepcopy(exported))
    exported["document"]["parts"][0]["features"] = []
    exported["document"]["parts"][0]["mates"] = [{"id": "m", "type": "coincident", "references": [
        {"occurrence_id": "", "point_ref": {"fixed_point": "centre"}}, {"occurrence_id": "o", "point_ref": {"fixed_point": "origin"}}]}]
    with pytest.raises(NativeFormatError, match="fixed_point"):
        import_native(exported)


# --- Graph -------------------------------------------------------------------------------------------------------------------------------


def test_axis_dependency_of_each_kind():
    part = Part(id="p", name="P")
    sketch_feature = SketchFeature(id="sf-line", sketch_id="sketch-1")
    part.features = [sketch_feature]
    assert _axis_dependency(part, None) is None
    assert _axis_dependency(part, AxisRef(fixed_axis=FixedAxis.Z)) is None
    assert _axis_dependency(part, AxisRef(edge_ref=_edge(0))) == "body-1"
    assert _axis_dependency(part, AxisRef(face_ref=_face_ref(0))) == "body-1"
    assert _axis_dependency(part, AxisRef(sketch_line_ref=_LINE)) == "sf-line"


def test_a_revolve_about_an_origin_axis_depends_only_on_its_profile():
    part = Part(id="p", name="P")
    part.features = [
        SketchFeature(id="sf-profile", sketch_id="sketch-profile"),
        SketchFeature(id="sf-line", sketch_id="sketch-1"),
        RevolveFeature(id="rev-fixed", sketch_feature_id="sf-profile", axis=AxisRef(fixed_axis=FixedAxis.Z), angle=90.0, mode=RevolveMode.BOSS),
        RevolveFeature(id="rev-line", sketch_feature_id="sf-profile", axis=AxisRef(sketch_line_ref=_LINE), angle=90.0, mode=RevolveMode.BOSS),
    ]
    nodes = {n.id: set(n.depends_on) for n in build_feature_graph(part)}
    assert nodes["rev-fixed"] == {"sf-profile"}
    assert nodes["rev-line"] == {"sf-profile", "sf-line"}


def test_health_advertises_origin_references():
    assert "origin.references" in client.get("/health").json()["api_features"]
