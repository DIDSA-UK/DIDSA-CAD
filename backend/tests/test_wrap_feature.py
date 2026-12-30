"""The Wrap feature, through the API: a sketch laid on a cylinder, cone, sphere or ring (docs/wrap-worker-briefs.md, brief A).

Volumes are compared with what they must be, and points are asked whether they are inside: walls with no thickness left inside a solid show
in neither the volume nor `BRepCheck_Analyzer`."""

import math

import pytest
from OCC.Core.BRepAdaptor import BRepAdaptor_Surface
from OCC.Core.GeomAbs import GeomAbs_BSplineSurface, GeomAbs_Plane

from tests.wrap_helpers import (
    SketchMaker,
    area,
    ball,
    bodies,
    client,
    extrude,
    faces_of,
    filleted_boss,
    is_inside,
    is_valid,
    new_part,
    offset_plane,
    post,
    ring,
    round_face,
    shaft,
    try_wrap,
    turned,
    volume,
    wrap,
)

R, H = 20.0, 0.8


def shell_volume(flat_area: float, up: float, radius: float = R) -> float:
    """A flat area on a cylinder, `up` mm thick."""
    return flat_area * abs((radius + up) ** 2 - radius**2) / (2 * radius)


def feature_of(part_id: str, feature_id: str) -> dict:
    return next(f for f in client.get(f"/document/parts/{part_id}/features").json() if f["id"] == feature_id)


def refusal(response) -> str:
    assert response.status_code == 422, response.text
    assert response.json()["detail"]["message"]
    return response.json()["detail"]["type"]


# --- volumes on a cylinder ---------------------------------------------------------------------------------------------------------------


def _rectangle(sketch):
    sketch.rectangle(-4, -5, 4, 5)


def _washer(sketch):
    sketch.circle(3, 2, 5)
    sketch.circle(3, 2, 2)


def _slanted(sketch):
    sketch.polygon([(-9, -5), (9, 1), (-3, 6)])


def _text(font: str):
    def draw(sketch):
        sketch.text("Rab8 QS&g", -20, -3, font=font, size=8)

    return draw


SHAPES = {
    "rectangle": _rectangle,
    "washer": _washer,
    "slanted": _slanted,
    "Open Sans": _text("Open Sans"),
    "Marcellus": _text("Marcellus"),
    "Arvo": _text("Arvo"),
}


def flat_area(draw) -> float:
    """What the shape holds as an ordinary Extrude of 1 mm."""
    part = new_part()
    sketch = SketchMaker(part, "XZ")
    draw(sketch)
    extrude(part, sketch, 0, 1)
    return sum(map(volume, bodies(part).values()))


@pytest.mark.parametrize("output", ["raise", "engrave"])
@pytest.mark.parametrize("in_hole", [False, True], ids=["shaft", "hole"])
@pytest.mark.parametrize("shape", SHAPES)
def test_volume_on_a_cylinder(shape, in_hole, output):
    part = new_part()
    body = shaft(part, 30, 60, bore=R) if in_hole else shaft(part, R, 60)
    before = volume(bodies(part)[body])
    face = round_face(part, body, radius=R)
    sketch = SketchMaker(part, "XZ")
    SHAPES[shape](sketch)
    wrap(part, sketch, face, output, H)
    after = bodies(part)
    assert list(after) == [body]
    assert is_valid(after[body])
    up = (H if output == "raise" else -H) * (-1 if in_hole else 1)
    wanted = shell_volume(flat_area(SHAPES[shape]), up)
    assert abs(volume(after[body]) - before) == pytest.approx(wanted, rel=2e-4)
    assert (volume(after[body]) > before) == (output == "raise")


def test_body_and_surface_stand_on_the_face():
    part = new_part()
    shaft_body = shaft(part, R, 60)
    face = round_face(part, shaft_body)
    before = volume(bodies(part)[shaft_body])
    sketch = SketchMaker(part, "XZ")
    _washer(sketch)
    solid, surface = (wrap(part, sketch, face, output, H) for output in ("body", "surface"))
    assert (solid["produces"], surface["produces"]) == ("body", "surface")
    made = bodies(part)
    flat = math.pi * (25 - 4)
    assert volume(made[solid["id"]]) == pytest.approx(shell_volume(flat, H), rel=1e-6)
    assert area(made[surface["id"]]) == pytest.approx(flat, rel=1e-6)
    assert volume(made[shaft_body]) == before
    assert all(map(is_valid, made.values()))


# --- the other faces ----------------------------------------------------------------------------------------------------------------------


def integral(function, low: float, high: float, steps: int = 2000) -> float:
    step = (high - low) / steps
    return sum(function(low + (i + 0.5) * step) for i in range(steps)) * step


SLOPE = math.radians(-35)


def _cone(part):
    return turned(part, [(0, -20), (30 - 20 * math.tan(SLOPE), -20), (30 + 15 * math.tan(SLOPE), 15), (0, 15)])


def _cone_per_area(y, d):
    return (30 + y * math.sin(SLOPE) + d * math.cos(SLOPE)) / 30


def _sphere_per_area(y, d):
    return (25 + d) ** 2 * math.cos(y / 25) / 25**2


def _ring_per_area(y, d):
    return (8 + d) * (30 + (8 + d) * math.cos(y / 8)) / (8 * 38)


OTHER_FACES = {
    "cone": (_cone, "cone", _cone_per_area),
    "sphere": (lambda part: ball(part, 25), "sphere", _sphere_per_area),
    "ring": (lambda part: ring(part, 30, 8), "torus", _ring_per_area),
}


