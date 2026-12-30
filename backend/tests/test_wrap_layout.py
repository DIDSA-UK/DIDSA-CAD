"""Where a wrapped sketch lands, as numbers only (docs/wrap-worker-briefs.md, "Where it lands")."""

import math

import pytest

from app.document.models import ResolvedPlane
from app.document.wrap_layout import RoundFace, RoundKind, WrapLayoutError, lay_out

FRONT = ResolvedPlane(origin=(0, 0, 0), normal=(0, -1, 0), x_axis=(1, 0, 0), y_axis=(0, 0, 1))
SHAFT = RoundFace(RoundKind.CYLINDER, (0, 0, -7), (0, 0, -1), 20.0)


def plane(origin=(0, 0, 0), **changes) -> ResolvedPlane:
    values = {"origin": origin, "normal": FRONT.normal, "x_axis": FRONT.x_axis, "y_axis": FRONT.y_axis} | changes
    return ResolvedPlane(**values)


def lands(layout, x: float, y: float, up: float = 0.0):
    return layout.point(*layout.to_flat(x, y), up)[0]


def on_shaft(angle: float, height: float, radius: float = 20.0):
    """`angle` from the front (-Y), counterclockwise seen from above."""
    return pytest.approx((radius * math.sin(angle), -radius * math.cos(angle), height), abs=1e-9)


def test_a_sketch_through_the_axis_lands_on_the_side_it_faces():
    layout = lay_out(SHAFT, FRONT)
    assert lands(layout, 0, 0) == on_shaft(0, 0)
    assert lands(layout, 3, 5) == on_shaft(3 / 20, 5)
    assert lands(layout, 3, 5, up=2) == on_shaft(3 / 20, 5, radius=22)
    assert layout.period == pytest.approx(40 * math.pi)


def test_turn_mirror_and_other_side():
    assert lands(lay_out(SHAFT, FRONT, turn_degrees=30), 3, 5) == on_shaft(3 / 20 + math.pi / 6, 5)
    assert lands(lay_out(SHAFT, FRONT, mirrored=True), 3, 5) == on_shaft(-3 / 20, 5)
    # Pressed straight through to the back: still to the right in space.
    assert lands(lay_out(SHAFT, FRONT, other_side=True), 3, 5) == on_shaft(math.pi - 3 / 20, 5)


@pytest.mark.parametrize(("offset", "back"), [(1.9, False), (2.1, True), (-2.1, False), (30, True)])
def test_the_side_is_the_one_the_plane_lies_on_unless_it_is_nearly_through_the_axis(offset, back):
    layout = lay_out(SHAFT, plane(origin=(0, offset, 0)))
    assert lands(layout, 0, 0) == on_shaft(math.pi if back else 0, 0)


def test_the_line_over_the_axis_is_the_middle_line_wherever_the_origin_is():
    layout = lay_out(SHAFT, plane(origin=(4, 0, 9)))
    assert lands(layout, -4, 0) == on_shaft(0, 9)
    assert lands(layout, 0, 0) == on_shaft(4 / 20, 9)


def test_a_sketch_whose_x_runs_along_the_shaft():
    lying = plane(x_axis=(0, 0, 1), y_axis=(-1, 0, 0))
    layout = lay_out(SHAFT, lying, turn_degrees=30)
    assert lands(layout, 5, 3) == on_shaft(-3 / 20 + math.pi / 6, 5)


def test_a_sketch_leaning_along_the_axis_keeps_its_lengths():
    lean = math.radians(30)
    leaning = plane(normal=(0, -math.cos(lean), math.sin(lean)), y_axis=(0, math.sin(lean), math.cos(lean)))
    assert lands(lay_out(SHAFT, leaning), 3, 5) == on_shaft(3 / 20, 5)


def test_too_near_the_axis():
    lean = math.radians(46)
    with pytest.raises(WrapLayoutError) as refused:
        lay_out(SHAFT, plane(normal=(0, -math.cos(lean), math.sin(lean)), y_axis=(0, math.sin(lean), math.cos(lean))))
    assert refused.value.code == "wrap_sketch_not_along_axis"


