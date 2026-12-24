"""A thin Extrude of an open line (docs/extrude-scope.md, brief A): the wall's side, size and failures, through the API on a real kernel."""

import json
import math

import pytest
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps
from OCC.Core.TopAbs import TopAbs_FACE
from OCC.Core.TopExp import topexp
from OCC.Core.TopTools import TopTools_IndexedMapOfShape

from tests.wall_helpers import (
    S_CURVE,
    arc,
    assert_good,
    bodies,
    chain,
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
    only_body,
    patch_extrude,
    point,
    post_extrude,
    spline,
    volume,
)

SIDES = ("outward", "inward", "symmetric")


def _wall(sketch_part, sketch, thickness, side, **extra) -> dict:
    return ok(post_extrude(sketch_part, sketch, thickness=thickness, thickness_direction=side, **extra))


def _frame(part_id: str, sketch: dict):
    """(x, y) of the Sketch, and a height along its normal, to world."""
    listed = ok(client.get(f"/document/parts/{part_id}/features"), 200)
    f = next(f for f in listed if f["id"] == sketch["id"])
    o, x, y, n = (f[k] for k in ("resolved_frame_origin", "resolved_x_axis", "resolved_y_axis", "resolved_normal"))
    return lambda u, v, h: tuple(o[i] + u * x[i] + v * y[i] + h * n[i] for i in range(3))


# --- shapes and volumes -----------------------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    "points,outward,inward",
    [
        ([(0, 0), (20, 0)], 40.0, 40.0),
        ([(0, 0), (20, 0), (20, 10)], 56.0, 64.0),  # an L that turns left: 2 x 30, less or more the 2 x 2 corner
        ([(0, 20), (0, 0), (15, 0), (15, 20)], 102.0, 118.0),  # a U: 2 x 55, two corners
    ],
)
def test_walls_of_straight_lines_have_exact_volumes(points, outward, inward):
    for side, area in zip(SIDES, (outward, inward, (outward + inward) / 2)):
        part_id = new_part()
        made = _wall(part_id, chain_sketch(part_id, points), 2.0, side)
        assert made["thickness"] == 2.0 and made["thickness_direction"] == side
        shape = only_body(part_id)
        assert volume(shape) == pytest.approx(area * 10.0, rel=1e-9)
        assert_good(shape)


@pytest.mark.parametrize("side,r0,r1", [("outward", 8, 10), ("inward", 10, 12), ("symmetric", 9, 11)])
def test_the_wall_of_an_arc_has_the_exact_volume(side, r0, r1):
    # Counter-clockwise: the left, Side 1, is toward the centre.
    part_id = new_part()
    sketch = new_sketch(part_id)
    arc(sketch, point(sketch, 0, 0), point(sketch, 10, 0), point(sketch, -10, 0))
    _wall(part_id, sketch, 2.0, side)
    assert volume(only_body(part_id)) == pytest.approx(math.pi / 2 * (r1**2 - r0**2) * 10, rel=1e-6)


def _spline_facts(part_id: str, sketch: dict, made: dict) -> tuple[float, float]:
    """The spline's length, and the angle it turns through (left positive), from its own control points."""
    points = {p["id"]: (p["x"], p["y"]) for p in ok(client.get(f"/sketch/sketches/{sketch['sketch_id']}/points"), 200)}
    through, control = made["through_point_ids"], made["control_point_ids"]
    samples = []
    for i in range(len(through) - 1):
        p = [points[k] for k in (through[i], control[2 * i], control[2 * i + 1], through[i + 1])]
        for k in range(2001):
            t = k / 2000
            w = ((1 - t) ** 3, 3 * (1 - t) ** 2 * t, 3 * (1 - t) * t * t, t**3)
            samples.append(tuple(sum(a * q[j] for a, q in zip(w, p)) for j in (0, 1)))
    steps = [(b[0] - a[0], b[1] - a[1]) for a, b in zip(samples, samples[1:]) if math.dist(a, b) > 1e-12]
    turned = sum(math.atan2(a[0] * b[1] - a[1] * b[0], a[0] * b[0] + a[1] * b[1]) for a, b in zip(steps, steps[1:]))
    return sum(math.hypot(*s) for s in steps), turned