@pytest.mark.parametrize("output", ["raise", "engrave", "body"])
@pytest.mark.parametrize("name", OTHER_FACES)
def test_volume_on_the_other_round_faces(name, output):
    make, kind, per_area = OTHER_FACES[name]
    part = new_part()
    body = make(part)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.circle(3, 1, 6)  # flat width at the height y: 2 sqrt(36 - (y - 1)^2)
    sketch.rectangle(-12, -4, -6, 5)
    made = wrap(part, sketch, round_face(part, body, kind), output, 1.0)
    low, high = (-1, 0) if output == "engrave" else (0, 1)

    def width(y):
        return 2 * math.sqrt(max(36 - (y - 1) ** 2, 0)) + (6 if -4 < y < 5 else 0)

    wanted = integral(lambda d: integral(lambda y: width(y) * per_area(y, d), -6, 8), low, high, steps=8)
    after = bodies(part)
    assert all(map(is_valid, after.values()))
    if output == "body":
        assert volume(after[body]) == before
        got = sum(volume(shape) for name_, shape in after.items() if name_.startswith(made["id"]))
    else:
        got = abs(volume(after[body]) - before)
    assert got == pytest.approx(wanted, rel=1e-3)


# --- all the way round --------------------------------------------------------------------------------------------------------------------


def _on_shaft(angle: float, height: float, radius: float) -> tuple[float, float, float]:
    """`angle` from where a sketch on XZ lands, right-handed about Z."""
    return (-radius * math.sin(angle), radius * math.cos(angle), height)


def _near_joints(turns: int):
    """Angles just before, on and just after every eighth of a turn."""
    return [k * math.pi / 4 + step for k in range(-4 * turns, 4 * turns + 1) for step in (-1e-3, 0, 1e-3)]


def _band(sketch):
    sketch.rectangle(-math.pi * R, -5, math.pi * R, 5)


