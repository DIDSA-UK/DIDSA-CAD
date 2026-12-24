"""A thin Sweep (docs/extrude-scope.md, brief A): a wall along an open or a closed profile, swept. Through the API on a real kernel."""

import json
import math

import pytest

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
    point,
    post_extrude,
    post_sweep,
    spline,
    volume,
)


def _world_xz(sketch: dict, x: float, z: float) -> tuple[float, float]:
    x_axis, y_axis = sketch["resolved_x_axis"], sketch["resolved_y_axis"]
    return x * x_axis[0] + z * x_axis[2], x * y_axis[0] + z * y_axis[2]


def _path(part_id: str, points: list[tuple[float, float]], closed: bool = False) -> list[dict]:
    """A path in the world's XZ plane."""
    sketch = new_sketch(part_id, "XZ")
    return chain(sketch, [_world_xz(sketch, *p) for p in points], closed)


STRAIGHT = [(0, 0), (0, 50)]
CORNER = [(0, 0), (0, 50), (60, 50)]


def _bend_path(part_id: str) -> list[dict]:
    """Up 30, a quarter bend of radius 20 toward +x, then 30 along x."""
    sketch = new_sketch(part_id, "XZ")
    at = lambda x, z: point(sketch, *_world_xz(sketch, x, z))  # noqa: E731
    a, b, c, d, centre = at(0, 0), at(0, 30), at(20, 50), at(50, 50), at(20, 30)
    first = line(sketch, a, b)
    # Counter-clockwise in the sketch's own x and y, whichever way those run in the world.
    (cx, cy), (bx, by), (ex, ey) = (_world_xz(sketch, *p) for p in ((20, 30), (0, 30), (20, 50)))
    clockwise = (bx - cx) * (ey - cy) - (by - cy) * (ex - cx) < 0
    return [first, arc(sketch, centre, *((c, b) if clockwise else (b, c))), line(sketch, c, d)]


def _sweep(part_id, sketch, path, thickness, side, **extra) -> dict:
    return ok(post_sweep(part_id, sketch, path, thickness=thickness, thickness_direction=side, **extra))


# --- the same wall as Extrude ---------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("side", ["outward", "inward", "symmetric"])
@pytest.mark.parametrize("kind", ["line", "bent", "spline", "closed", "circle_like"])
def test_a_straight_sweep_gives_the_same_wall_as_an_extrude(kind, side):
    volumes, probes = [], []
    for tool in ("extrude", "sweep"):
        part_id = new_part()
        sketch = new_sketch(part_id)
        if kind == "line":
            chain(sketch, [(0, 0), (20, 0)])
        elif kind == "bent":
            chain(sketch, [(0, 0), (20, 0), (20, 15)])
        elif kind == "spline":
            spline(sketch, S_CURVE)
        elif kind == "closed":
            chain(sketch, [(0, 0), (20, 0), (20, 15), (0, 15)], closed=True)
        else:  # two half circles
            c, a, b = point(sketch, 10, 0), point(sketch, 20, 0), point(sketch, 0, 0)
            arc(sketch, c, a, b)
            arc(sketch, c, b, a)
        if tool == "extrude":
            ok(post_extrude(part_id, sketch, end_distance=50.0, thickness=2.0, thickness_direction=side))
        else:
            _sweep(part_id, sketch, _path(part_id, STRAIGHT), 2.0, side)
        shape = only_body(part_id)
        assert_good(shape)
        volumes.append(volume(shape))
        probes.append([inside(shape, 10, y / 4, 25) for y in range(-13, 80, 2)])
    assert volumes[0] == pytest.approx(volumes[1], rel=1e-6)
    assert probes[0] == probes[1]


# --- paths --------------------------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("side,y0,y1", [("outward", 0, 2), ("inward", -2, 0), ("symmetric", -1, 1)])
def test_an_open_line_swept_round_a_square_corner_is_exact(side, y0, y1):
    part_id = new_part()
    made = _sweep(part_id, chain_sketch(part_id, [(-5, 0), (5, 0)]), _path(part_id, CORNER), 2.0, side)
    assert made["thickness"] == 2.0 and made["thickness_direction"] == side
    shape = only_body(part_id)
    # 10 wide x 2 thick along the middle of the path, 50 + 60.
    assert volume(shape) == pytest.approx(20 * 110, rel=1e-6)
    assert_good(shape)
    assert inside(shape, 0, (y0 + y1) / 2, 25) and not inside(shape, 0, y1 + 0.5, 25) and not inside(shape, 0, y0 - 0.5, 25)


