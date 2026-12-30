"""A plane square to a line, through a point or at a place along it (`plane_type` `square_to_line`; docs/fabrications-worker-briefs.md,
brief P). Needs a real pythonocc-core environment."""

import math

import pytest

from app.document.models import SketchOrEdgeRef
from app.document.square_to_line import SquarePlaneLost
from app.document.store import get_part_or_404
from app.document.sweep import _resolve_segment
from app.sketch.store import get_sketch_or_404
from tests.sketch3d_support import line as line_3d
from tests.sketch3d_support import point as point_3d
from tests.test_extrude_end_conditions import feature, refused
from tests.test_sketch_3d_feature import edited, new_sketch_3d
from tests.wall_helpers import (
    arc,
    assert_good,
    bodies,
    chain_sketch,
    client,
    export_native,
    import_native,
    inside,
    line,
    mesh,
    new_part,
    new_sketch,
    ok,
    point,
    post_extrude,
    post_sweep,
    spline,
    volume,
)

# A 3D sketch with a sloping line 130 mm long, and a second one from its end.
SLOPE = [point_3d("a", 0, 0, 0), point_3d("b", 30, 40, 120), point_3d("c", 30, 40, 200), line_3d("ab", "a", "b"), line_3d("bc", "b", "c")]
UNIT = (3 / 13, 4 / 13, 12 / 13)


def post(part_id: str, data: dict):
    return client.post(f"/document/parts/{part_id}/create-plane-features", json={"plane_type": "square_to_line", **data})


def patch(part_id: str, plane: dict, data: dict):
    return client.patch(f"/document/parts/{part_id}/create-plane-features/{plane['id']}", json=data)


def along_3d(sketch: dict, line_id: str = "ab") -> dict:
    return {"sketch_3d_feature_id": sketch["id"], "sketch_3d_line_id": line_id}


def point_3d_ref(sketch: dict, point_id: str) -> dict:
    return {"sketch_3d_ref": {"feature_id": sketch["id"], "entity_type": "point", "entity_id": point_id}}


def sketch_point(sketch: dict, point_id: str) -> dict:
    return {"sketch_point_ref": {"sketch_id": sketch["sketch_id"], "entity_type": "point", "entity_id": point_id}}


def a_slope() -> tuple[str, dict]:
    part_id = new_part()
    return part_id, new_sketch_3d(part_id, *SLOPE)


def at(distance: float) -> tuple[float, float, float]:
    """`distance` mm along SLOPE's line `ab`."""
    return tuple(distance * c for c in UNIT)


def square(plane: dict) -> None:
    for axis in ("x_axis", "y_axis"):
        assert sum(p * q for p, q in zip(plane[axis], plane["normal"])) == pytest.approx(0, abs=1e-9)


def a_line() -> tuple[str, dict, dict]:
    """A part with one 2D line on XY, 100 mm along x from (0, 0)."""
    part_id = new_part()
    sketch = new_sketch(part_id)
    return part_id, sketch, line(sketch, point(sketch, 0, 0), point(sketch, 100, 0))


# --- At a place ----------------------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("fraction", [0.0, 0.25, 0.5, 1.0])
@pytest.mark.parametrize("from_end", [False, True])
def test_at_a_fraction_of_a_3d_line_from_either_end(fraction, from_end):
    part_id, sketch = a_slope()
    plane = ok(post(part_id, {"along": along_3d(sketch), "at_fraction": fraction, "from_end": from_end}))
    along = 130 * (1 - fraction if from_end else fraction)
    assert plane["origin"] == pytest.approx(at(along), abs=1e-6)
    assert plane["normal"] == pytest.approx(UNIT)  # the line's way, whichever end is counted from
    square(plane)
    assert plane["line_length"] == pytest.approx(130)
    assert plane["fraction_in_use"] == pytest.approx(fraction) and plane["distance_in_use"] == pytest.approx(130 * fraction)
    assert plane["at_fraction"] == fraction and plane["at_distance"] is None and plane["through"] is None
    assert plane["from_end"] is from_end and plane["along"]["sketch_3d_line_id"] == "ab" and plane["warnings"] == []


