"""The sketch's part origin and world axis lines (docs/origin-scope.md section 5, session O2).

Every sketch's pinned origin Point sits at the part origin projected onto its plane (D4); every world axis parallel to the plane (D6) is a locked
construction Line from the origin Point to a pinned tip. The frame (`SketchFeature.origin`, Pick origin, flip, turns) is unchanged: free geometry keeps
its local coordinates and moves with it, while what is tied to the origin or an axis Line follows the part origin. The refresh runs from the features
listing, so these tests read a sketch after `_feature` (or a route that returns the feature) has run it. Needs a real pythonocc-core environment.
"""

import json

import pytest

from app.document.models import ResolvedPlane
from app.document.native_format import export_native, import_native
from app.document.router import _resolved_sketch_basis, get_part_or_404
from app.document.sketch_part_origin import AXIS_LINE_LENGTH, AXIS_NOT_PARALLEL, place_part_origin
from app.document.store import get_document
from app.sketch import numbering
from app.sketch.models import Line
from app.sketch.store import all_sketches
from tests.test_reference_identity import _feature, _json, _polygon_extrude, client
from tests.test_reference_follows_upstream_topology_change import _vertex_positions
from tests.test_sketch_origin import _orient, _plane_on_face, _set_origin, _top_face_index, _vertex_origin

TOL = 1e-6


def _close(a, b, tol=TOL) -> bool:
    return all(abs(x - y) <= tol for x, y in zip(a, b))


def _part() -> str:
    return _json(client.post("/document/parts", json={"name": "P"}))["id"]


def _sketch_on(part_id: str, **body) -> dict:
    """A SketchFeature, listed once so the refresh has run."""
    feature = _json(client.post(f"/document/parts/{part_id}/features/sketch", json=body))
    return _feature(part_id, feature["id"])


def _sketch(feature: dict):
    return all_sketches()[feature["sketch_id"]]


def _get(feature: dict) -> dict:
    return _json(client.get(f"/sketch/sketches/{feature['sketch_id']}"))


def _xy(sketch, point_id) -> tuple[float, float]:
    point = sketch.points[point_id]
    return (point.x, point.y)


def _basis(part_id: str, feature: dict) -> ResolvedPlane:
    part = get_part_or_404(part_id)
    return _resolved_sketch_basis(part, part.get_feature(feature["id"]))


def _world(basis: ResolvedPlane, uv) -> tuple[float, float, float]:
    u, v = uv
    return tuple(o + u * x + v * y for o, x, y in zip(basis.origin, basis.x_axis, basis.y_axis))


def _tip_direction(basis: ResolvedPlane, sketch, axis: str) -> tuple[float, float, float]:
    line = sketch.entities[sketch.world_axis_lines[axis]]
    a = _world(basis, _xy(sketch, line.start_point_id))
    b = _world(basis, _xy(sketch, line.end_point_id))
    return tuple((q - p) / AXIS_LINE_LENGTH for p, q in zip(a, b))


def _point(feature: dict, x: float, y: float) -> str:
    return _json(client.post(f"/sketch/sketches/{feature['sketch_id']}/points", json={"x": x, "y": y}))["id"]


def _line(feature: dict, a: str, b: str, **extra) -> str:
    return _json(client.post(f"/sketch/sketches/{feature['sketch_id']}/lines", json={"start_point_id": a, "end_point_id": b, **extra}))["id"]


def _constraint(feature: dict, body: dict, expect: int = 201):
    response = client.post(f"/sketch/sketches/{feature['sketch_id']}/constraints", json=body)
    assert response.status_code == expect, (response.status_code, response.text[:400])
    return response.json()


def _offset_box() -> tuple[str, dict, dict]:
    """A 10 mm box whose XY footprint is (5..15, 5..15), 10 mm tall: none of its corners is at the part origin."""
    part_id, sketch, extrude, _ = _polygon_extrude([(5, 5), (15, 5), (15, 15), (5, 15)])
    return part_id, sketch, extrude