@pytest.mark.parametrize("output", ["raise", "engrave"])
def test_a_band_once_round_has_no_walls_left_inside(output):
    part = new_part()
    body = shaft(part, R, 60)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    _band(sketch)
    wrap(part, sketch, round_face(part, body), output, H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    up = H if output == "raise" else -H
    assert abs(volume(shape) - before) == pytest.approx(shell_volume(2 * math.pi * R * 10, up), rel=1e-6)
    assert len(faces_of(shape)) == 7
    for angle in _near_joints(1):
        assert is_inside(shape, _on_shaft(angle, 0.3, R + up / 2)) == (output == "raise"), angle


@pytest.mark.parametrize("output", ["raise", "engrave"])
def test_three_turns_have_no_walls_left_inside(output):
    part = new_part()
    body = shaft(part, R, 80)
    before = volume(bodies(part)[body])
    half = 3 * math.pi * R
    sketch = SketchMaker(part, "XZ")
    sketch.polygon([(-half, -32), (half, 28), (half, 32), (-half, -28)])
    wrap(part, sketch, round_face(part, body), output, H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    up = H if output == "raise" else -H
    assert abs(volume(shape) - before) == pytest.approx(shell_volume(2 * half * 4, up), rel=1e-6)
    for angle in _near_joints(3)[2:-2]:
        height = angle * R * 60 / (2 * half)
        assert is_inside(shape, _on_shaft(angle, height, R + up / 2)) == (output == "raise"), angle
        assert is_inside(shape, _on_shaft(angle, height + 5, R + up / 2)) == (output == "engrave"), angle


def test_eighty_squares_all_round():
    part = new_part()
    body = shaft(part, R, 60)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    for i in range(20):
        for j in range(4):
            x, y = (i - 10) * 6.2, j * 8 - 14
            sketch.rectangle(x, y, x + 4, y + 4)
    wrap(part, sketch, round_face(part, body), "raise", H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert volume(shape) - before == pytest.approx(shell_volume(80 * 16, H), rel=1e-6)


def test_shapes_that_touch_overlap_or_meet_at_a_corner_are_one():
    part = new_part()
    body = shaft(part, R, 60)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 0, 4)
    sketch.circle(6, 0, 4)  # overlaps
    wrap(part, sketch, round_face(part, body), "raise", H)
    shape = bodies(part)[body]
    lens = 2 * 16 * math.acos(6 / 8) - 3 * math.sqrt(64 - 36)
    assert volume(shape) - before == pytest.approx(shell_volume(2 * math.pi * 16 - lens, H), rel=1e-4)
    for angle in (2 / R, 2.999 / R, 3 / R, 3.001 / R, 4 / R):
        assert is_inside(shape, _on_shaft(angle, 0.1, R + H / 2))
    assert is_valid(shape)


# --- where it lands -----------------------------------------------------------------------------------------------------------------------


def _shaft_about(part: str, axis: str) -> str:
    plane = {"x": "YZ", "y": "XZ", "z": "XY"}[axis]
    sketch = SketchMaker(part, plane)
    sketch.circle(0, 0, R)
    return extrude(part, sketch, -30, 30)


def _add(*vectors):
    return tuple(map(sum, zip(*vectors, strict=True)))


def _times(k, vector):
    return tuple(k * c for c in vector)


X, Y, Z = (1, 0, 0), (0, 1, 0), (0, 0, 1)
MINUS_X, MINUS_Y = (-1, 0, 0), (0, -1, 0)
# plane, its offset, the shaft's axis: up along the shaft, right across it, the side it lands on, and how much of the sketch's (3, 5) goes
# up and to the right.
PLACES = {
    "XZ": ("XZ", 0, "z", Z, MINUS_X, Y, 5, 3),
    "YZ": ("YZ", 0, "z", Z, Y, X, 5, 3),
    "XY, shaft along x": ("XY", 0, "x", X, Y, Z, 3, 5),
    "XY, shaft along y": ("XY", 0, "y", Y, X, Z, 5, 3),
    "XZ, behind": ("XZ", -30, "z", Z, MINUS_X, MINUS_Y, 5, 3),
    "XZ, in front": ("XZ", 30, "z", Z, MINUS_X, Y, 5, 3),
}


@pytest.mark.parametrize("placing", [{}, {"other_side": True}, {"turn_degrees": 40}, {"mirrored": True}], ids=str)
@pytest.mark.parametrize("place", PLACES)
def test_where_a_small_square_lands(place, placing):
    plane, offset, axis, up, right, side, along, across = PLACES[place]
    part = new_part()
    body = _shaft_about(part, axis)
    face = round_face(part, body)
    sketch = SketchMaker(part, offset_plane(part, plane, offset) if offset else plane)
    sketch.rectangle(2.5, 4.5, 3.5, 5.5)
    wrap(part, sketch, face, "raise", H, **placing)
    shape = bodies(part)[body]
    if "mirrored" in placing:  # the sketch's x is what swaps
        along, across = (-3, 5) if axis == "x" else (5, -3)
    if "other_side" in placing:
        side = _times(-1, side)

    def at(d_along: float, d_across: float, radius: float):
        around = (across + d_across) / R
        place = _add(_times(math.cos(around), side), _times(math.sin(around), right))
        if "turn_degrees" in placing:
            t = math.radians(40)
            sideways = (up[1] * place[2] - up[2] * place[1], up[2] * place[0] - up[0] * place[2], up[0] * place[1] - up[1] * place[0])
            place = _add(_times(math.cos(t), place), _times(math.sin(t), sideways))
        return _add(_times(radius, place), _times(along + d_along, up))

    assert is_inside(shape, at(0, 0, R + H - 0.01))
    assert not is_inside(shape, at(0, 0, R + H + 0.01))
    for sign in (-1, 1):
        assert is_inside(shape, at(sign * 0.49, 0, R + H / 2)) and is_inside(shape, at(0, sign * 0.49, R + H / 2))
        assert not is_inside(shape, at(sign * 0.51, 0, R + H / 2)) and not is_inside(shape, at(0, sign * 0.51, R + H / 2))


# --- trimmed by the face ------------------------------------------------------------------------------------------------------------------


def _drilled_shaft(part: str, hole: float = 6.0) -> str:
    """A shaft with a hole right through it along Y."""
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 0, hole)
    extrude(part, sketch, -40, 40, cut=body)
    return body


def _over_the_hole(x: float, z: float) -> bool:
    return (R * math.sin(x / R)) ** 2 + z**2 < 36


def test_raised_at_the_end_of_a_shaft_stops_there():
    part = new_part()
    body = shaft(part, R, 60)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 30, 5)
    wrap(part, sketch, round_face(part, body), "raise", H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert volume(shape) - before == pytest.approx(shell_volume(math.pi * 12.5, H), rel=1e-5)


def test_raised_at_a_cross_hole_leaves_the_hole_clear():
    part = new_part()
    body = _drilled_shaft(part)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-9, -4, 9, 4)
    wrap(part, sketch, round_face(part, body), "raise", H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    left = integral(lambda z: 2 * (9 - R * math.asin(math.sqrt(36 - z**2) / R)), -4, 4)
    assert volume(shape) - before == pytest.approx(shell_volume(left, H), rel=1e-4)
    # Nothing of it is left hanging in the hole, just under the face.
    edge = math.asin(6 / R)
    for depth in (0.02, 0.1, 0.19):
        assert not is_inside(shape, _on_shaft(edge - 1e-4, 0.0, R - depth))


@pytest.mark.parametrize("shoulder", [False, True])
@pytest.mark.parametrize("hole", [2.0, 2.5])
def test_raised_all_round_a_cross_hole(hole, shoulder):
    part = new_part()
    corners = [(0, -20), (R, -20), (R, 6), (26, 6), (26, 20), (0, 20)]
    body = turned(part, corners) if shoulder else shaft(part, R, 40)
    drill = SketchMaker(part, "XZ")
    drill.circle(0, 2, hole)
    extrude(part, drill, -40, 40, cut=body)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-5, -4, 5, 16)
    wrap(part, sketch, round_face(part, body, radius=R), "raise", H, other_side=True)
    shape = bodies(part)[body]
    assert is_valid(shape)
    in_hole = integral(lambda z: 2 * R * math.asin(math.sqrt(hole**2 - z**2) / R), -hole, hole)
    assert volume(shape) - before == pytest.approx(shell_volume(10 * (10 if shoulder else 20) - in_hole, H), rel=1e-4)