def test_the_wall_of_a_spline_has_the_area_its_length_and_bend_give():
    for side in SIDES:
        part_id = new_part()
        sketch = new_sketch(part_id)
        length, turned = _spline_facts(part_id, sketch, spline(sketch, S_CURVE))
        _wall(part_id, sketch, 2.0, side)
        # Exact for any smooth curve: length x thickness, less on the inside of the bends and more on the outside.
        bend = {"outward": -1, "inward": 1, "symmetric": 0}[side] * 2.0**2 / 2 * turned
        shape = only_body(part_id)
        assert volume(shape) == pytest.approx((length * 2.0 + bend) * 10.0, rel=1e-4)
        assert_good(shape)


def test_a_line_that_runs_into_a_spline_makes_one_wall():
    volumes = {}
    for side in SIDES:
        part_id = new_part()
        sketch = new_sketch(part_id)
        a, b = point(sketch, -20, 0), point(sketch, 0, 0)
        line(sketch, a, b)
        length, _ = _spline_facts(part_id, sketch, spline(sketch, [b, (15, 8), (30, 0)]))
        _wall(part_id, sketch, 2.0, side)
        shape = only_body(part_id)
        assert_good(shape)
        volumes[side] = volume(shape)
        assert volumes[side] == pytest.approx((20 + length) * 20, rel=0.05)
    # What one side gains on the outside of the bends the other loses.
    assert volumes["outward"] + volumes["inward"] == pytest.approx(2 * volumes["symmetric"], rel=5e-3)


def test_a_spline_not_solved_yet_is_a_row_of_straight_lines():
    for side, area in (("outward", None), ("inward", None), ("symmetric", 2.0 * math.fsum((17.0, 17.0, math.hypot(15, 5))))):
        part_id = new_part()
        sketch = new_sketch(part_id)
        spline(sketch, S_CURVE, solve=False)
        _wall(part_id, sketch, 2.0, side)
        assert_good(only_body(part_id))
        if area:
            assert volume(only_body(part_id)) == pytest.approx(area * 10, rel=1e-6)


def test_an_ellipse_arc_makes_a_wall():
    part_id = new_part()
    sketch = new_sketch(part_id)
    body = {"center_point_id": point(sketch, 0, 0), "major_point_id": point(sketch, 20, 0), "minor_radius": 10.0, "start_angle": 0.2, "end_angle": 2.5}
    ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/ellipse-arcs", json=body))
    _wall(part_id, sketch, 2.0, "outward")
    shape = only_body(part_id)
    assert_good(shape)
    assert inside(shape, 0, 9, 5) and not inside(shape, 0, 11, 5)  # counter-clockwise: Side 1 is toward the centre


def test_an_arc_offset_past_its_centre_leaves_the_outer_wall_only_when_that_side_is_asked_for():
    # A half circle of radius 1 with a wall of 5 outside it: 3.5 times its length x thickness, and right.
    part_id = new_part()
    sketch = new_sketch(part_id)
    arc(sketch, point(sketch, 0, 0), point(sketch, 1, 0), point(sketch, -1, 0))
    for side in ("outward", "symmetric"):
        answer = post_extrude(part_id, sketch, thickness=5.0, thickness_direction=side)
        assert answer.status_code == 422 and answer.json()["detail"]["reason"] == "too_thick"
    _wall(part_id, sketch, 5.0, "inward")
    assert volume(only_body(part_id)) == pytest.approx(math.pi / 2 * 35 * 10, rel=1e-6)


# --- boss, boss into a body, cut, distances ----------------------------------------------------------------------------------


def test_a_wall_fuses_into_a_body_and_cuts_a_groove():
    part_id = new_part()
    block = ok(post_extrude(part_id, chain_sketch(part_id, [(-5, -10), (25, -10), (25, 10), (-5, 10)], closed=True)))
    wall = chain_sketch(part_id, [(0, 0), (20, 0)])
    _wall(part_id, wall, 2.0, "outward", start_distance=10.0, end_distance=15.0, target_body_ids=[block["id"]])
    assert volume(only_body(part_id)) == pytest.approx(6000 + 200)
    groove = chain_sketch(part_id, [(0, -5), (20, -5)])
    _wall(part_id, groove, 2.0, "outward", extrude_type="cut", start_distance=5.0, target_body_ids=[block["id"]])
    assert volume(only_body(part_id)) == pytest.approx(6200 - 200)