@pytest.mark.parametrize("from_end, along", [(False, 32.5), (True, 97.5)])
def test_at_a_distance_in_mm(from_end, along):
    part_id, sketch = a_slope()
    plane = ok(post(part_id, {"along": along_3d(sketch), "at_distance": 32.5, "from_end": from_end}))
    assert plane["origin"] == pytest.approx(at(along), abs=1e-6)
    assert plane["at_distance"] == 32.5 and plane["at_fraction"] is None
    assert plane["fraction_in_use"] == pytest.approx(0.25) and plane["distance_in_use"] == pytest.approx(32.5)


@pytest.mark.parametrize("distance", [130.5, -1.0])
def test_a_distance_off_the_line_is_refused_with_the_lines_length(distance):
    part_id, sketch = a_slope()
    detail = refused(post(part_id, {"along": along_3d(sketch), "at_distance": distance}))
    assert detail["type"] == "outside_line" and detail["length"] == pytest.approx(130)
    assert detail["detail"].startswith("The line is 130 mm long")  # what the app shows


def test_the_payload_is_checked():
    part_id, sketch = a_slope()
    along = along_3d(sketch)
    assert post(part_id, {"along": along}).status_code == 422  # no place
    assert post(part_id, {"at_fraction": 0.5}).status_code == 422  # no line
    assert post(part_id, {"along": along, "at_fraction": 0.5, "at_distance": 3}).status_code == 422
    assert post(part_id, {"along": along, "at_fraction": 1.2}).status_code == 422
    assert post(part_id, {"along": {}, "at_fraction": 0.5}).status_code == 422
    assert post(part_id, {"along": along, "at_fraction": 0.5, "offset": 2}).status_code == 422
    assert post(part_id, {"along": along, "through": {}}).status_code == 422
    other = {"plane_type": "offset_face", "face_refs": [{"fixed_plane": "XY"}], "offset": 1}
    url = f"/document/parts/{part_id}/create-plane-features"
    assert client.post(url, json={**other, "at_fraction": 0.5}).status_code == 422
    assert client.post(url, json={**other, "from_end": True}).status_code == 422


# --- Each kind of line ----------------------------------------------------------------------------------------------------------------


def test_along_a_2d_line():
    part_id, sketch, ref = a_line()
    plane = ok(post(part_id, {"along": ref, "at_fraction": 0.25}))
    assert plane["origin"] == pytest.approx((25, 0, 0)) and plane["normal"] == pytest.approx((1, 0, 0))
    assert plane["line_length"] == pytest.approx(100)


def test_along_an_arc_it_goes_by_length():
    part_id = new_part()
    sketch = new_sketch(part_id)
    ref = arc(sketch, point(sketch, 0, 0), point(sketch, 10, 0), point(sketch, 0, 10))
    half = ok(post(part_id, {"along": ref, "at_fraction": 0.5}))
    assert half["line_length"] == pytest.approx(5 * math.pi)
    assert half["origin"] == pytest.approx((10 * math.cos(math.pi / 4), 10 * math.sin(math.pi / 4), 0), abs=1e-6)
    assert half["normal"] == pytest.approx((-math.sin(math.pi / 4), math.cos(math.pi / 4), 0), abs=1e-6)
    third = ok(post(part_id, {"along": ref, "at_distance": 10 * math.pi / 6}))
    assert third["origin"] == pytest.approx((10 * math.cos(math.pi / 6), 5, 0), abs=1e-6)


@pytest.mark.parametrize("plane_name", ["XY", "XZ", "YZ"])
def test_an_arc_starts_at_its_own_start_on_every_origin_plane(plane_name):
    part_id = new_part()
    sketch = new_sketch(part_id, plane_name)
    centre, start, end = point(sketch, 0, 0), point(sketch, 10, 0), point(sketch, 0, 10)
    ref = arc(sketch, centre, start, end)
    for fraction, point_id in ((0.0, start), (1.0, end)):
        placed = ok(post(part_id, {"along": ref, "at_fraction": fraction}))
        through = ok(post(part_id, {"along": ref, "through": sketch_point(sketch, point_id)}))
        assert placed["origin"] == pytest.approx(through["origin"], abs=1e-6)
        assert through["fraction_in_use"] == pytest.approx(fraction, abs=1e-6)