def user_lines(sketch_id: str) -> list[dict]:
    """`GET .../lines` without the world axis lines: for older tests that count or index a sketch's own lines."""
    axis_lines = all_sketches()[sketch_id].world_axis_line_ids
    return [line for line in _json(client.get(f"/sketch/sketches/{sketch_id}/lines")) if line["id"] not in axis_lines]


def user_points(sketch_id: str) -> list[dict]:
    """`GET .../points` without the origin Point and the axis tips: for older tests that move every Point."""
    origin_geometry = all_sketches()[sketch_id].origin_geometry_point_ids
    return [point for point in _json(client.get(f"/sketch/sketches/{sketch_id}/points")) if point["id"] not in origin_geometry]


# --- the fixed planes ----------------------------------------------------------------------------------------------------------------


def test_a_sketch_on_xy_has_its_origin_at_zero_and_an_x_and_a_y_line():
    part_id = _part()
    feature = _sketch_on(part_id, plane="XY")
    sketch = _sketch(feature)
    assert _xy(sketch, sketch.origin_point_id) == (0.0, 0.0)
    assert list(sketch.world_axis_lines) == ["x", "y"]
    for axis, tip in (("x", (AXIS_LINE_LENGTH, 0.0)), ("y", (0.0, AXIS_LINE_LENGTH))):
        line = sketch.entities[sketch.world_axis_lines[axis]]
        assert isinstance(line, Line) and line.construction
        assert line.start_point_id == sketch.origin_point_id
        assert _close(_xy(sketch, line.end_point_id), tip)
    body = _get(feature)
    assert body["world_axis_lines"] == sketch.world_axis_lines
    assert not feature["has_lost_reference"]


@pytest.mark.parametrize("plane, axes", [("XZ", ["x", "z"]), ("YZ", ["y", "z"])])
def test_a_sketch_on_xz_or_yz_has_the_two_axes_of_its_plane_along_them(plane, axes):
    part_id = _part()
    feature = _sketch_on(part_id, plane=plane)
    sketch = _sketch(feature)
    assert _xy(sketch, sketch.origin_point_id) == (0.0, 0.0)
    assert list(sketch.world_axis_lines) == axes
    basis = _basis(part_id, feature)
    unit = {"x": (1, 0, 0), "y": (0, 1, 0), "z": (0, 0, 1)}
    for axis in axes:
        assert _close(_tip_direction(basis, sketch, axis), unit[axis])


def test_an_offset_plane_projects_the_origin_and_keeps_both_lines():
    part_id = _part()
    plane = _json(
        client.post(f"/document/parts/{part_id}/create-plane-features", json={"plane_type": "offset_face", "face_refs": [{"fixed_plane": "XY"}], "offset": 7.0})
    )
    feature = _sketch_on(part_id, plane_feature_id=plane["id"])
    sketch = _sketch(feature)
    basis = _basis(part_id, feature)
    assert _close(_world(basis, _xy(sketch, sketch.origin_point_id)), (0.0, 0.0, 7.0))
    assert list(sketch.world_axis_lines) == ["x", "y"]
    assert _close(_tip_direction(basis, sketch, "x"), (1, 0, 0))
    assert _close(_tip_direction(basis, sketch, "y"), (0, 1, 0))


def test_a_sketch_on_a_box_top_face_has_the_projected_origin_and_both_lines():
    part_id, _, extrude = _offset_box()
    plane = _plane_on_face(part_id, extrude["id"], _top_face_index(part_id, extrude["id"]))
    feature = _sketch_on(part_id, plane_feature_id=plane["id"])
    sketch = _sketch(feature)
    basis = _basis(part_id, feature)
    assert _close(_world(basis, _xy(sketch, sketch.origin_point_id)), (0.0, 0.0, 10.0))
    assert sorted(sketch.world_axis_lines) == ["x", "y"]
    for axis, unit in (("x", (1, 0, 0)), ("y", (0, 1, 0))):
        assert _close(_tip_direction(basis, sketch, axis), unit)


def _three_point_plane(part_id: str, body_id: str, corners) -> dict:
    positions = _vertex_positions(part_id, body_id)
    refs = [{"vertex_ref": {"body_id": body_id, "shape_type": "vertex", "index": next(i for i, p in positions.items() if p == c)}} for c in corners]
    return _json(client.post(f"/document/parts/{part_id}/create-plane-features", json={"plane_type": "three_points", "point_refs": refs}))