def test_a_square_tube_swept_round_a_corner_and_a_bend_is_exact():
    for path, length in ((lambda p: _path(p, CORNER), 110.0), (_bend_path, 60 + math.pi * 10)):
        part_id = new_part()
        tube = chain_sketch(part_id, [(-5, -5), (5, -5), (5, 5), (-5, 5)], closed=True)
        _sweep(part_id, tube, path(part_id), 1.0, "inward")
        shape = only_body(part_id)
        assert volume(shape) == pytest.approx((100 - 64) * length, rel=1e-5)
        assert_good(shape)
        assert inside(shape, 4.5, 0, 20) and not inside(shape, 0, 0, 20)


def test_an_open_u_swept_round_a_bend_is_one_good_solid():
    part_id = new_part()
    _sweep(part_id, chain_sketch(part_id, [(-5, 5), (-5, 0), (5, 0), (5, 5)]), _bend_path(part_id), 1.0, "symmetric")
    shape = only_body(part_id)
    assert volume(shape) == pytest.approx(20 * (60 + math.pi * 10), rel=1e-5)
    assert_good(shape)


def test_an_open_line_and_a_tube_swept_round_a_closed_path():
    for points, closed, area in (([(-5, 0), (5, 0)], False, 20.0), ([(-5, -5), (5, -5), (5, 5), (-5, 5)], True, 64.0)):
        part_id = new_part()
        # The profile lies on the path's first line, half way up, square to it.
        plane = ok(
            client.post(
                f"/document/parts/{part_id}/create-plane-features",
                json={"plane_type": "offset_face", "face_refs": [{"fixed_plane": "XY"}], "offset": 25.0},
            )
        )
        sketch = new_sketch(part_id, None, plane_feature_id=plane["id"])
        chain(sketch, points, closed)
        path_sketch = new_sketch(part_id, "XZ")
        ids = [point(path_sketch, *_world_xz(path_sketch, *p)) for p in [(0, 25), (0, 50), (60, 50), (60, 0), (0, 0)]]
        path = [line(path_sketch, a, b) for a, b in zip(ids, ids[1:] + ids[:1])]
        _sweep(part_id, sketch, path, 2.0, "outward" if not closed else "inward")
        shape = only_body(part_id)
        assert_good(shape)
        assert volume(shape) == pytest.approx(area * 220, rel=1e-5)


# --- the rest of the contract ----------------------------------------------------------------------------------------------------------


def test_holes_get_no_walls():
    part_id = new_part()
    sketch = chain_sketch(part_id, [(-20, -20), (20, -20), (20, 20), (-20, 20)], closed=True)
    chain(sketch, [(-5, -5), (5, -5), (5, 5), (-5, 5)], closed=True)
    _sweep(part_id, sketch, _path(part_id, STRAIGHT), 2.0, "inward")
    assert volume(only_body(part_id)) == pytest.approx((1600 - 36 * 36) * 50, rel=1e-6)


def test_a_thin_sweep_cuts():
    part_id = new_part()
    block = ok(post_extrude(part_id, chain_sketch(part_id, [(-20, -20), (20, -20), (20, 20), (-20, 20)], closed=True), end_distance=30.0))
    line_sketch = chain_sketch(part_id, [(-5, 0), (5, 0)])
    _sweep(part_id, line_sketch, _path(part_id, STRAIGHT), 2.0, "outward", mode="cut", target_body_ids=[block["id"]])
    assert volume(only_body(part_id)) == pytest.approx(1600 * 30 - 20 * 30)


def test_a_wall_that_does_not_fit_is_refused_with_a_reason():
    part_id = new_part()
    sketch = chain_sketch(part_id, [(-5, -5), (5, -5), (5, 5), (-5, 5)], closed=True)
    answer = post_sweep(part_id, sketch, _path(part_id, STRAIGHT), thickness=6.0, thickness_direction="inward")
    assert answer.status_code == 422 and answer.json()["detail"] == {"type": "thin_sweep_failed", "reason": "too_thick"}
    assert bodies(part_id) == {}