def test_raised_under_an_overhang_fills_up_to_it():
    part = new_part()
    body = turned(part, [(0, -20), (R, -20), (R, 6), (26, 4), (26, 20), (0, 20)])  # the shoulder leans over the face, 1 down for 3 out
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-5, -4, 5, 14)
    wrap(part, sketch, round_face(part, body, radius=R), "raise", H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    # 10 mm at the face is an angle of 10/R, and h up it reaches from -4 to 6 - h/3.
    assert volume(shape) - before == pytest.approx(integral(lambda h: 10 / R * (R + h) * (10 - h / 3), 0, H), rel=1e-5)


def test_engraved_across_a_cross_hole_leaves_no_slivers():
    part = new_part()
    body = _drilled_shaft(part)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-9, -4, 9, 4)
    wrap(part, sketch, round_face(part, body), "engrave", H)
    shape = bodies(part)[body]
    assert is_valid(shape)

    def left_at(depth):  # the hole is as wide in the depth, but a turn there is shorter
        radius = R - depth
        return integral(lambda z: 2 * (9 / R - math.asin(math.sqrt(36 - z**2) / radius)), -4, 4, 400) * radius

    assert before - volume(shape) == pytest.approx(integral(left_at, 0, H, 20), rel=1e-4)
    for z in (-3.9, 0, 3.9):
        wall = math.asin(math.sqrt(36 - z**2) / (R - H / 2))
        for angle in (wall + 1e-3, wall + 0.01, 9 / R - 1e-3):
            assert not is_inside(shape, _on_shaft(angle, z, R - H / 2))


def test_engraved_up_to_a_shoulder_does_not_cut_into_it():
    part = new_part()
    body = turned(part, [(0, -20), (R, -20), (R, 6), (26, 6), (26, 20), (0, 20)])
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-5, -4, 5, 16)
    wrap(part, sketch, round_face(part, body, radius=R), "engrave", H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert before - volume(shape) == pytest.approx(shell_volume(10 * 10, -H), rel=1e-6)
    assert is_inside(shape, _on_shaft(0, 6.1, R - H / 2))


def test_engraved_off_the_end_of_a_shaft_runs_out():
    part = new_part()
    body = shaft(part, R, 60)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 30, 5)
    wrap(part, sketch, round_face(part, body), "engrave", H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert before - volume(shape) == pytest.approx(shell_volume(math.pi * 12.5, -H), rel=1e-5)


@pytest.mark.parametrize("inwards", [True, False], ids=["undercut end", "end leaning out"])
def test_raised_at_a_slanted_end_has_nothing_hanging_below(inwards):
    """The end of the shaft is a hollow or a pointed cone, so just under the face there is no material past its edge, or more of it."""
    part = new_part()
    body = turned(part, [(0, -20), (R, -20), (R, 10), (0, 30 if not inwards else -5)])
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-5, 0, 5, 20)
    wrap(part, sketch, round_face(part, body), "raise", H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert volume(shape) - before == pytest.approx(shell_volume(100, H), rel=1e-4)
    if inwards:
        assert not is_inside(shape, _on_shaft(0, 9.99, R - 0.15))
    assert not is_inside(shape, _on_shaft(0, 10.01, R + H / 2))


def test_on_a_thin_tube():
    part = new_part()
    body = shaft(part, R, 60, bore=R - 0.3)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    _washer(sketch)
    wrap(part, sketch, round_face(part, body, radius=R), "raise", H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert volume(shape) - before == pytest.approx(shell_volume(math.pi * 21, H), rel=1e-4)


# --- building on it -----------------------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("output", ["raise", "engrave"])
def test_a_boss_and_a_hole_through_it(output):
    part = new_part()
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    sketch.text("Rag", -8, -3, font="Marcellus", size=8)
    wrap(part, sketch, round_face(part, body), output, H)
    start = volume(bodies(part)[body])
    block = SketchMaker(part, "XZ")
    block.rectangle(-3, -4, 3, 4)
    extrude(part, block, 10, 26, onto=body)
    with_block = bodies(part)
    assert list(with_block) == [body] and is_valid(with_block[body])
    assert volume(with_block[body]) > start + 6 * 8 * 5
    drill = SketchMaker(part, "XZ")
    drill.circle(4, 0, 2.5)
    extrude(part, drill, -40, 40, cut=body)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert not is_inside(shape, (-4, 0, 0))


def test_straight_sides_are_planes():
    part = new_part()
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    _rectangle(sketch)
    wrap(part, sketch, round_face(part, body), "raise", H)
    kinds = [BRepAdaptor_Surface(face).GetType() for face in faces_of(bodies(part)[body])]
    assert kinds.count(GeomAbs_Plane) == 2 + 4
    assert GeomAbs_BSplineSurface not in kinds


def test_a_body_is_a_target_for_later_features_and_a_raise_can_be_repeated():
    part = new_part()
    body = shaft(part, R, 60)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    _rectangle(sketch)
    face = round_face(part, body)
    alone = wrap(part, sketch, face, "body", 3.0, other_side=True)["id"]
    raised = wrap(part, sketch, face, "raise", H)["id"]
    drill = SketchMaker(part, "XZ")
    drill.circle(0, 0, 1)
    extrude(part, drill, -40, 0, cut=alone)
    assert volume(bodies(part)[alone]) < shell_volume(80, 3.0) - 9
    pattern = {"pattern_type": "circular", "source_body_ids": [], "tool_feature_id": raised, "axis": {"fixed_axis": "z"}, "count_angular": 4, "merge": "fuse_into_one"}
    post(f"/document/parts/{part}/pattern-features", pattern)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert volume(shape) - before == pytest.approx(4 * shell_volume(80, H), rel=1e-4)


@pytest.mark.parametrize("shapes", [1, 2])
def test_a_wrapped_surface_can_be_thickened(shapes):
    part = new_part()
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 0, 4)
    if shapes == 2:
        sketch.rectangle(10, -5, 18, 5)
    surface = wrap(part, sketch, round_face(part, body), "surface")["id"]
    thick = post(f"/document/parts/{part}/thicken-features", {"surface_feature_id": surface, "thickness": 1.0})["id"]
    made = [shape for name, shape in bodies(part).items() if name.startswith(thick)]
    assert len(made) == shapes and all(map(is_valid, made))
    flat = 16 * math.pi + (80 if shapes == 2 else 0)
    assert sum(map(volume, made)) == pytest.approx(shell_volume(flat, 1.0), rel=1e-3)


# --- faces and sketches that do not stand the usual way ------------------------------------------------------------------------------------


@pytest.mark.parametrize("output", ["raise", "engrave"])
@pytest.mark.parametrize("drilled", [False, True])
def test_a_ball_is_the_same_from_every_side(output, drilled):
    """The kernel measures a ball round Z, a wrap round the sketch's own y: on XY those lie across each other."""
    changes = []
    for plane in ("XY", "XZ", "YZ"):
        part = new_part()
        body = ball(part, 25)
        if drilled:
            drill = SketchMaker(part, plane)
            drill.circle(4, 3, 3)
            extrude(part, drill, -40, 40, cut=body)
        before = volume(bodies(part)[body])
        sketch = SketchMaker(part, plane)
        sketch.rectangle(-9, -6, 11, 8)
        wrap(part, sketch, round_face(part, body, "sphere"), output, 1.0)
        assert is_valid(bodies(part)[body])
        changes.append(volume(bodies(part)[body]) - before)
    assert changes == pytest.approx([changes[1]] * 3, rel=1e-5)
    assert abs(changes[0]) > (200 if drilled else 250)


def _small_hole(part, plane, body):
    drill = SketchMaker(part, {"XY": "XZ", "XZ": "XY"}[plane])  # along the sketch's y, through both poles
    drill.circle(0, 0, 2)
    extrude(part, drill, -40, 40, cut=body)


def _text_pocket(part, plane, body):
    pocket = SketchMaker(part, plane)
    pocket.text("R8", -6, -3, size=6, font="Arvo")  # its corners need only meet within 5e-6 mm
    extrude(part, pocket, 0, 40, cut=body)


@pytest.mark.parametrize("cut", [_small_hole, _text_pocket])
def test_a_cut_ball_is_the_same_from_every_side(cut):
    changes = []
    for plane in ("XY", "XZ"):
        part = new_part()
        body = ball(part, 25)
        cut(part, plane, body)
        before = volume(bodies(part)[body])
        sketch = SketchMaker(part, plane)
        sketch.rectangle(-9, -6, 11, 8)
        wrap(part, sketch, round_face(part, body, "sphere"), "raise", 1.0)
        assert is_valid(bodies(part)[body])
        changes.append(volume(bodies(part)[body]) - before)
    assert changes[0] == pytest.approx(changes[1], rel=1e-4)


def test_a_dome_from_above():
    part = new_part()
    body = ball(part, 25)
    lower = SketchMaker(part, "XZ")
    lower.rectangle(-40, -40, 40, 0)
    extrude(part, lower, -40, 40, cut=body)
    sketch = SketchMaker(part, "XY")
    sketch.circle(3, 10, 6)
    face = round_face(part, body, "sphere")
    answer = unrolled(part, face, sketch)
    assert answer["period"] is None
    assert _extent(answer["outline"][0])[:2] == pytest.approx((-12.5 * math.pi, 12.5 * math.pi))  # a quarter turn to each side
    surface = wrap(part, sketch, face, "surface")["id"]
    whole = new_part()
    sketch = SketchMaker(whole, "XZ")
    ball(whole, 25)
    sketch.circle(3, 10, 6)
    same = wrap(whole, sketch, round_face(whole, next(iter(bodies(whole))), "sphere"), "surface")["id"]
    assert area(bodies(part)[surface]) == pytest.approx(area(bodies(whole)[same]), rel=1e-9)


@pytest.mark.parametrize("height", [0.0, 12.0])
def test_on_the_rounding_at_the_foot_of_a_boss(height):
    part = new_part()
    body = filleted_boss(part, height)
    face = round_face(part, body, "torus")
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-2, height - 3, 2, height - 2)
    low, high = _extent(unrolled(part, face, sketch)["outline"][0])[2:]
    assert high - low == pytest.approx(5 * math.pi / 2) and low < height - 3 and high > height - 2
    for output in ("raise", "engrave"):
        before = volume(bodies(part)[body])
        made = wrap(part, sketch, face, output, 0.5)
        shape = bodies(part)[body]
        assert is_valid(shape)
        assert (volume(shape) - before) * (1 if output == "raise" else -1) == pytest.approx(2, rel=0.12)  # 4 mm2, half a mm
        assert client.delete(f"/document/parts/{part}/features/{made['id']}").status_code in (200, 204)