@pytest.mark.parametrize("side", SIDES)
@pytest.mark.parametrize("mode", ["boss", "cut"])
def test_a_spline_wall_fuses_and_cuts_exactly(side, mode):
    alone = new_part()
    sketch = new_sketch(alone)
    spline(sketch, S_CURVE)
    _wall(alone, sketch, 2.0, side)
    half_wall = volume(only_body(alone)) / 2

    part_id = new_part()
    block = ok(post_extrude(part_id, chain_sketch(part_id, [(-30, -20), (60, -20), (60, 30), (-30, 30)], closed=True)))
    sketch = new_sketch(part_id)
    spline(sketch, S_CURVE)
    _wall(part_id, sketch, 2.0, side, extrude_type=mode, start_distance=5.0, end_distance=15.0, target_body_ids=[block["id"]])
    shape = only_body(part_id)
    assert_good(shape)
    assert volume(shape) == pytest.approx(45000 + (half_wall if mode == "boss" else -half_wall), abs=0.01)


def test_the_wall_runs_from_the_start_distance_to_the_end_distance():
    part_id = new_part()
    _wall(part_id, chain_sketch(part_id, [(0, 0), (20, 0)]), 2.0, "outward", start_distance=-3.0, end_distance=7.0)
    shape = only_body(part_id)
    assert inside(shape, 10, 1, -2.9) and inside(shape, 10, 1, 6.9)
    assert not inside(shape, 10, 1, -3.1) and not inside(shape, 10, 1, 7.1)


# --- Side 1 ------------------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    "extra_line",
    [None, "end_left", "end_right", "start_left", "start_right"],
)
@pytest.mark.parametrize("draw", ["forward", "backward"])
def test_side_1_stays_on_the_left_of_the_first_line_when_a_bend_is_added(extra_line, draw):
    part_id = new_part()
    sketch = new_sketch(part_id)
    ends = [(0, 0), (20, 0)] if draw == "forward" else [(20, 0), (0, 0)]
    left = 1 if draw == "forward" else -1
    a, b = (point(sketch, *p) for p in ends)
    line(sketch, a, b)
    if extra_line:
        where, turn = extra_line.split("_")
        at, corner = (b, ends[1]) if where == "end" else (a, ends[0])
        line(sketch, at, point(sketch, corner[0], 10 if turn == "left" else -10))
    _wall(part_id, sketch, 2.0, "outward")
    shape = only_body(part_id)
    assert_good(shape)
    assert inside(shape, 10, left * 1.0, 5) and not inside(shape, 10, -left * 1.0, 5)
    ok(patch_extrude(part_id, _extrude(part_id), thickness_direction="inward"), 200)
    shape = only_body(part_id)
    assert inside(shape, 10, -left * 1.0, 5) and not inside(shape, 10, left * 1.0, 5)


def _extrude(part_id: str) -> dict:
    listed = ok(client.get(f"/document/parts/{part_id}/features"), 200)
    return next(f for f in listed if f["type"] == "extrude")


def _custom_plane(part_id: str) -> dict:
    base = new_sketch(part_id)
    ids = [point(base, 0, 0), point(base, 30, 5), point(base, 0, 20)]
    refs = [{"sketch_point_ref": {"sketch_id": base["sketch_id"], "entity_type": "point", "entity_id": i}} for i in ids[:2]]
    other = new_sketch(part_id, "XZ")
    far = {"sketch_point_ref": {"sketch_id": other["sketch_id"], "entity_type": "point", "entity_id": point(other, 4, 25)}}
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json={"plane_type": "three_points", "point_refs": [*refs, far]}))
    return {"plane": None, "plane_feature_id": plane["id"]}