def test_a_plane_tilted_about_x_has_only_the_x_line():
    part_id, _, extrude = _offset_box()
    # (5, 5, 0), (15, 5, 0) and (15, 15, 10): the plane contains the X direction and is tilted 45 degrees about it.
    plane = _three_point_plane(part_id, extrude["id"], [(5.0, 5.0, 0.0), (15.0, 5.0, 0.0), (15.0, 15.0, 10.0)])
    feature = _sketch_on(part_id, plane_feature_id=plane["id"])
    sketch = _sketch(feature)
    basis = _basis(part_id, feature)
    assert list(sketch.world_axis_lines) == ["x"]
    direction = _tip_direction(basis, sketch, "x")
    assert _close([abs(c) for c in direction], (1, 0, 0))
    origin_world = _world(basis, _xy(sketch, sketch.origin_point_id))
    # The foot of the perpendicular from (0, 0, 0) onto the plane: the plane is y - z = 5 (through (5, 5, 0)), normal (0, 1, -1)/sqrt(2).
    assert _close(origin_world, (0.0, 2.5, -2.5))


def test_a_plane_tilted_to_every_axis_has_no_line():
    part_id, _, extrude = _offset_box()
    plane = _three_point_plane(part_id, extrude["id"], [(15.0, 5.0, 0.0), (5.0, 15.0, 0.0), (5.0, 5.0, 10.0)])
    feature = _sketch_on(part_id, plane_feature_id=plane["id"])
    sketch = _sketch(feature)
    assert sketch.world_axis_lines == {}
    assert _get(feature)["world_axis_lines"] == {}
    assert not feature["has_lost_reference"]


# --- a face sketch whose frame is at a corner ---------------------------------------------------------------------------------------


def _corner_sketch():
    part_id, _, extrude = _offset_box()
    plane = _plane_on_face(part_id, extrude["id"], _top_face_index(part_id, extrude["id"]))
    feature = _sketch_on(part_id, plane_feature_id=plane["id"], origin="auto")
    return part_id, extrude, feature


def test_a_face_sketch_with_its_frame_at_a_corner_puts_the_origin_where_the_part_origin_projects():
    part_id, _, feature = _corner_sketch()
    assert feature["resolved_origin"] is not None and not _close(feature["resolved_origin"], (0.0, 0.0, 10.0))
    sketch = _sketch(feature)
    basis = _basis(part_id, feature)
    assert _close(basis.origin, feature["resolved_origin"])
    uv = _xy(sketch, sketch.origin_point_id)
    assert not _close(uv, (0.0, 0.0)), "the frame is at the corner, not at the origin"
    assert _close(_world(basis, uv), (0.0, 0.0, 10.0))


def test_a_line_tied_to_the_origin_stays_on_the_part_origin_while_free_geometry_moves_with_the_frame():
    part_id, extrude, feature = _corner_sketch()
    sketch = _sketch(feature)
    origin_id = sketch.origin_point_id
    start = _point(feature, 1.0, 1.0)
    end = _point(feature, 4.0, 3.0)
    tied = _line(feature, start, end)
    _constraint(feature, {"type": "coincident", "point_a_id": start, "point_b_id": origin_id})
    free_a = _point(feature, 2.0, 7.0)
    free_b = _point(feature, 6.0, 8.0)
    _line(feature, free_a, free_b)
    _json(client.post(f"/sketch/sketches/{feature['sketch_id']}/solve", json={}))
    free_local = (_xy(sketch, free_a), _xy(sketch, free_b))

    def check(label):
        listed = _feature(part_id, feature["id"])
        assert not listed["has_lost_reference"], label
        basis = _basis(part_id, feature)
        assert _close(_world(basis, _xy(sketch, origin_id)), (0.0, 0.0, 10.0)), label
        assert _close(_world(basis, _xy(sketch, start)), (0.0, 0.0, 10.0), 1e-5), label
        assert (_xy(sketch, free_a), _xy(sketch, free_b)) == free_local, label
        assert sketch.entities[tied].start_point_id == start

    check("after the create")
    _set_origin(part_id, feature["id"], _vertex_origin(part_id, extrude["id"], (15.0, 15.0, 10.0)))
    check("after Pick origin")
    _orient(feature, True, 0)
    check("after a flip")
    _orient(feature, True, 1)
    check("after a quarter turn")
    _orient(feature, False, 3)
    check("after three quarter turns, unflipped")