def test_along_a_spline():
    part_id = new_part()
    sketch = new_sketch(part_id)
    ids = [point(sketch, *p) for p in [(0, 0), (15, 8), (30, 0), (45, 5)]]
    made = spline(sketch, ids)
    ref = {"sketch_id": sketch["sketch_id"], "entity_type": "spline", "entity_id": made["id"]}
    start = ok(post(part_id, {"along": ref, "at_fraction": 0.0}))
    assert start["origin"] == pytest.approx((0, 0, 0), abs=1e-6) and start["line_length"] > 45
    end = ok(post(part_id, {"along": ref, "at_fraction": 1.0}))
    assert end["origin"] == pytest.approx((45, 5, 0), abs=1e-6)
    some = ok(post(part_id, {"along": ref, "at_fraction": 0.3}))
    same = ok(post(part_id, {"along": ref, "at_fraction": 0.7, "from_end": True}))
    assert some["origin"] == pytest.approx(same["origin"], abs=1e-6)
    # Through one of its middle points: the point is on it.
    middle = ok(post(part_id, {"along": ref, "through": sketch_point(sketch, ids[2])}))
    at_point = get_sketch_or_404(sketch["sketch_id"]).points[ids[2]]  # the solve may have moved it
    assert middle["origin"] == pytest.approx((at_point.x, at_point.y, 0), abs=1e-5)


def a_block() -> tuple[str, str]:
    """A 40 x 30 x 10 block on XY, and its body id."""
    part_id = new_part()
    flat = chain_sketch(part_id, [(0, 0), (40, 0), (40, 30), (0, 30)], closed=True)
    ok(post_extrude(part_id, flat))
    (body_id,) = bodies(part_id)
    return part_id, body_id


def edge_of(part_id: str, body_id: str, length: float) -> dict:
    """A reference to an edge of the body that is `length` long."""
    from OCC.Core.BRepGProp import brepgprop
    from OCC.Core.GProp import GProp_GProps
    from OCC.Core.TopAbs import TopAbs_EDGE
    from OCC.Core.TopExp import topexp
    from OCC.Core.TopTools import TopTools_IndexedMapOfShape

    edges = TopTools_IndexedMapOfShape()
    topexp.MapShapes(bodies(part_id)[body_id], TopAbs_EDGE, edges)
    for index in range(1, edges.Size() + 1):
        props = GProp_GProps()
        brepgprop.LinearProperties(edges.FindKey(index), props)
        if abs(props.Mass() - length) < 1e-6:
            return {"edge_ref": {"body_id": body_id, "shape_type": "edge", "index": index - 1}}
    raise AssertionError(f"no edge {length} long")


def test_along_a_straight_body_edge():
    part_id, body_id = a_block()
    plane = ok(post(part_id, {"along": edge_of(part_id, body_id, 40), "at_fraction": 0.5}))
    assert plane["line_length"] == pytest.approx(40) and plane["origin"][0] == pytest.approx(20)
    assert [abs(c) for c in plane["normal"]] == pytest.approx((1, 0, 0))
    assert not plane["has_lost_reference"]


def test_along_a_circular_body_edge():
    part_id = new_part()
    sketch = new_sketch(part_id)
    centre = point(sketch, 0, 0)
    ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/circles", json={"center_point_id": centre, "radius": 10, "angle": 0.0}))
    ok(post_extrude(part_id, sketch))
    (body_id,) = bodies(part_id)
    ref = edge_of(part_id, body_id, 20 * math.pi)
    quarter = ok(post(part_id, {"along": ref, "at_fraction": 0.25}))
    assert quarter["line_length"] == pytest.approx(20 * math.pi)
    assert math.hypot(*quarter["origin"][:2]) == pytest.approx(10)
    # A point out from the circle: the plane holds the axis and the point. A point on the axis: every place is square to it.
    out = ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/points", json={"x": 30, "y": 30}))["id"]
    through = ok(post(part_id, {"along": ref, "through": sketch_point(sketch, out)}))
    assert through["origin"][:2] == pytest.approx((10 / math.sqrt(2), 10 / math.sqrt(2)), abs=1e-6)
    ok(post(part_id, {"along": ref, "through": sketch_point(sketch, centre)}))