@pytest.mark.parametrize("flip", [False, True])
@pytest.mark.parametrize("where", ["XY", "XZ", "YZ", "custom"])
@pytest.mark.parametrize("shape_kind", ["line", "bent", "arc", "spline"])
def test_side_1_is_the_left_seen_in_the_sketch_on_every_plane(where, flip, shape_kind):
    part_id = new_part()
    sketch = new_sketch(part_id, **(_custom_plane(part_id) if where == "custom" else {"plane": where}))
    ok(client.patch(f"/sketch/sketches/{sketch['sketch_id']}/orientation", json={"flip": flip, "rotation_quarter_turns": 1}), 200)
    if shape_kind == "line":
        chain(sketch, [(0, 0), (20, 0)])
    elif shape_kind == "bent":
        chain(sketch, [(0, 0), (20, 0), (20, 15), (35, 15)])
    elif shape_kind == "arc":  # its lowest point is (10, 0), running to +x: the left is up
        arc(sketch, point(sketch, 10, 30), point(sketch, -5, 30 - math.sqrt(900 - 225)), point(sketch, 25, 30 - math.sqrt(900 - 225)))
    else:
        spline(sketch, [(0, 0), (10, 0), (20, 0), (30, 6)])
    _wall(part_id, sketch, 2.0, "outward")
    shape = only_body(part_id)
    assert_good(shape)
    at = _frame(part_id, sketch)
    assert inside(shape, *at(10, 1.0, 5)) and not inside(shape, *at(10, -1.0, 5))


def test_side_1_is_the_same_after_saving_and_loading():
    part_id = new_part()
    sketch = new_sketch(part_id)
    a, b = point(sketch, 0, 0), point(sketch, 20, 0)
    line(sketch, a, b)
    line(sketch, a, point(sketch, 0, -10))  # added at the first line's start: the chain is walked against it
    _wall(part_id, sketch, 2.0, "outward")
    before = volume(only_body(part_id))
    import_native(json.loads(json.dumps(export_native(part_id))))
    shape = only_body(part_id)
    assert inside(shape, 10, 1, 5) and volume(shape) == pytest.approx(before, rel=1e-9)


# --- walls that cannot be made -------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("side", SIDES)
@pytest.mark.parametrize(
    "points,thickness",
    [
        ([(25, 25), (10, 25), (15, 25), (-5, -10), (0, -20)], 3.0),
        ([(0, 20), (-5, 20), (15, 10), (20, 15), (-15, -20)], 0.5),
        ([(-15, 8), (0, 0), (10, 0), (7, 0)], 0.5),
        ([(0, 0), (20, 0), (20, 10), (10, 10), (10, 0)], 0.5),
    ],
)
def test_a_line_that_runs_back_over_crosses_or_touches_itself_is_refused_and_does_not_stop_the_server(points, thickness, side):
    """The kernel's offset crashed the whole process on the first three (not on every side)."""
    part_id = new_part()
    answer = post_extrude(part_id, chain_sketch(part_id, points), thickness=thickness, thickness_direction=side)
    assert answer.status_code == 422
    assert answer.json()["detail"]["type"] == "thin_extrude_failed"
    assert bodies(part_id) == {}


def test_a_zigzag_with_two_very_sharp_corners_is_a_good_wall_or_refused():
    """The kernel's offset crashes on one side of this one: `offset_process`. Where a wall is made, it is all there."""
    points = [(-5, -10), (-25, -25), (25, 10), (-25, -20), (10, 20)]
    made = {}
    for side in SIDES:
        part_id = new_part()
        answer = post_extrude(part_id, chain_sketch(part_id, points), thickness=1.0, thickness_direction=side)
        assert answer.status_code in (201, 422)
        if answer.status_code == 201:
            shape = only_body(part_id)
            assert_good(shape)
            made[side] = volume(shape)
    assert made
    # Never more than the lines and the points of the corners, and at least the longest line's own strip.
    length = sum(math.dist(a, b) for a, b in zip(points, points[1:]))
    assert all(10.0 * 61.0 < v < 10.0 * (length + 200.0) for v in made.values())