def test_the_axis_lines_follow_the_frame_but_keep_pointing_along_the_world_axes():
    part_id, extrude, feature = _corner_sketch()
    sketch = _sketch(feature)
    for flip, turns in ((False, 1), (True, 2), (True, 3)):
        _orient(feature, flip, turns)
        _feature(part_id, feature["id"])
        basis = _basis(part_id, feature)
        assert _close(_tip_direction(basis, sketch, "x"), (1, 0, 0)), (flip, turns)
        assert _close(_tip_direction(basis, sketch, "y"), (0, 1, 0)), (flip, turns)


def test_the_orientation_route_itself_moves_the_origin_point():
    part_id, _, feature = _corner_sketch()
    sketch = _sketch(feature)
    before = _xy(sketch, sketch.origin_point_id)
    _orient(feature, False, 1)  # the bare sketch route: no features listing in between
    basis = _basis(part_id, feature)
    assert _xy(sketch, sketch.origin_point_id) != before
    assert _close(_world(basis, _xy(sketch, sketch.origin_point_id)), (0.0, 0.0, 10.0))


# --- what an axis Line can be used for ----------------------------------------------------------------------------------------------


def _xy_sketch():
    part_id = _part()
    feature = _sketch_on(part_id, plane="XY")
    return part_id, feature, _sketch(feature)


def _solve(feature: dict) -> dict:
    return _json(client.post(f"/sketch/sketches/{feature['sketch_id']}/solve", json={}))


def test_point_on_line_ties_a_point_to_the_x_axis_beyond_its_tip():
    _, feature, sketch = _xy_sketch()
    p = _point(feature, 30.0, 4.0)
    _constraint(feature, {"type": "point_on_line", "point_id": p, "line_id": sketch.world_axis_lines["x"]})
    _solve(feature)
    x, y = _xy(sketch, p)
    assert abs(y) < 1e-6 and abs(x - 30.0) < 1.0, "it moves onto the axis, near where it was, far beyond the 10 mm tip"


def test_collinear_with_the_y_axis():
    _, feature, sketch = _xy_sketch()
    a, b = _point(feature, 3.0, 20.0), _point(feature, 2.0, 30.0)
    line = _line(feature, a, b)
    _constraint(feature, {"type": "collinear", "line1_id": line, "line2_id": sketch.world_axis_lines["y"]})
    _solve(feature)
    assert abs(_xy(sketch, a)[0]) < 1e-6 and abs(_xy(sketch, b)[0]) < 1e-6
    # The axis did not move.
    assert _xy(sketch, sketch.origin_point_id) == (0.0, 0.0)
    assert _close(_xy(sketch, sketch.entities[sketch.world_axis_lines["y"]].end_point_id), (0.0, AXIS_LINE_LENGTH))


def test_a_mirror_about_the_y_axis_is_symmetric_about_it():
    _, feature, sketch = _xy_sketch()
    a, b = _point(feature, 3.0, 2.0), _point(feature, 8.0, 5.0)
    line = _line(feature, a, b)
    mirror = _json(
        client.post(f"/sketch/sketches/{feature['sketch_id']}/mirror-instances", json={"source_entity_ids": [line], "mirror_line_id": sketch.world_axis_lines["y"]})
    )
    assert mirror["mirror_line_id"] == sketch.world_axis_lines["y"]
    _solve(feature)
    expanded = sketch.expand_pattern_and_mirror_instances()
    xs = sorted(round(p.x, 6) for p in expanded.points.values() if abs(abs(p.x) - 3.0) < 1e-6 and abs(p.y - 2.0) < 1e-6)
    assert xs == [-3.0, 3.0]