def test_two_tubes_whose_walls_touch_are_refused_and_two_apart_are_made():
    for gap, fine in ((2, False), (20, True)):
        part_id = new_part()
        block = ok(post_extrude(part_id, chain_sketch(part_id, [(-20, -20), (80, -20), (80, 30), (-20, 30)], closed=True)))
        sketch = new_sketch(part_id)
        for x in (0, 10 + gap):
            chain(sketch, [(x, 0), (x + 10, 0), (x + 10, 10), (x, 10)], closed=True)
        extra = {"thickness": 3.0, "thickness_direction": "outward", "target_body_ids": [block["id"]]}
        swept = post_sweep(part_id, sketch, _path(part_id, STRAIGHT), mode="cut", **extra)
        if fine:
            ok(swept)
            assert sum(volume(s) for s in bodies(part_id).values()) == pytest.approx((5000 - 2 * (256 - 100)) * 10)
            continue
        assert swept.status_code == 422 and swept.json()["detail"] == {"type": "thin_sweep_failed", "reason": "overlaps"}
        pushed = post_extrude(part_id, sketch, extrude_type="cut", direction_ref={"fixed_axis": "z"}, **extra)
        assert pushed.status_code == 422 and pushed.json()["detail"]["reason"] == "overlaps"
        assert volume(only_body(part_id)) == pytest.approx(50000)


def test_thickness_must_be_above_zero_and_an_open_line_needs_it():
    part_id = new_part()
    sketch, path = chain_sketch(part_id, [(-5, 0), (5, 0)]), _path(part_id, STRAIGHT)
    answer = post_sweep(part_id, sketch, path)
    assert answer.status_code == 400 and "Thin" in answer.json()["detail"]
    for thickness in (0, -1.0):
        assert post_sweep(part_id, sketch, path, thickness=thickness).status_code == 400


def _patch(part_id, made, **body):
    return client.patch(f"/document/parts/{part_id}/sweep-features/{made['id']}", json=body)


def test_updates_keep_change_and_clear_the_thickness():
    part_id = new_part()
    tube = chain_sketch(part_id, [(-5, -5), (5, -5), (5, 5), (-5, 5)], closed=True)
    made = _sweep(part_id, tube, _path(part_id, STRAIGHT), 1.0, "inward")
    kept = ok(_patch(part_id, made, mode="boss"), 200)
    assert kept["thickness"] == 1.0 and kept["thickness_direction"] == "inward"
    assert _patch(part_id, made, thickness=6.0).status_code == 422
    assert volume(only_body(part_id)) == pytest.approx(36 * 50)
    ok(_patch(part_id, made, thickness_direction="outward"), 200)
    assert volume(only_body(part_id)) == pytest.approx(44 * 50)
    assert ok(_patch(part_id, made, thickness=None), 200)["thickness"] is None
    assert volume(only_body(part_id)) == pytest.approx(100 * 50)

    line_part = new_part()
    wall = _sweep(line_part, chain_sketch(line_part, [(-5, 0), (5, 0)]), _path(line_part, STRAIGHT), 1.0, "inward")
    assert _patch(line_part, wall, thickness=None).status_code == 400


def test_a_wall_made_impossible_by_a_later_edit_does_not_fail_the_mesh():
    part_id = new_part()
    ok(post_extrude(part_id, chain_sketch(part_id, [(100, 0), (110, 0), (110, 10), (100, 10)], closed=True)))
    sketch = new_sketch(part_id)
    ids = [point(sketch, *p) for p in [(-10, 20), (-10, 0), (10, 0), (10, 20)]]
    for a, b in zip(ids, ids[1:]):
        line(sketch, a, b)
    _sweep(part_id, sketch, _path(part_id, STRAIGHT), 4.0, "outward")
    assert len(mesh(part_id)) == 2
    for i, y in ((2, 0), (3, 20)):
        ok(client.patch(f"/sketch/sketches/{sketch['sketch_id']}/points/{ids[i]}", json={"x": -5, "y": y}), 200)
    assert len(mesh(part_id)) == 1


def test_the_file_keeps_a_thin_sweep_and_a_solid_one_does_not_mention_it():
    part_id = new_part()
    thin = _sweep(part_id, chain_sketch(part_id, [(-5, 0), (5, 0)]), _path(part_id, CORNER), 2.0, "inward")
    square = chain_sketch(part_id, [(-5, 20), (5, 20), (5, 30), (-5, 30)], closed=True)
    solid = ok(post_sweep(part_id, square, _path(part_id, STRAIGHT)))
    assert solid["thickness"] is None and solid["thickness_direction"] == "outward"
    exported = export_native(part_id)
    by_id = {f["id"]: f for f in exported["document"]["parts"][0]["features"]}
    assert by_id[thin["id"]]["thickness"] == 2.0 and by_id[thin["id"]]["thickness_direction"] == "inward"
    assert "thickness" not in by_id[solid["id"]] and "thickness_direction" not in by_id[solid["id"]]
    before = sorted(volume(s) for s in bodies(part_id).values())
    import_native(json.loads(json.dumps(exported)))
    assert sorted(volume(s) for s in bodies(part_id).values()) == pytest.approx(before)
    assert json.dumps(export_native(part_id)["document"]) == json.dumps(exported["document"])