@pytest.mark.parametrize(
    "points,thickness,side,reasons",
    [
        ([(0, 20), (0, 0), (6, 0), (6, 20)], 4.0, "outward", {"too_thick"}),  # the inside of a U 6 wide
        ([(0, 0), (20, 0), (20, 3), (0, 3)], 2.0, "outward", {"too_thick", "overlaps"}),  # the inside of a hairpin 3 wide
        ([(0, 0), (20, 0), (20, 4), (0, 4)], 2.0, "outward", {"too_thick", "overlaps"}),  # the two walls just touch
    ],
)
def test_a_wall_that_does_not_fit_is_refused_with_a_reason(points, thickness, side, reasons):
    part_id = new_part()
    answer = post_extrude(part_id, chain_sketch(part_id, points), thickness=thickness, thickness_direction=side)
    assert answer.status_code == 422
    detail = answer.json()["detail"]
    assert detail["type"] == "thin_extrude_failed" and detail["reason"] in reasons
    assert bodies(part_id) == {}  # nothing was saved


def test_a_spline_too_tight_for_its_wall_is_refused_and_a_thinner_one_is_made():
    part_id = new_part()
    sketch = new_sketch(part_id)
    spline(sketch, [(0, 0), (4, 6), (5, 7), (6, 6), (10, 0)])
    for side in SIDES:
        answer = post_extrude(part_id, sketch, thickness=6.0, thickness_direction=side)
        if answer.status_code == 201:  # the outside of the bend may take it: then it must be good
            assert_good(only_body(part_id))
            client.delete(f"/document/parts/{part_id}/features/{answer.json()['id']}")
        else:
            assert answer.json()["detail"]["reason"] in ("too_thick", "overlaps")
    _wall(part_id, sketch, 0.05, "symmetric")
    assert_good(only_body(part_id))


@pytest.mark.parametrize("side,area", [("outward", 40 - 1 / math.tan(math.radians(7.5))), ("inward", 40 + 1 / math.tan(math.radians(7.5)))])
def test_a_15_degree_corner_is_exact(side, area):
    part_id = new_part()
    tip = (20 - 20 * math.cos(math.radians(15)), 20 * math.sin(math.radians(15)))
    _wall(part_id, chain_sketch(part_id, [(0, 0), (20, 0), tip]), 1.0, side)
    shape = only_body(part_id)
    assert volume(shape) == pytest.approx(area * 10, rel=1e-6)
    assert_good(shape)


def test_an_inward_spiral_is_exact_on_both_sides():
    points = [(0, 0), (20, 0), (20, 20), (3, 20), (3, 4), (16, 4)]
    length = 20 + 20 + 17 + 16 + 13
    for side, corners in (("outward", -4), ("inward", 4)):  # four left turns, 2 x 2 each
        part_id = new_part()
        _wall(part_id, chain_sketch(part_id, points), 2.0, side)
        shape = only_body(part_id)
        assert volume(shape) == pytest.approx((length * 2 + corners * 4) * 10, rel=1e-9)
        assert_good(shape)


def _filleted(sketch: dict, points: list[tuple[float, float]], radius: float) -> None:
    """The polyline through `points` with every corner rounded."""
    start = point(sketch, *points[0])
    for a, b, c in zip(points, points[1:], points[2:]):
        u, v = ([(q[i] - b[i]) / math.dist(q, b) for i in (0, 1)] for q in (a, c))
        half = math.acos(u[0] * v[0] + u[1] * v[1]) / 2
        p, q = (point(sketch, *(b[i] + w[i] * radius / math.tan(half) for i in (0, 1))) for w in (u, v))
        middle = [(u[i] + v[i]) / math.hypot(u[0] + v[0], u[1] + v[1]) for i in (0, 1)]
        centre = point(sketch, *(b[i] + middle[i] * radius / math.sin(half) for i in (0, 1)))
        line(sketch, start, p)
        turns_left = u[1] * v[0] - u[0] * v[1] > 0
        arc(sketch, centre, *((p, q) if turns_left else (q, p)))
        start = q
    line(sketch, start, point(sketch, *points[-1]))