@pytest.mark.parametrize("upside_down", [False, True])
def test_a_cone_is_true_at_the_origins_height_and_along_its_slope(upside_down):
    slope = math.radians(-20)
    axis, angle = ((0, 0, -1), -slope) if upside_down else ((0, 0, 1), slope)
    layout = lay_out(RoundFace(RoundKind.CONE, (0, 0, 0), axis, 20.0, half_angle=angle), plane(origin=(0, 0, 10)))
    radius = 20 + 10 * math.tan(slope)
    assert lands(layout, 3, 0) == on_shaft(3 / radius, 10, radius)
    assert lands(layout, 0, 5) == on_shaft(0, 10 + 5 * math.cos(slope), radius + 5 * math.sin(slope))
    assert lands(layout, 0, 0, up=1) == on_shaft(0, 10 - math.sin(slope), radius + math.cos(slope))


def test_a_sphere_uses_the_sketchs_own_up():
    layout = lay_out(RoundFace(RoundKind.SPHERE, (0, 0, 0), (1, 0, 0), 20.0), plane(origin=(0, 0, 10)))
    ring = math.sqrt(300)
    assert lands(layout, 3, 0) == on_shaft(3 / ring, 10, ring)
    up = math.asin(0.5) + 5 / 20
    assert lands(layout, 0, 5) == on_shaft(0, 20 * math.sin(up), 20 * math.cos(up))


def test_a_ring_lands_outside_unless_only_its_inside_is_there():
    face = RoundFace(RoundKind.TORUS, (0, 0, 0), (0, 0, 1), 5.0, ring_radius=30.0)
    outside = lay_out(face, plane(origin=(0, 0, 3)))
    assert lands(outside, 0, 0) == on_shaft(0, 3, 34)
    inside = lay_out(face, plane(origin=(0, 0, 3)), covers_height=lambda axis, v: math.cos(v) < 0)
    assert lands(inside, 0, 0) == on_shaft(0, 3, 26)
    assert lands(inside, 0, 1)[2] > 3  # up is still up


@pytest.mark.parametrize(
    ("face", "code"),
    [
        (RoundFace(RoundKind.CONE, (0, 0, 0), (0, 0, 1), 2.0, half_angle=math.radians(-20)), "wrap_past_the_end"),
        (RoundFace(RoundKind.SPHERE, (0, 0, 0), (0, 0, 1), 9.0), "wrap_past_the_end"),
        (RoundFace(RoundKind.TORUS, (0, 0, 0), (0, 0, 1), 5.0, ring_radius=30.0), "wrap_misses_face"),
    ],
)
def test_an_origin_beyond_the_face(face, code):
    with pytest.raises(WrapLayoutError) as refused:
        lay_out(face, plane(origin=(0, 0, 10)))
    assert refused.value.code == code


@pytest.mark.parametrize("kind", list(RoundKind))
def test_there_and_back_again(kind):
    face = RoundFace(kind, (1, 2, 3), (0, 0, 1), 20.0, half_angle=0.3 if kind == RoundKind.CONE else 0.0, ring_radius=50.0 if kind == RoundKind.TORUS else 0.0)
    layout = lay_out(face, plane(origin=(3, 0, 5)), turn_degrees=70, mirrored=True, other_side=True)
    p, q = layout.to_flat(4, -6)
    assert layout.to_sketch(p, q) == pytest.approx((4, -6))
    assert layout.up_of(layout.point(p, q, 1.5)[0]) == pytest.approx(1.5)
    # The volume over a square millimetre, against the change of the surface with p, q and up.
    step = 1e-5
    here, along_p, along_q = (layout.point(*at, 0.7)[0] for at in ((p, q), (p + step, q), (p, q + step)))
    side_p, side_q = ([b - a for a, b in zip(here, other, strict=True)] for other in (along_p, along_q))
    cross = [side_p[1] * side_q[2] - side_p[2] * side_q[1], side_p[2] * side_q[0] - side_p[0] * side_q[2], side_p[0] * side_q[1] - side_p[1] * side_q[0]]
    assert layout.thickness_weight(q, 0.7 - 1e-4, 0.7 + 1e-4) / 2e-4 == pytest.approx(math.hypot(*cross) / step**2, rel=1e-4)