def test_along_a_curve_feature():
    part_id = new_part()
    helix = ok(
        client.post(
            f"/document/parts/{part_id}/curve-features",
            json={"curve_type": "helix", "axis_ref": {"fixed_plane": "XY"}, "radius": 5.0, "segments": [{"pitch": 2.0, "turns": 3.0}]},
        )
    )
    along = {"curve_feature_id": helix["id"]}
    start = ok(post(part_id, {"along": along, "at_fraction": 0.0}))
    end = ok(post(part_id, {"along": along, "at_fraction": 0.0, "from_end": True}))
    assert start["line_length"] == pytest.approx(helix["length"], rel=1e-6)
    assert start["origin"] == pytest.approx((5, 0, 0), abs=1e-4) and end["origin"] == pytest.approx((5, 0, 6), abs=1e-4)
    half = ok(post(part_id, {"along": along, "at_fraction": 0.5}))
    assert half["origin"] == pytest.approx((-5, 0, 3), abs=1e-3)


# --- Through a point ------------------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("x, y, fraction", [(40, 0, 0.4), (40, 25, 0.4), (120, -5, 1.2), (-10, 3, -0.1)])
def test_through_a_point_on_beside_and_beyond_a_straight_line(x, y, fraction):
    part_id, sketch, ref = a_line()
    plane = ok(post(part_id, {"along": ref, "through": sketch_point(sketch, point(sketch, x, y))}))
    assert plane["origin"] == pytest.approx((x, 0, 0)) and plane["normal"] == pytest.approx((1, 0, 0))
    assert plane["fraction_in_use"] == pytest.approx(fraction) and plane["distance_in_use"] == pytest.approx(100 * fraction)
    other_end = ok(patch(part_id, plane, {"from_end": True}), 200)
    assert other_end["origin"] == pytest.approx((x, 0, 0)) and other_end["fraction_in_use"] == pytest.approx(1 - fraction)


def test_through_the_origin_and_a_vertex_and_a_3d_point():
    part_id, sketch = a_slope()
    plane = ok(post(part_id, {"along": along_3d(sketch), "through": {"fixed_point": "origin"}}))
    assert plane["origin"] == pytest.approx((0, 0, 0))
    plane = ok(post(part_id, {"along": along_3d(sketch), "through": point_3d_ref(sketch, "c")}))
    assert plane["distance_in_use"] == pytest.approx(sum(p * q for p, q in zip((30, 40, 200), UNIT)))
    block, body_id = a_block()
    edge = edge_of(block, body_id, 40)
    plane = ok(post(block, {"along": edge, "through": {"vertex_ref": {"body_id": body_id, "shape_type": "vertex", "index": 0}}}))
    assert plane["origin"][0] == pytest.approx(0) or plane["origin"][0] == pytest.approx(40)


def test_through_a_point_of_a_curve_takes_the_nearest_place():
    part_id = new_part()
    sketch = new_sketch(part_id)
    centre, start, end = point(sketch, 0, 0), point(sketch, 10, 0), point(sketch, 0, 10)
    ref = arc(sketch, centre, start, end)
    plane = ok(post(part_id, {"along": ref, "through": sketch_point(sketch, point(sketch, 20, 20))}))
    assert plane["fraction_in_use"] == pytest.approx(0.5) and plane["origin"][0] == pytest.approx(10 / math.sqrt(2))
    # Past an end, the nearest place is that end, and the square there does not pass through the point.
    detail = refused(post(part_id, {"along": ref, "through": sketch_point(sketch, point(sketch, 30, -10))}))
    assert detail["type"] == "point_not_square_to_curve"
    # On the square at an end (here the end's own radius): that end.
    plane = ok(post(part_id, {"along": ref, "through": sketch_point(sketch, point(sketch, 25, 0))}))
    assert plane["origin"] == pytest.approx((10, 0, 0), abs=1e-6)