def test_equal_length_or_a_midpoint_on_an_axis_or_anything_on_a_tip_is_refused():
    _, feature, sketch = _xy_sketch()
    x_line = sketch.world_axis_lines["x"]
    tip = sketch.entities[x_line].end_point_id
    a, b = _point(feature, 3.0, 2.0), _point(feature, 8.0, 5.0)
    line = _line(feature, a, b)
    for body in (
        {"type": "equal_length", "line1_id": line, "line2_id": x_line},
        {"type": "at_midpoint", "point_id": a, "line_id": x_line},
        {"type": "coincident", "point_a_id": a, "point_b_id": tip},
    ):
        refused = _constraint(feature, body, expect=422)
        assert refused["detail"]["type"] == "origin_geometry_locked", body


def test_a_constraint_between_two_pieces_of_origin_geometry_is_refused_as_already_implied():
    _, feature, sketch = _xy_sketch()
    refused = _constraint(feature, {"type": "perpendicular", "line1_id": sketch.world_axis_lines["x"], "line2_id": sketch.world_axis_lines["y"]}, expect=422)
    assert refused["detail"]["type"] == "redundant_constraint"


# --- what an axis Line refuses --------------------------------------------------------------------------------------------------------


def test_delete_move_and_trim_of_origin_geometry_are_refused():
    _, feature, sketch = _xy_sketch()
    sid = feature["sketch_id"]
    x_line = sketch.world_axis_lines["x"]
    tip = sketch.entities[x_line].end_point_id
    assert client.delete(f"/sketch/sketches/{sid}/lines/{x_line}").status_code == 422
    assert client.delete(f"/sketch/sketches/{sid}/points/{tip}").status_code in (400, 422)
    assert client.patch(f"/sketch/sketches/{sid}/points/{tip}", json={"x": 3.0, "y": 3.0}).status_code == 422
    assert client.patch(f"/sketch/sketches/{sid}/lines/{x_line}", json={"construction": False}).status_code == 422
    assert client.post(f"/sketch/sketches/{sid}/lines/{x_line}/trim", json={"moved_point_id": tip}).status_code == 422
    assert client.post(f"/sketch/sketches/{sid}/lines/{x_line}/split-trim", json={"click_x": 5.0, "click_y": 0.0}).status_code == 422
    assert x_line in sketch.entities and _close(_xy(sketch, tip), (AXIS_LINE_LENGTH, 0.0))


def test_trim_and_extend_reach_the_x_axis_beyond_its_tip():
    _, feature, sketch = _xy_sketch()
    sid = feature["sketch_id"]
    # A vertical line at x = 30, from y = 5 to y = 20: extending its lower end reaches the X axis at (30, 0), far beyond the 10 mm tip.
    low, high = _point(feature, 30.0, 5.0), _point(feature, 30.0, 20.0)
    line = _line(feature, low, high)
    trimmed = _json(client.post(f"/sketch/sketches/{sid}/lines/{line}/trim", json={"moved_point_id": low}))
    assert _close((trimmed["moved_point"]["x"], trimmed["moved_point"]["y"]), (30.0, 0.0))
    # And the other way: a line crossing the X axis at x = -40 is trimmed back to it.
    a, b = _point(feature, -40.0, -6.0), _point(feature, -40.0, 9.0)
    crossing = _line(feature, a, b)
    trimmed = _json(client.post(f"/sketch/sketches/{sid}/lines/{crossing}/trim", json={"moved_point_id": a}))
    assert _close((trimmed["moved_point"]["x"], trimmed["moved_point"]["y"]), (-40.0, 0.0))