def test_a_ball_and_a_cone_away_from_the_sketchs_origin():
    changes = []
    for height in (0, 100):
        part = new_part()
        body = ball(part, 20, height)
        before = volume(bodies(part)[body])
        sketch = SketchMaker(part, "XZ")
        sketch.circle(0, height, 4)
        wrap(part, sketch, round_face(part, body, "sphere"), "raise", H)
        assert is_inside(bodies(part)[body], _on_shaft(0, height, 20 + H / 2))
        changes.append(volume(bodies(part)[body]) - before)
    assert changes[0] == pytest.approx(changes[1], rel=1e-6)
    part = new_part()
    body = turned(part, [(0, 10), (5, 10), (35, 40), (0, 40)])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-2, 20, 2, 24)
    wrap(part, sketch, round_face(part, body, "cone"), "raise", H)
    # True at the height in the middle of the face (25): one mm lower on the drawing is one mm lower along the cone.
    height = 25 - 3 * math.cos(math.radians(45))
    assert is_inside(bodies(part)[body], _on_shaft(0, height, height - 5 + 0.5))


def test_engraving_a_cone_deeper_than_it_is_at_the_sketchs_origin():
    part = new_part()
    body = turned(part, [(0, 3), (5, 3), (35, 33), (0, 33)])  # as wide as it is high above z = -2
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-0.3, 20, 0.3, 24)
    wrap(part, sketch, round_face(part, body, "cone"), "engrave", 3.0)
    shape = bodies(part)[body]
    assert is_valid(shape)
    slope = math.sin(math.radians(45))
    # 0.6 mm at the origin, where the radius is 2, is an angle of 0.3; `along` the cone the radius is 2 + along * slope.
    expected = integral(lambda along: 0.3 * ((2 + along * slope) * 3 - slope * 4.5), 20, 24)
    assert before - volume(shape) == pytest.approx(expected, rel=1e-5)