# --- Changing it ----------------------------------------------------------------------------------------------------------------------


def test_percent_to_mm_to_a_point_and_letting_go_of_it():
    part_id, sketch = a_slope()
    plane = ok(post(part_id, {"along": along_3d(sketch), "at_fraction": 0.5}))
    plane = ok(patch(part_id, plane, {"at_distance": 13}), 200)
    assert plane["at_distance"] == 13 and plane["at_fraction"] is None and plane["origin"] == pytest.approx(at(13))
    plane = ok(patch(part_id, plane, {"through": point_3d_ref(sketch, "b")}), 200)
    assert plane["through"]["sketch_3d_ref"]["entity_id"] == "b" and plane["at_distance"] is None
    assert plane["origin"] == pytest.approx(at(130))
    plane = ok(patch(part_id, plane, {"at_fraction": 0.1}), 200)
    assert plane["through"] is None and plane["origin"] == pytest.approx(at(13))
    # A change that names none of the three keeps the one there is.
    plane = ok(patch(part_id, plane, {"from_end": True}), 200)
    assert plane["at_fraction"] == 0.1 and plane["origin"] == pytest.approx(at(117))
    plane = ok(patch(part_id, plane, {"along": along_3d(sketch, "bc")}), 200)
    assert plane["origin"] == pytest.approx((30, 40, 192)) and plane["normal"] == pytest.approx((0, 0, 1))


def test_a_refused_change_leaves_the_plane_as_it_was():
    part_id, sketch = a_slope()
    plane = ok(post(part_id, {"along": along_3d(sketch), "at_fraction": 0.5}))
    assert refused(patch(part_id, plane, {"at_distance": 999}))["type"] == "outside_line"
    assert patch(part_id, plane, {"at_distance": 3, "at_fraction": 0.2}).status_code == 422
    listed = feature(part_id, plane["id"])
    assert listed["at_fraction"] == 0.5 and listed["at_distance"] is None


def test_the_plane_follows_its_line_and_stays_at_the_end_of_one_that_got_shorter():
    part_id, sketch = a_slope()
    by_length = ok(post(part_id, {"along": along_3d(sketch, "bc"), "at_distance": 60}))
    by_share = ok(post(part_id, {"along": along_3d(sketch, "bc"), "at_fraction": 0.5}))
    edited(part_id, sketch, {"op": "move", "points": {"c": [30, 40, 240]}})
    assert feature(part_id, by_length["id"])["origin"] == pytest.approx((30, 40, 180))
    assert feature(part_id, by_share["id"])["origin"] == pytest.approx((30, 40, 180))
    edited(part_id, sketch, {"op": "move", "points": {"c": [30, 40, 150]}})
    listed = feature(part_id, by_length["id"])
    assert listed["origin"] == pytest.approx((30, 40, 150)) and listed["warnings"] == ["line_too_short"]
    assert listed["at_distance"] == 60 and listed["distance_in_use"] == pytest.approx(30) and listed["line_length"] == pytest.approx(30)
    # A change that does not name the distance is still taken.
    assert ok(patch(part_id, by_length, {"from_end": True}), 200)["origin"] == pytest.approx((30, 40, 120))


def test_restore_puts_back_what_is_no_longer_accepted():
    part_id, sketch = a_slope()
    plane = ok(post(part_id, {"along": along_3d(sketch, "bc"), "at_distance": 60}))
    edited(part_id, sketch, {"op": "move", "points": {"c": [30, 40, 150]}})
    ok(patch(part_id, plane, {"at_fraction": 0.5}), 200)
    assert refused(patch(part_id, plane, {"at_distance": 60}))["type"] == "outside_line"
    # What the app's Cancel sends: the two lists too, empty.
    back = ok(patch(part_id, plane, {"face_refs": [], "point_refs": [], "at_distance": 60, "from_end": False, "restore": True}), 200)
    assert back["at_distance"] == 60 and back["at_fraction"] is None and back["warnings"] == ["line_too_short"]
    # Named again, the distance it has is no change: "From the other end" works on a line that got shorter.
    turned = ok(patch(part_id, plane, {"at_distance": 60, "from_end": True}), 200)
    assert turned["from_end"] and turned["warnings"] == ["line_too_short"]
    edited(part_id, sketch, {"op": "delete", "ids": ["bc"]})
    lost = ok(patch(part_id, plane, {"along": along_3d(sketch, "bc"), "at_distance": 20, "restore": True}), 200)
    assert lost["has_lost_reference"] and lost["at_distance"] == 20