@pytest.mark.parametrize("side", ["outward", "inward"])
@pytest.mark.parametrize(
    "points,radius,thickness",
    [
        # Found in review: the 2D offset left out a stretch of the first two, with a sensible area, and came back in loose pieces for the third.
        ([(0, 0), (-20, 10), (-15, 15), (-20, 15)], 0.5, 3.0),
        ([(0, 0), (10, -5), (0, 5), (20, 0)], 1.0, 3.0),
        ([(0, 0), (-20, 5), (-15, 25), (-15, 5), (5, 0)], 0.5, 1.0),
    ],
)
def test_a_wall_with_a_stretch_missing_is_never_saved(points, radius, thickness, side):
    part_id = new_part()
    sketch = new_sketch(part_id)
    _filleted(sketch, points, radius)
    answer = post_extrude(part_id, sketch, thickness=thickness, thickness_direction=side)
    if answer.status_code != 201:
        assert answer.status_code == 422 and answer.json()["detail"]["reason"] in ("too_thick", "overlaps", "offset_failed")
        return
    shape = only_body(part_id)
    assert_good(shape)
    # Beside the middle of every straight stretch, on the wall's side.
    left = 1 if side == "outward" else -1
    for a, b in zip(points, points[1:]):
        length = math.dist(a, b)
        n = (-(b[1] - a[1]) / length * left, (b[0] - a[0]) / length * left)
        assert inside(shape, (a[0] + b[0]) / 2 + n[0] * 0.2, (a[1] + b[1]) / 2 + n[1] * 0.2, 5)


def test_an_open_line_needs_thin_and_a_thickness_above_zero():
    part_id = new_part()
    sketch = chain_sketch(part_id, [(0, 0), (20, 0)])
    answer = post_extrude(part_id, sketch)
    assert answer.status_code == 400
    assert "closed profile" in answer.json()["detail"] and "Thin" in answer.json()["detail"]
    for thickness in (0, -2.0):
        assert post_extrude(part_id, sketch, thickness=thickness).status_code == 400
    two = chain_sketch(part_id, [(0, 0), (20, 0)])
    chain(two, [(0, 10), (20, 10)])
    assert post_extrude(part_id, two, thickness=2.0).status_code == 400  # two lines: which one is not guessed
    made = _wall(part_id, sketch, 2.0, "outward")
    assert patch_extrude(part_id, made, thickness=None).status_code == 400
    assert post_extrude(part_id, sketch, thickness=2.0, draft_angle=5.0).status_code == 422


# --- a closed shape beside an open line, and closed thin walls as before ----------------------------------------------------------


def test_a_closed_shape_wins_over_an_open_line_and_the_profile_answer_says_so():
    part_id = new_part()
    sketch = chain_sketch(part_id, [(0, 0), (20, 0), (20, 10), (0, 10)], closed=True)
    profile = lambda: ok(client.get(f"/sketch/sketches/{sketch['sketch_id']}/profile"), 200)  # noqa: E731
    assert profile()["open_chain_ignored"] is False
    chain(sketch, [(40, 0), (60, 0)])
    assert profile()["open_chain_ignored"] is True and profile()["open_chain"] is False
    chain(sketch, [(40, 10), (60, 10)])
    assert profile()["open_chain_ignored"] is True  # two of them
    _wall(part_id, sketch, 1.0, "outward")
    assert volume(only_body(part_id)) == pytest.approx((22 * 12 - 200) * 10)
    lone = chain_sketch(part_id, [(0, 0), (20, 0)])
    answer = ok(client.get(f"/sketch/sketches/{lone['sketch_id']}/profile"), 200)
    assert answer["open_chain"] is True and answer["open_chain_ignored"] is False


def test_a_closed_wall_still_takes_a_negative_thickness():
    part_id = new_part()
    _wall(part_id, chain_sketch(part_id, [(0, 0), (20, 0), (20, 10), (0, 10)], closed=True), -1.0, "outward")
    assert volume(only_body(part_id)) == pytest.approx((200 - 18 * 8) * 10)


# --- edits, rebuilds, files -------------------------------------------------------------------------------------------------------


def test_a_refused_update_changes_nothing():
    part_id = new_part()
    made = _wall(part_id, chain_sketch(part_id, [(0, 20), (0, 0), (6, 0), (6, 20)]), 1.0, "outward")
    before = volume(only_body(part_id))
    answer = patch_extrude(part_id, made, thickness=4.0, end_distance=30.0)
    assert answer.status_code == 422 and answer.json()["detail"]["reason"] == "too_thick"
    assert _extrude(part_id)["thickness"] == 1.0 and _extrude(part_id)["end_distance"] == 10.0
    assert volume(only_body(part_id)) == pytest.approx(before)