def test_copies_of_a_shape_that_ends_at_a_hollow_end_have_no_burr():
    part = new_part()
    body = turned(part, [(0, -20), (R, -20), (R, 10), (0, 0)])
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-5, 8, 5, 10)
    raised = wrap(part, sketch, round_face(part, body), "raise", H)["id"]
    pattern = {"pattern_type": "circular", "source_body_ids": [], "tool_feature_id": raised, "axis": {"fixed_axis": "z"}, "count_angular": 2, "merge": "fuse_into_one"}
    post(f"/document/parts/{part}/pattern-features", pattern)
    assert volume(bodies(part)[body]) - before == pytest.approx(2 * shell_volume(20, H), rel=1e-5)


def test_engraved_up_to_a_shoulder_that_leans_over_leaves_it_whole():
    part = new_part()
    body = turned(part, [(0, -20), (R, -20), (R, 6), (26, 4), (26, 20), (0, 20)])
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-5, 4, 5, 16)
    wrap(part, sketch, round_face(part, body, radius=R), "engrave", H)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert before - volume(shape) == pytest.approx(shell_volume(20, -H), rel=1e-5)
    assert is_inside(shape, _on_shaft(0, 5.99, R + 0.1))


def test_flat_faces_stay_flat_when_something_is_added_later():
    part = new_part()
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 3, 4)
    wrap(part, sketch, round_face(part, body), "raise", H)
    boss = SketchMaker(part, offset_plane(part, "XY", 29))
    boss.circle(0, 0, 5)
    extrude(part, boss, 0, 8, onto=body)
    kinds = [BRepAdaptor_Surface(face).GetType() for face in faces_of(bodies(part)[body])]
    assert kinds.count(GeomAbs_Plane) == 3


def test_an_edit_is_checked_as_the_part_was_at_its_turn():
    part = new_part()
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    sketch.rectangle(-4, -5, 4, 5)
    made = wrap(part, sketch, round_face(part, body), "raise", H)["id"]
    slot = SketchMaker(part, "XZ")
    slot.rectangle(-40, 10, 40, 12)
    extrude(part, slot, -40, 40, cut=body)
    assert len(bodies(part)) == 2
    changed = client.patch(f"/document/parts/{part}/wrap-features/{made}", json={"height": 1.5})
    assert changed.status_code == 200, changed.text
    assert not feature_of(part, made)["warnings"]


# --- refusals -----------------------------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("make", "kind", "draw", "output", "height", "code"),
    [
        (lambda part: shaft(part, R, 60), "flat", _rectangle, "raise", H, "wrap_face_not_supported"),
        (lambda part: _shaft_about(part, "y"), "cylinder", _rectangle, "raise", H, "wrap_sketch_not_along_axis"),
        (lambda part: shaft(part, R, 60), "cylinder", lambda s: s.rectangle(-70, -5, 70, 5), "raise", H, "wrap_overlaps_itself"),
        (lambda part: shaft(part, R, 60), "cylinder", _rectangle, "engrave", R, "wrap_too_deep"),
        (lambda part: shaft(part, 30, 60, bore=R), "bore", _rectangle, "raise", R, "wrap_too_deep"),
        (lambda part: ring(part, 30, 8), "torus", _rectangle, "engrave", 8, "wrap_too_deep"),
        (lambda part: turned(part, [(0, -20), (30, -20), (0, 20)]), "cone", lambda s: s.circle(0, 24, 5), "raise", H, "wrap_past_the_end"),
        (lambda part: ball(part, 25), "sphere", lambda s: s.rectangle(-2, 0, 2, 35.5), "raise", H, "wrap_past_the_end"),
        (lambda part: shaft(part, R, 60), "cylinder", lambda s: s.circle(0, 50, 5), "raise", H, "wrap_misses_face"),
        (lambda part: shaft(part, R, 60), "cylinder", lambda s: s.circle(0, 50, 5), "engrave", H, "wrap_misses_face"),
    ],
)
def test_refused(make, kind, draw, output, height, code):
    part = new_part()
    body = make(part)
    if kind == "flat":
        kinds = [BRepAdaptor_Surface(face).GetType() for face in faces_of(bodies(part)[body])]
        face = {"body_id": body, "shape_type": "face", "index": kinds.index(GeomAbs_Plane)}
    else:
        face = round_face(part, body, "cylinder", radius=R) if kind == "bore" else round_face(part, body, kind)
    count = len(client.get(f"/document/parts/{part}/features").json())
    sketch = SketchMaker(part, "XZ")
    draw(sketch)
    assert refusal(try_wrap(part, sketch, face, output, height)) == code
    assert len(client.get(f"/document/parts/{part}/features").json()) == count + 1  # only the sketch