def test_a_deleted_3d_line_is_the_planes_lost_reference():
    part_id, sketch = a_slope()
    plane = ok(post(part_id, {"along": along_3d(sketch, "bc"), "at_fraction": 0.5}))
    edited(part_id, sketch, {"op": "delete", "ids": ["bc"]})
    listed = feature(part_id, plane["id"])
    assert listed["origin"] is None and listed["line_length"] is None
    assert listed["has_lost_reference"] and "line_missing" in listed["reference_reasons"].values()


def test_a_deleted_2d_line_is_lost_and_only_what_is_on_the_plane_is_left_out():
    part_id, sketch, ref = a_line()
    keep = chain_sketch(part_id, [(0, 20), (10, 20), (10, 30), (0, 30)], closed=True)
    kept = ok(post_extrude(part_id, keep))
    plane = ok(post(part_id, {"along": ref, "at_fraction": 0.5}))
    flat = chain_sketch(part_id, [(-2, -2), (2, -2), (2, 2), (-2, 2)], closed=True, plane=None, plane_feature_id=plane["id"])
    on_it = ok(post_extrude(part_id, flat))
    assert on_it["id"] in bodies(part_id)
    assert client.delete(f"/sketch/sketches/{sketch['sketch_id']}/lines/{ref['entity_id']}").status_code in (200, 204)
    listed = feature(part_id, plane["id"])
    assert listed["has_lost_reference"] and listed["lost_references"] == ["along"] and listed["origin"] is None
    assert list(bodies(part_id)) == [kept["id"]]
    mesh(part_id)
    # Pointed at another line, it is found again.
    sketch_again = new_sketch(part_id)
    other = line(sketch_again, point(sketch_again, 0, 0), point(sketch_again, 0, 50))
    again = ok(patch(part_id, plane, {"along": other}), 200)
    assert not again["has_lost_reference"] and again["origin"] == pytest.approx((0, 25, 0))


@pytest.mark.parametrize(
    "tool, extra", [("surface-features", {"start_distance": 0.0, "end_distance": 5.0}), ("planar-surface-features", {})]
)
def test_any_tool_on_a_plane_that_is_lost_is_left_out_and_the_rest_of_the_part_stays(tool, extra):
    part_id, sketch, ref = a_line()
    keep = chain_sketch(part_id, [(0, 20), (10, 20), (10, 30), (0, 30)], closed=True)
    kept = ok(post_extrude(part_id, keep))
    plane = ok(post(part_id, {"along": ref, "at_fraction": 0.5}))
    flat = chain_sketch(part_id, [(-2, -2), (2, -2), (2, 2), (-2, 2)], closed=True, plane=None, plane_feature_id=plane["id"])
    surface = ok(client.post(f"/document/parts/{part_id}/{tool}", json={"sketch_feature_id": flat["id"], **extra}))
    assert surface["id"] in bodies(part_id)
    assert client.delete(f"/sketch/sketches/{sketch['sketch_id']}/lines/{ref['entity_id']}").status_code in (200, 204)
    assert list(bodies(part_id)) == [kept["id"]]


def test_a_path_along_a_curve_on_a_lost_plane_says_it_is_the_plane_that_is_lost():
    """What a rebuild needs, to leave out a Loft guided by that curve: the error keeps its kind through the path resolver."""
    part_id, sketch, ref = a_line()
    plane = ok(post(part_id, {"along": ref, "at_fraction": 0.5}))
    helix = ok(
        client.post(
            f"/document/parts/{part_id}/curve-features",
            json={"curve_type": "helix", "axis_ref": {"plane_feature_id": plane["id"]}, "radius": 5.0, "segments": [{"pitch": 2.0, "turns": 3.0}]},
        )
    )
    assert client.delete(f"/sketch/sketches/{sketch['sketch_id']}/lines/{ref['entity_id']}").status_code in (200, 204)
    with pytest.raises(SquarePlaneLost):
        _resolve_segment(get_part_or_404(part_id), SketchOrEdgeRef(curve_feature_id=helix["id"]), {}, frozenset())