def test_a_wall_made_impossible_by_a_later_edit_does_not_fail_the_mesh():
    part_id = new_part()
    ok(post_extrude(part_id, chain_sketch(part_id, [(100, 0), (110, 0), (110, 10), (100, 10)], closed=True)))
    sketch = new_sketch(part_id)
    ids = [point(sketch, *p) for p in [(0, 20), (0, 0), (20, 0), (20, 20)]]
    for a, b in zip(ids, ids[1:]):
        line(sketch, a, b)
    _wall(part_id, sketch, 4.0, "outward")
    assert len(mesh(part_id)) == 2
    for i, x in ((2, 5), (3, 5)):
        ok(client.patch(f"/sketch/sketches/{sketch['sketch_id']}/points/{ids[i]}", json={"x": x, "y": 0 if i == 2 else 20}), 200)
    assert len(mesh(part_id)) == 1  # the other body is still there
    assert len(ok(client.get(f"/document/parts/{part_id}/features"), 200)) == 4


def test_a_line_shrunk_to_nothing_does_not_fail_the_mesh():
    part_id = new_part()
    ok(post_extrude(part_id, chain_sketch(part_id, [(100, 0), (110, 0), (110, 10), (100, 10)], closed=True)))
    sketch = new_sketch(part_id)
    a, b = point(sketch, 0, 0), point(sketch, 10, 0)
    line(sketch, a, b)
    _wall(part_id, sketch, 1.0, "outward")
    ok(client.patch(f"/sketch/sketches/{sketch['sketch_id']}/points/{a}", json={"x": 10, "y": 0}), 200)
    assert len(mesh(part_id)) == 1
    assert post_extrude(part_id, sketch, thickness=1.0).status_code == 422


def test_a_wall_with_something_built_on_it_can_still_be_edited():
    part_id = new_part()
    wall = _wall(part_id, chain_sketch(part_id, [(0, 0), (20, 0)]), 4.0, "outward")
    edges = TopTools_IndexedMapOfShape()
    topexp.MapShapes(only_body(part_id), TopAbs_FACE, edges)
    top = next(i for i in range(1, edges.Size() + 1) if _height(edges.FindKey(i)) == pytest.approx(10))
    face = {"face_ref": {"body_id": wall["id"], "shape_type": "face", "index": top - 1}}
    plane = ok(
        client.post(
            f"/document/parts/{part_id}/create-plane-features", json={"plane_type": "offset_face", "face_refs": [face], "offset": 0.0}
        )
    )
    on_top = new_sketch(part_id, None, plane_feature_id=plane["id"])
    chain(on_top, [(2, 1), (6, 1), (6, 3), (2, 3)], closed=True)
    ok(post_extrude(part_id, on_top, end_distance=5.0))
    ok(patch_extrude(part_id, wall, end_distance=12.0), 200)
    assert volume(bodies(part_id)[wall["id"]]) == pytest.approx(20 * 4 * 12)


def _height(face) -> float:
    props = GProp_GProps()
    brepgprop.SurfaceProperties(face, props)
    return props.CentreOfMass().Z()


def test_an_older_file_is_written_back_unchanged():
    part_id = new_part()
    ok(post_extrude(part_id, chain_sketch(part_id, [(0, 0), (20, 0), (20, 10), (0, 10)], closed=True), thickness=1.0))
    exported = export_native(part_id)
    (extrude,) = [f for f in exported["document"]["parts"][0]["features"] if f["type"] == "extrude"]
    assert set(extrude) - {"name", "suppressed"} == {
        "type", "id", "sketch_feature_id", "extrude_type", "start_distance", "end_distance", "target_body_ids", "profile_refs",
        "thickness", "thickness_direction", "draft_angle", "draft_outward",
    }  # fmt: skip
    import_native(exported)
    assert json.dumps(export_native(part_id)["document"]) == json.dumps(exported["document"])


def test_health_lists_what_is_new():
    assert {"extrude.open_wall", "extrude.direction", "sweep.thin"} <= set(ok(client.get("/health"), 200)["api_features"])