def test_wrong_requests():
    part = new_part()
    body = shaft(part, R, 60)
    face = round_face(part, body)
    empty = SketchMaker(part, "XZ")
    assert try_wrap(part, empty, face, "raise").status_code == 400
    sketch = SketchMaker(part, "XZ")
    _rectangle(sketch)
    assert try_wrap(part, sketch, face, "raise", 0).status_code == 422
    assert try_wrap(part, sketch, face, "emboss").status_code == 422
    assert try_wrap(part, sketch, face | {"index": 99}, "raise").json()["detail"]["type"] == "missing_reference"
    surface = wrap(part, sketch, face, "surface")
    on_surface = {"body_id": surface["id"], "shape_type": "face", "index": 0}
    assert refusal(try_wrap(part, sketch, on_surface, "raise")) == "wrap_face_not_supported"
    wrap(part, sketch, on_surface, "body")


# --- editing, saving, rebuilding ----------------------------------------------------------------------------------------------------------


def test_edited_and_refused_edits_change_nothing():
    part = new_part()
    body = shaft(part, R, 60)
    before = volume(bodies(part)[body])
    sketch = SketchMaker(part, "XZ")
    _rectangle(sketch)
    second = sketch.circle(15, 0, 3)
    made = wrap(part, sketch, round_face(part, body), "raise", H)
    url = f"/document/parts/{part}/wrap-features/{made['id']}"
    changed = client.patch(url, json={"output": "engrave", "height": 0.5, "turn_degrees": 25.0, "mirrored": True, "other_side": True})
    assert changed.status_code == 200, changed.text
    assert (changed.json()["output"], changed.json()["height"], changed.json()["turn_degrees"]) == ("engrave", 0.5, 25.0)
    flat = 80 + 9 * math.pi
    assert before - volume(bodies(part)[body]) == pytest.approx(shell_volume(flat, -0.5), rel=1e-4)
    picked = [{"sketch_id": sketch.url.rsplit("/", 1)[1], "entity_type": "circle", "entity_id": second}]
    assert client.patch(url, json={"profile_refs": picked, "mirrored": False}).status_code == 200
    assert before - volume(bodies(part)[body]) == pytest.approx(shell_volume(9 * math.pi, -0.5), rel=1e-4)
    stored = feature_of(part, made["id"])
    assert refusal(client.patch(url, json={"height": 50})) == "wrap_too_deep"
    assert feature_of(part, made["id"]) == stored
    assert client.patch(f"/document/parts/{part}/wrap-features/{body}", json={}).status_code == 404


def _resize(sketch: SketchMaker, circle: str, radius: float) -> None:
    drawn = next(e for e in client.get(f"{sketch.url}/circles").json() if e["id"] == circle)
    centre = client.get(f"{sketch.url}/points/{drawn['center_point_id']}").json()
    response = client.patch(f"{sketch.url}/points/{drawn['radius_point_id']}", json={"x": centre["x"], "y": centre["y"] + radius})
    assert response.status_code == 200, response.text


def test_it_follows_the_sketch_and_the_shaft_and_says_when_it_is_left_out():
    part = new_part()
    round_sketch = SketchMaker(part, "XY")
    rim = round_sketch.circle(0, 0, R)
    body = extrude(part, round_sketch, -30, 30)
    sketch = SketchMaker(part, "XZ")
    disc = sketch.circle(0, 0, 4)
    made = wrap(part, sketch, round_face(part, body), "raise", H)

    _resize(sketch, disc, 5)
    assert volume(bodies(part)[body]) == pytest.approx(math.pi * R**2 * 60 + shell_volume(25 * math.pi, H), rel=1e-6)
    _resize(round_sketch, rim, 25)
    shape = bodies(part)[body]
    assert is_valid(shape)
    assert volume(shape) == pytest.approx(math.pi * 625 * 60 + shell_volume(25 * math.pi, H, radius=25), rel=1e-6)

    _resize(sketch, disc, 90)  # runs into itself
    assert volume(bodies(part)[body]) == pytest.approx(math.pi * 625 * 60, rel=1e-9)
    (warning,) = feature_of(part, made["id"])["warnings"]
    assert warning.startswith("wrap_overlaps_itself: ") and warning.endswith("so this Wrap is left out.")
    _resize(sketch, disc, 5)
    assert feature_of(part, made["id"])["warnings"] == []


def test_saved_and_opened_again():
    from app.document.store import get_document, replace_document
    from app.sketch.store import all_sketches, replace_all_sketches

    saved_document, saved_sketches = get_document(), dict(all_sketches())
    try:
        part = new_part()
        body = shaft(part, R, 60)
        sketch = SketchMaker(part, "XZ")
        sketch.text("Ag", 0, 0, size=6.0)
        made = wrap(part, sketch, round_face(part, body), "engrave", H, turn_degrees=33.0, mirrored=True, other_side=True)
        wanted = volume(bodies(part)[body])
        exported = client.get("/document/export/native").json()
        assert client.post("/document/import/native", json=exported).status_code == 200
        assert feature_of(part, made["id"]) == feature_of(part, made["id"]) | {k: v for k, v in made.items() if k != "locked"}
        assert volume(bodies(part)[body]) == pytest.approx(wanted, rel=1e-9)
    finally:
        replace_document(saved_document)
        replace_all_sketches(saved_sketches)


def test_deleting_the_shaft_takes_the_wrap_with_it():
    part = new_part()
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    _rectangle(sketch)
    made = wrap(part, sketch, round_face(part, body), "body")
    assert client.delete(f"/document/parts/{part}/features/{body}/cascade").status_code == 200
    assert made["id"] not in [f["id"] for f in client.get(f"/document/parts/{part}/features").json()]