def test_restore_is_only_for_a_plane_square_to_a_line():
    part_id = new_part()
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json={"plane_type": "offset_face", "face_refs": [{"fixed_plane": "XY"}], "offset": 5}))
    gone = {"face_ref": {"body_id": "no-such-body", "shape_type": "face", "index": 0}}
    refused(patch(part_id, plane, {"face_refs": [gone], "restore": True}))


# --- The file and the graph -----------------------------------------------------------------------------------------------------------


def test_saved_and_opened():
    part_id, sketch = a_slope()
    placed = ok(post(part_id, {"along": along_3d(sketch), "at_distance": 26, "from_end": True}))
    through = ok(post(part_id, {"along": along_3d(sketch), "through": point_3d_ref(sketch, "c")}))
    share = ok(post(part_id, {"along": along_3d(sketch), "at_fraction": 0.0}))
    saved = export_native(part_id)
    import_native(saved)
    for before in (placed, through, share):
        after = feature(part_id, before["id"])
        for key in ("plane_type", "along", "through", "at_fraction", "at_distance", "from_end", "origin", "normal"):
            assert after[key] == before[key], key
    assert export_native(part_id) == saved


def test_deleting_the_sketch_takes_the_plane_and_a_later_point_too():
    part_id, sketch, ref = a_line()
    other = new_sketch(part_id)
    mark = point(other, 30, 7)
    plane = ok(post(part_id, {"along": ref, "through": sketch_point(other, mark)}))
    deleted = ok(client.delete(f"/document/parts/{part_id}/features/{other['id']}/cascade"), 200)
    assert plane["id"] in deleted["deleted_feature_ids"]
    plane = ok(post(part_id, {"along": ref, "at_fraction": 0.5}))
    deleted = ok(client.delete(f"/document/parts/{part_id}/features/{sketch['id']}/cascade"), 200)
    assert plane["id"] in deleted["deleted_feature_ids"]


def test_a_ring_is_refused():
    part_id, sketch, ref = a_line()
    plane = ok(post(part_id, {"along": ref, "at_fraction": 0.5}))
    on_it = new_sketch(part_id, None, plane_feature_id=plane["id"])
    own = line(on_it, point(on_it, 0, 0), point(on_it, 5, 5))
    assert refused(patch(part_id, plane, {"along": own}))["type"] == "depends_on_this_feature"


# --- A tube ---------------------------------------------------------------------------------------------------------------------------


def test_a_profile_drawn_at_half_way_sweeps_round_along_the_sloping_line():
    part_id, sketch = a_slope()
    plane = ok(post(part_id, {"along": along_3d(sketch), "at_fraction": 0.5}))
    profile = new_sketch(part_id, None, plane_feature_id=plane["id"])
    centre = point(profile, 0, 0)
    ok(client.post(f"/sketch/sketches/{profile['sketch_id']}/circles", json={"center_point_id": centre, "radius": 5, "angle": 0.0}))
    made = ok(post_sweep(part_id, profile, [along_3d(sketch)]))
    shape = bodies(part_id)[made["id"]]
    assert_good(shape)
    assert volume(shape) == pytest.approx(math.pi * 5 * 5 * 130, rel=1e-6)
    # Round the line: just inside the radius all round it, half way along, and just outside it nowhere.
    across = (4 / 5, -3 / 5, 0.0)
    other = (UNIT[1] * across[2] - UNIT[2] * across[1], UNIT[2] * across[0] - UNIT[0] * across[2], UNIT[0] * across[1] - UNIT[1] * across[0])
    for direction in (across, other):
        for sign in (1, -1):
            assert inside(shape, *(p + sign * 4.9 * d for p, d in zip(at(70), direction)))
            assert not inside(shape, *(p + sign * 5.1 * d for p, d in zip(at(70), direction)))