def test_split_trim_uses_the_x_axis_beyond_its_tip_as_a_cutter():
    _, feature, sketch = _xy_sketch()
    sid = feature["sketch_id"]
    # Two crossings on this vertical line at x = 50: the X axis (y = 0) and a horizontal line at y = 8. A click between them removes that piece.
    h1, h2 = _point(feature, 40.0, 8.0), _point(feature, 60.0, 8.0)
    _line(feature, h1, h2)
    a, b = _point(feature, 50.0, -5.0), _point(feature, 50.0, 15.0)
    line = _line(feature, a, b)
    response = client.post(f"/sketch/sketches/{sid}/lines/{line}/split-trim", json={"click_x": 50.0, "click_y": 4.0})
    assert response.status_code == 200, response.text[:300]
    ends = sorted(
        round(sketch.points[pid].y, 6)
        for entity in sketch.entities.values()
        if isinstance(entity, Line) and entity.id not in sketch.world_axis_line_ids
        for pid in (entity.start_point_id, entity.end_point_id)
        if abs(sketch.points[pid].x - 50.0) < 1e-6
    )
    assert 0.0 in ends and 8.0 in ends and 4.0 not in ends


def test_numbering_merge_and_prune_leave_origin_geometry_alone():
    _, feature, sketch = _xy_sketch()
    sid = feature["sketch_id"]
    x_line = sketch.world_axis_lines["x"]
    tip = sketch.entities[x_line].end_point_id
    p = _point(feature, 3.0, 3.0)
    numbering.ensure_numbers(sketch)
    assert tip not in sketch.numbers and x_line not in sketch.numbers
    assert numbering.name_of(sketch, x_line) == "X axis"
    assert numbering.set_number(sketch, x_line, 50) is False
    merge = client.post(f"/sketch/sketches/{sid}/points/merge", json={"point_ids": [p, tip]})
    assert merge.status_code >= 400
    # Deleting the user's own geometry (which prunes loose Points) leaves the tips in place.
    q = _point(feature, 6.0, 1.0)
    line = _line(feature, p, q)
    assert client.delete(f"/sketch/sketches/{sid}/lines/{line}").status_code < 300
    assert tip in sketch.points and x_line in sketch.entities
    assert sketch.world_axis_lines == _get(feature)["world_axis_lines"]


# --- a redefined plane that loses an axis -------------------------------------------------------------------------------------------


def _face_index_with_normal(part_id: str, body_id: str, normal) -> int:
    from app.document.create_plane import _resolve_planar_face
    from app.document.extrude import compute_part_bodies
    from app.document.models import SubShapeRef, SubShapeType

    bodies = compute_part_bodies(get_part_or_404(part_id))
    for i in range(40):
        try:
            plane = _resolve_planar_face(bodies, SubShapeRef(body_id=body_id, shape_type=SubShapeType.FACE, index=i))
        except Exception:
            continue
        if _close(plane.normal, normal):
            return i
    raise AssertionError(f"no face with normal {normal}")


def _top_then_side():
    part_id, _, extrude = _offset_box()
    plane = _plane_on_face(part_id, extrude["id"], _top_face_index(part_id, extrude["id"]))
    feature = _sketch_on(part_id, plane_feature_id=plane["id"])
    return part_id, extrude, plane, feature


def _redefine_on_the_side(part_id, extrude, plane):
    side = _face_index_with_normal(part_id, extrude["id"], (1.0, 0.0, 0.0))
    _json(client.patch(f"/document/parts/{part_id}/create-plane-features/{plane['id']}", json={"face_refs": [{"face_ref": {"body_id": extrude["id"], "shape_type": "face", "index": side}}]}))


def test_an_unused_axis_the_redefined_plane_loses_is_removed_and_the_new_one_made():
    part_id, extrude, plane, feature = _top_then_side()
    sketch = _sketch(feature)
    old_x = sketch.world_axis_lines["x"]
    old_tip = sketch.entities[old_x].end_point_id
    _redefine_on_the_side(part_id, extrude, plane)
    listed = _feature(part_id, feature["id"])
    assert sorted(sketch.world_axis_lines) == ["y", "z"]
    assert old_x not in sketch.entities and old_tip not in sketch.points
    assert not listed["has_lost_reference"]
    basis = _basis(part_id, feature)
    assert _close(_world(basis, _xy(sketch, sketch.origin_point_id)), (15.0, 0.0, 0.0))
    assert _close(_tip_direction(basis, sketch, "z"), (0, 0, 1))