# --- the face unrolled --------------------------------------------------------------------------------------------------------------------


def unrolled(part: str, face: dict, sketch: SketchMaker) -> dict:
    response = client.get(f"/document/parts/{part}/bodies/{face['body_id']}/faces/{face['index']}/unrolled", params={"sketch_feature_id": sketch.id})
    assert response.status_code == 200, response.text
    return response.json()


def _extent(line) -> tuple[float, float, float, float]:
    return (min(p[0] for p in line), max(p[0] for p in line), min(p[1] for p in line), max(p[1] for p in line))


def test_unrolled_shaft_with_a_hole_through_it():
    part = new_part()
    body = _drilled_shaft(part)
    answer = unrolled(part, round_face(part, body), SketchMaker(part, "XZ"))
    assert answer["period"] == pytest.approx(2 * math.pi * R)
    outer = max(answer["outline"], key=lambda line: _extent(line)[1])
    half = math.pi * R
    assert _extent(outer) == pytest.approx((-half, half, -30, 30), abs=1e-6)
    (hole,) = [line for line in answer["outline"] if _extent(line)[1] < 7]
    across = R * math.asin(6 / R)
    assert _extent(hole) == pytest.approx((-across, across, -6, 6), abs=0.03)
    for line in answer["outline"]:
        assert line[0] == line[-1]
    for x, z in hole:
        assert (R * math.sin(x / R)) ** 2 + z**2 == pytest.approx(36, abs=0.05)


def test_unrolled_part_of_a_turn_has_no_period():
    part = new_part()
    sketch = SketchMaker(part, "YZ")
    sketch.rectangle(0, -10, R, 10)
    body = post(f"/document/parts/{part}/revolve-features", {"sketch_feature_id": sketch.id, "axis": {"fixed_axis": "z"}, "angle": 90, "mode": "boss"})["id"]
    answer = unrolled(part, round_face(part, body), SketchMaker(part, "XZ"))
    assert answer["period"] is None
    (line,) = answer["outline"]
    low, high, bottom, top = _extent(line)
    assert (bottom, top) == pytest.approx((-10, 10)) and high - low == pytest.approx(R * math.pi / 2)
    assert min(abs(low), abs(high)) == pytest.approx(0, abs=1e-6)  # it starts at the sketch's side


def test_unrolling_refuses_like_the_wrap():
    part = new_part()
    body = shaft(part, R, 60)
    across = SketchMaker(part, "XY")
    face = round_face(part, body)
    url = f"/document/parts/{part}/bodies/{body}/faces/{{}}/unrolled"
    assert refusal(client.get(url.format(face["index"]), params={"sketch_feature_id": across.id})) == "wrap_sketch_not_along_axis"
    codes = {refusal(client.get(url.format(i), params={"sketch_feature_id": SketchMaker(part, "XZ").id})) for i in range(3) if i != face["index"]}
    assert codes == {"wrap_face_not_supported"}
    assert client.get(url.format(face["index"]), params={"sketch_feature_id": body}).status_code == 400


# --- a wrap that is a surface is no body to cut or add to ------------------------------------------------------------------------------------


def _box_on(part: str, target: str, kind: str):
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 0, 2)
    body = {"sketch_feature_id": sketch.id, "extrude_type": kind, "start_distance": -50, "end_distance": 50, "target_body_ids": [target]}
    return client.post(f"/document/parts/{part}/extrude-features", json=body)


@pytest.mark.parametrize("kind", ["cut", "boss"])
def test_a_wrapped_surface_is_no_target(kind):
    """It was taken, and the surface was gone from the model."""
    part = new_part()
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 0, 4)
    surface = wrap(part, sketch, round_face(part, body), "surface")["id"]
    refused = _box_on(part, surface, kind)
    assert refused.status_code == 400 and "surface" in refused.json()["detail"]
    assert surface in bodies(part)


@pytest.mark.parametrize("use", ["merge", "tool", "split"])
def test_a_wrapped_body_that_is_joined_or_split_cannot_become_a_surface(use):
    part = new_part()
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 0, 4)
    made = wrap(part, sketch, round_face(part, body), "body")["id"]
    kind, fields = {
        "merge": ("merge", {"body_ids": [body, made]}),
        "tool": ("boolean", {"operation": "subtract", "target_body_ids": [body], "tool_body_ids": [made]}),
        "split": ("split", {"target_body_id": made, "tool": {"plane_ref": {"fixed_plane": "XY"}}}),
    }[use]
    post(f"/document/parts/{part}/{kind}-features", fields)
    changed = client.patch(f"/document/parts/{part}/wrap-features/{made}", json={"output": "surface"})
    assert refusal(changed) == "wrap_solid_in_use"


def test_a_wrapped_body_that_is_cut_cannot_become_a_surface():
    part = new_part()
    body = shaft(part, R, 60)
    sketch = SketchMaker(part, "XZ")
    sketch.circle(0, 0, 4)
    made = wrap(part, sketch, round_face(part, body), "body")["id"]
    url = f"/document/parts/{part}/wrap-features/{made}"
    assert client.patch(url, json={"output": "surface"}).status_code == 200
    assert client.patch(url, json={"output": "body"}).status_code == 200
    assert _box_on(part, made, "cut").status_code == 201
    assert refusal(client.patch(url, json={"output": "surface"})) == "wrap_solid_in_use"
    assert client.patch(url, json={"height": 2.0}).status_code == 200
    assert made in bodies(part)