def test_a_used_axis_the_redefined_plane_loses_is_kept_and_reported_lost():
    part_id, extrude, plane, feature = _top_then_side()
    sketch = _sketch(feature)
    old_x = sketch.world_axis_lines["x"]
    p = _point(feature, 20.0, 3.0)
    _constraint(feature, {"type": "point_on_line", "point_id": p, "line_id": old_x})
    _redefine_on_the_side(part_id, extrude, plane)
    listed = _feature(part_id, feature["id"])
    assert old_x in sketch.entities and sketch.world_axis_lines["x"] == old_x
    assert "z" in sketch.world_axis_lines
    assert listed["has_lost_reference"]
    assert listed["lost_references"] == ["world_axis_lines.x"]
    assert listed["reference_reasons"]["world_axis_lines.x"] == AXIS_NOT_PARALLEL
    # Kept where it was, pinned: the tip did not move with the new frame.
    assert sketch.entities[old_x].end_point_id in sketch.origin_geometry_point_ids


def test_a_used_lost_axis_keeps_its_direction_and_length_when_the_origin_moves():
    part_id, extrude, plane, feature = _top_then_side()
    sketch = _sketch(feature)
    old_x = sketch.world_axis_lines["x"]
    tip = sketch.entities[old_x].end_point_id
    p = _point(feature, 20.0, 3.0)
    _constraint(feature, {"type": "point_on_line", "point_id": p, "line_id": old_x})
    before = tuple(t - o for t, o in zip(_xy(sketch, tip), _xy(sketch, sketch.origin_point_id)))
    origin_before = _xy(sketch, sketch.origin_point_id)
    _redefine_on_the_side(part_id, extrude, plane)
    _feature(part_id, feature["id"])
    assert not _close(_xy(sketch, sketch.origin_point_id), origin_before), "the side's projected origin is somewhere else"
    after = tuple(t - o for t, o in zip(_xy(sketch, tip), _xy(sketch, sketch.origin_point_id)))
    assert _close(after, before)


def test_an_axis_a_mate_uses_is_kept_and_reported_lost():
    from app.document.models import AxisRef, Mate, MateEntityRef, MateType
    from app.sketch.models import SketchEntityRef, SketchEntityType

    part_id, extrude, plane, feature = _top_then_side()
    sketch = _sketch(feature)
    old_x = sketch.world_axis_lines["x"]
    ref = SketchEntityRef(sketch_id=sketch.id, entity_type=SketchEntityType.LINE, entity_id=old_x)
    mate = Mate(id="axis-mate", type=next(iter(MateType)), references=[MateEntityRef(occurrence_id="o", axis_ref=AxisRef(sketch_line_ref=ref))])
    part = get_part_or_404(part_id)
    part.mates.append(mate)
    try:
        _redefine_on_the_side(part_id, extrude, plane)
        listed = _feature(part_id, feature["id"])
        assert old_x in sketch.entities and sketch.world_axis_lines["x"] == old_x
        assert listed["lost_references"] == ["world_axis_lines.x"]
    finally:
        part.mates.remove(mate)


def test_an_axis_line_cannot_be_patterned_or_mirrored():
    _, feature, sketch = _xy_sketch()
    sid = feature["sketch_id"]
    x_line, y_line = sketch.world_axis_lines["x"], sketch.world_axis_lines["y"]
    mirror = client.post(f"/sketch/sketches/{sid}/mirror-instances", json={"source_entity_ids": [x_line], "mirror_line_id": y_line})
    assert mirror.status_code == 422 and mirror.json()["detail"]["type"] == "origin_geometry_locked", mirror.text[:300]
    pattern = client.post(
        f"/sketch/sketches/{sid}/pattern-instances",
        json={"source_entity_ids": [y_line], "direction_1": {"fixed_axis": "x"}, "count_1": 3, "spacing_1": 5.0},
    )
    assert pattern.status_code == 422 and pattern.json()["detail"]["type"] == "origin_geometry_locked", pattern.text[:300]
    assert not sketch.mirror_instances and not sketch.pattern_instances


def test_an_instance_an_older_file_holds_with_an_axis_source_can_still_be_edited():
    _, feature, sketch = _xy_sketch()
    sid = feature["sketch_id"]
    x_line = sketch.world_axis_lines["x"]
    centre = _point(feature, 20.0, 20.0)
    circle = _json(client.post(f"/sketch/sketches/{sid}/circles", json={"center_point_id": centre, "radius": 1.0, "angle": 0.0}))["id"]
    instance = _json(
        client.post(
            f"/sketch/sketches/{sid}/pattern-instances",
            json={"source_entity_ids": [circle], "direction_1": {"fixed_axis": "y"}, "count_1": 3, "spacing_1": 5.0},
        )
    )
    sketch.pattern_instances[instance["id"]].source_entity_ids.append(x_line)  # as a file written before the routes refused it would hold it
    edited = client.patch(f"/sketch/sketches/{sid}/pattern-instances/{instance['id']}", json={"count_1": 4})
    assert edited.status_code == 200, edited.text[:300]
    # Sending the axis as a source is still refused, and a missing instance is a 404 first.
    resent = client.patch(f"/sketch/sketches/{sid}/pattern-instances/{instance['id']}", json={"source_entity_ids": [circle, x_line]})
    assert resent.status_code == 422
    missing = client.patch(f"/sketch/sketches/{sid}/mirror-instances/nope", json={"source_entity_ids": [x_line]})
    assert missing.status_code == 404


def test_new_geometry_landing_on_a_tip_gets_its_own_point():
    _, feature, sketch = _xy_sketch()
    sid = feature["sketch_id"]
    tip = sketch.entities[sketch.world_axis_lines["x"]].end_point_id
    # Offsetting a line at y = -4 by 4 mm puts its copy's end exactly on the X tip at (10, 0): a new Point, not the tip.
    line = _line(feature, _point(feature, 5.0, -4.0), _point(feature, 10.0, -4.0))
    offset = _json(client.post(f"/sketch/sketches/{sid}/lines/{line}/offset", json={"distance": 4.0}))
    assert _close((offset["end_point"]["x"], offset["end_point"]["y"]), (AXIS_LINE_LENGTH, 0.0))
    assert offset["end_point"]["id"] != tip
    # Extending a vertical line at x = 10 down to the X axis also lands on the tip.
    low, high = _point(feature, 10.0, 5.0), _point(feature, 10.0, 20.0)
    vertical = _line(feature, low, high)
    trimmed = _json(client.post(f"/sketch/sketches/{sid}/lines/{vertical}/trim", json={"moved_point_id": low}))
    assert _close((trimmed["moved_point"]["x"], trimmed["moved_point"]["y"]), (AXIS_LINE_LENGTH, 0.0))
    assert trimmed["moved_point"]["id"] != tip
    assert tip not in {sketch.entities[vertical].start_point_id, sketch.entities[vertical].end_point_id}


# --- the file, the health check, the pure step -------------------------------------------------------------------------------------


def test_the_native_file_round_trips_the_axis_lines():
    part_id, feature, sketch = _xy_sketch()
    exported = json.loads(json.dumps(export_native(get_document(), all_sketches(), part_id)))
    stored = next(s for s in exported["sketches"] if s["id"] == feature["sketch_id"]) if isinstance(exported["sketches"], list) else exported["sketches"][feature["sketch_id"]]
    assert stored["world_axis_lines"] == {"x": sketch.world_axis_lines["x"], "y": sketch.world_axis_lines["y"]}
    _, sketches = import_native(exported)
    assert sketches[feature["sketch_id"]].world_axis_lines == sketch.world_axis_lines


def test_health_lists_origin_sketch_axes():
    assert "origin.sketch_axes" in client.get("/health").json()["api_features"]


def test_placing_twice_changes_nothing():
    part_id, feature, sketch = _xy_sketch()
    basis = _basis(part_id, feature)
    before = {k: (v.x, v.y) for k, v in sketch.points.items()}
    axes = dict(sketch.world_axis_lines)
    assert place_part_origin(sketch, basis, frozenset()) == []
    assert sketch.world_axis_lines == axes
    assert {k: (v.x, v.y) for k, v in sketch.points.items()} == before
