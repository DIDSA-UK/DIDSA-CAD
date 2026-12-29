"""Offset Entities v2 (on-device feedback: "offset should allow the
selection of multiple entities and should operate intuitively. eg offset
two connected lines results in two connected lines... if the origin lines
are connected, the offset lines should be connected effectively trimming
or extending the new lines to their intersect"):
`app.sketch.models.Sketch.offset_chain` and its own corner-join helper.

Entirely OCCT-free pure 2D math, same as `test_feature_offset_entities.py`
(this file's own single-entity sibling) - every test here runs for real in
this sandbox.
"""

import itertools
import math

import pytest

from app.sketch.intersections import circle_vs_circle, line_vs_circle, line_vs_line
from app.sketch.models import Plane, Sketch


def _make_line(sketch: Sketch, x1, y1, x2, y2):
    p1 = sketch.add_point(x1, y1)
    p2 = sketch.add_point(x2, y2)
    return sketch.add_line(p1.id, p2.id)


def _make_arc(sketch: Sketch, cx, cy, radius, start_angle, end_angle):
    center = sketch.add_point(cx, cy)
    start = sketch.add_point(cx + radius * math.cos(start_angle), cy + radius * math.sin(start_angle))
    return sketch.add_arc(center.id, start.id, end_angle=end_angle)


def _make_circle(sketch: Sketch, cx, cy, radius):
    center = sketch.add_point(cx, cy)
    radius_point = sketch.add_point(cx + radius, cy)
    return sketch.add_circle(center.id, radius_point.id)


# --- line_vs_line (the one new pure-geometry primitive this feature adds) -


def test_line_vs_line_crosses_at_the_expected_point():
    assert line_vs_line((0.0, 0.0), (10.0, 0.0), (5.0, -5.0), (5.0, 5.0)) == pytest.approx((5.0, 0.0))


def test_line_vs_line_returns_none_for_parallel_lines():
    assert line_vs_line((0.0, 0.0), (10.0, 0.0), (0.0, 1.0), (10.0, 1.0)) is None


def test_line_vs_line_is_unclipped_unlike_line_vs_segment():
    # Both segments' own spans are nowhere near each other, but their
    # infinite extensions still cross - exactly the "extend the corner"
    # case offset_chain's join relies on.
    assert line_vs_line((0.0, 0.0), (1.0, 0.0), (5.0, -1.0), (5.0, 1.0)) == pytest.approx((5.0, 0.0))


# --- offset_chain: single-entity parity ------------------------------------


def test_offset_chain_matches_offset_line_for_a_single_lone_line():
    sketch = Sketch(id="s", plane=Plane.XY)
    line = _make_line(sketch, 0.0, 0.0, 10.0, 0.0)

    [result] = sketch.offset_chain([line.id], 1.0)

    assert sketch.points[result.start_point_id].x == pytest.approx(0.0)
    assert sketch.points[result.start_point_id].y == pytest.approx(1.0)
    assert sketch.points[result.end_point_id].x == pytest.approx(10.0)
    assert sketch.points[result.end_point_id].y == pytest.approx(1.0)


def test_offset_chain_matches_offset_arc_for_a_single_lone_arc():
    sketch = Sketch(id="s", plane=Plane.XY)
    arc = _make_arc(sketch, 0.0, 0.0, 5.0, 0.0, math.pi / 2)

    [result] = sketch.offset_chain([arc.id], 2.0)

    assert result.radius(sketch.points) == pytest.approx(7.0)


# --- offset_chain: the actual corner-join ----------------------------------


def test_offset_chain_joins_two_lines_meeting_at_a_right_angle():
    """The literal example from the on-device feedback: two connected
    Lines' offsets stay connected, trimmed/extended to their own new
    intersection rather than each independently offsetting into a gap -
    see `test_offset_line_does_not_join_two_lines_meeting_at_an_angle` in
    the single-entity sibling file for the old (v1) behavior this
    replaces for a multi-entity call."""
    sketch = Sketch(id="s", plane=Plane.XY)
    corner = sketch.add_point(10.0, 0.0)
    p1 = sketch.add_point(0.0, 0.0)
    p2 = sketch.add_point(10.0, 10.0)
    line1 = sketch.add_line(p1.id, corner.id)
    line2 = sketch.add_line(corner.id, p2.id)

    [offset1, offset2] = sketch.offset_chain([line1.id, line2.id], 1.0)

    assert offset1.end_point_id == offset2.start_point_id
    joined = sketch.points[offset1.end_point_id]
    assert (joined.x, joined.y) == pytest.approx((9.0, 1.0))
    # The far ends, untouched by any join, keep their own raw offset.
    start = sketch.points[offset1.start_point_id]
    assert (start.x, start.y) == pytest.approx((0.0, 1.0))
    end = sketch.points[offset2.end_point_id]
    assert (end.x, end.y) == pytest.approx((9.0, 10.0))


def test_offset_chain_reuses_the_shared_point_for_a_collinear_continuation():
    """Mirrors `test_offset_line_reuses_a_point_shared_with_an_already_
    offset_collinear_continuation` - collinear Lines have no real corner to
    trim/extend to (their raw offsets already coincide, and `line_vs_line`
    itself returns None for this exact parallel case - see the
    `line_vs_line` tests above), so this exercises the "no join found,
    fall back to the raw endpoint" path landing on the same answer
    `add_or_reuse_point` already gave the single-entity version."""
    sketch = Sketch(id="s", plane=Plane.XY)
    join = sketch.add_point(10.0, 0.0)
    p1 = sketch.add_point(0.0, 0.0)
    p2 = sketch.add_point(20.0, 0.0)
    line1 = sketch.add_line(p1.id, join.id)
    line2 = sketch.add_line(join.id, p2.id)

    [offset1, offset2] = sketch.offset_chain([line1.id, line2.id], 1.0)

    assert offset1.end_point_id == offset2.start_point_id


def test_offset_chain_joins_a_line_and_an_arc():
    sketch = Sketch(id="s", plane=Plane.XY)
    arc = _make_arc(sketch, 0.0, 0.0, 5.0, 0.0, math.pi / 2)  # (5,0) -> (0,5)
    shared = sketch.points[arc.end_point_id]
    far = sketch.add_point(0.0, 10.0)
    line = sketch.add_line(shared.id, far.id)  # (0,5) -> (0,10)

    [offset_arc, offset_line] = sketch.offset_chain([arc.id, line.id], 1.0)

    # The Line signs the chain: +1 is 1 to its left, x = -1. Walking the chain
    # the Arc arrives heading west and the Line leaves heading north, so the
    # same (left) side of the Arc is its inside: radius 4. (Before bug report
    # 2026-12-29 this test expected radius 6, the Arc on the other side of the
    # chain to its Line.)
    candidates = [point for _, point in line_vs_circle((-1.0, 5.0), (-1.0, 10.0), (0.0, 0.0), 4.0)]
    expected = min(candidates, key=lambda p: math.hypot(p[0] - 0.0, p[1] - 5.0))

    assert offset_arc.end_point_id == offset_line.start_point_id
    joined = sketch.points[offset_arc.end_point_id]
    assert (joined.x, joined.y) == pytest.approx(expected)
    # The arc's untouched start (not part of the join) keeps its raw offset.
    arc_start = sketch.points[offset_arc.start_point_id]
    assert (arc_start.x, arc_start.y) == pytest.approx((4.0, 0.0))


def test_offset_chain_joins_two_arcs():
    sketch = Sketch(id="s", plane=Plane.XY)
    arc_a = _make_arc(sketch, 0.0, 0.0, 5.0, 0.0, math.pi / 2)  # (5,0) -> (0,5)
    shared = sketch.points[arc_a.end_point_id]
    # Arc B's own start point is explicitly the same shared Point, at
    # angle pi (180deg) around its own center (5,5) - (5-5, 5+0) = (0,5).
    arc_b = sketch.add_arc(
        sketch.add_point(5.0, 5.0).id, shared.id, end_angle=3 * math.pi / 2
    )

    [offset_a, offset_b] = sketch.offset_chain([arc_a.id, arc_b.id], 1.0)

    candidates = circle_vs_circle((0.0, 0.0), 6.0, (5.0, 5.0), 6.0)
    expected = min(candidates, key=lambda p: math.hypot(p[0] - 0.0, p[1] - 5.0))

    assert offset_a.end_point_id == offset_b.start_point_id
    joined = sketch.points[offset_a.end_point_id]
    assert (joined.x, joined.y) == pytest.approx(expected)


def test_offset_chain_joins_an_arc_to_its_line_neighbors_on_either_distance_sign():
    """On-device feedback ("offsetting a curved edge doesn't offset the arc
    properly" / confirmed on a real device: "it went in the opposite
    direction to the lines"): a Body-edge-converted profile's Lines have
    no guaranteed consistent winding - so `radius + distance` alone was only ever correct for one
    of the two possible signs of `distance`; the other left the Arc
    completely disconnected from both its Line neighbors (raw shapes that
    simply never crossed). This exact shape - a rounded corner between two
    Lines drawn in a not-particularly-consistent order - reproduces that:
    only +1.0 joined before this fix; -1.0 left both corners unjoined.
    Both signs must now join both corners.
    """
    sketch = Sketch(id="s", plane=Plane.XY)
    center = sketch.add_point(17.0, 7.0)
    tr1 = sketch.add_point(20.0, 7.0)  # angle 0 around center - tangent to `right`
    tr2 = sketch.add_point(17.0, 10.0)  # angle 90 around center - tangent to `top`
    br = sketch.add_point(20.0, 0.0)
    tl = sketch.add_point(0.0, 10.0)

    right = sketch.add_line(br.id, tr1.id)
    arc = sketch.add_arc(center.id, tr1.id, tr2.id)
    top = sketch.add_line(tr2.id, tl.id)

    for distance in (1.0, -1.0):
        [offset_right, offset_arc, offset_top] = sketch.offset_chain(
            [right.id, arc.id, top.id], distance
        )
        assert offset_right.end_point_id == offset_arc.start_point_id, f"distance={distance}"
        assert offset_arc.end_point_id == offset_top.start_point_id, f"distance={distance}"


def test_offset_chain_of_one_arc_keeps_the_arcs_own_sign():
    """A lone Arc is signed as `offset_arc` signs it: positive is a larger radius."""
    sketch = Sketch(id="s", plane=Plane.XY)
    arc = _make_arc(sketch, 0.0, 0.0, 5.0, 0.0, math.pi / 2)  # (5,0) -> (0,5)

    [result] = sketch.offset_chain([arc.id], 2.0)

    assert result.radius(sketch.points) == pytest.approx(7.0)


def test_offset_chain_leaves_a_t_junction_unjoined():
    """A Point shared by three (not two) of the given entities is a
    branch/T-junction - `offset_chain`'s own doc comment documents this as
    "no join, no error" for v1; this proves it doesn't crash and every
    entity still gets its own valid raw offset."""
    sketch = Sketch(id="s", plane=Plane.XY)
    hub = sketch.add_point(0.0, 0.0)
    a = sketch.add_point(10.0, 0.0)
    b = sketch.add_point(0.0, 10.0)
    c = sketch.add_point(-10.0, 0.0)
    line1 = sketch.add_line(hub.id, a.id)
    line2 = sketch.add_line(hub.id, b.id)
    line3 = sketch.add_line(hub.id, c.id)

    results = sketch.offset_chain([line1.id, line2.id, line3.id], 1.0)

    assert len(results) == 3
    for result in results:
        start = sketch.points[result.start_point_id]
        end = sketch.points[result.end_point_id]
        assert (start.x, start.y) != (end.x, end.y)


def test_offset_chain_joins_disjoint_pairs_independently():
    """Two entirely unrelated connected pairs in the same call each join
    only within their own pair - no cross-talk between the two corners."""
    sketch = Sketch(id="s", plane=Plane.XY)
    corner1 = sketch.add_point(10.0, 0.0)
    a1 = sketch.add_point(0.0, 0.0)
    a2 = sketch.add_point(10.0, 10.0)
    line1a = sketch.add_line(a1.id, corner1.id)
    line1b = sketch.add_line(corner1.id, a2.id)

    corner2 = sketch.add_point(110.0, 0.0)
    b1 = sketch.add_point(100.0, 0.0)
    b2 = sketch.add_point(110.0, 10.0)
    line2a = sketch.add_line(b1.id, corner2.id)
    line2b = sketch.add_line(corner2.id, b2.id)

    [o1a, o1b, o2a, o2b] = sketch.offset_chain([line1a.id, line1b.id, line2a.id, line2b.id], 1.0)

    assert o1a.end_point_id == o1b.start_point_id
    assert o2a.end_point_id == o2b.start_point_id
    assert o1a.end_point_id != o2a.end_point_id
    joined1 = sketch.points[o1a.end_point_id]
    joined2 = sketch.points[o2a.end_point_id]
    assert (joined1.x, joined1.y) == pytest.approx((9.0, 1.0))
    assert (joined2.x, joined2.y) == pytest.approx((109.0, 1.0))


# --- offset_chain: construction flag / errors ------------------------------


def test_offset_chain_propagates_the_construction_flag():
    sketch = Sketch(id="s", plane=Plane.XY)
    line = _make_line(sketch, 0.0, 0.0, 10.0, 0.0)

    [result] = sketch.offset_chain([line.id], 1.0, construction=True)

    assert result.construction is True


def test_offset_chain_rejects_empty_entity_ids():
    sketch = Sketch(id="s", plane=Plane.XY)
    with pytest.raises(ValueError):
        sketch.offset_chain([], 1.0)


def test_offset_chain_rejects_zero_distance():
    sketch = Sketch(id="s", plane=Plane.XY)
    line = _make_line(sketch, 0.0, 0.0, 10.0, 0.0)
    with pytest.raises(ValueError):
        sketch.offset_chain([line.id], 0.0)


def test_offset_chain_rejects_a_circle_entity():
    sketch = Sketch(id="s", plane=Plane.XY)
    circle = _make_circle(sketch, 0.0, 0.0, 5.0)
    with pytest.raises(ValueError):
        sketch.offset_chain([circle.id], 1.0)


def test_offset_chain_raises_keyerror_for_a_missing_entity():
    sketch = Sketch(id="s", plane=Plane.XY)
    with pytest.raises(KeyError):
        sketch.offset_chain(["does-not-exist"], 1.0)


# --- One side for the whole chain (bug report 2026-12-29) -----------------


def _u_shape(sketch: Sketch, *, reverse=(False, False, False)):
    """The reported sketch: right (65,0)-(65,70), bottom (65,0)-(-65,0), left (-65,0)-(-65,70), each optionally drawn the other way."""
    br, tr = sketch.add_point(65.0, 0.0), sketch.add_point(65.0, 70.0)
    bl, tl = sketch.add_point(-65.0, 0.0), sketch.add_point(-65.0, 70.0)
    ends = [(br, tr), (br, bl), (bl, tl)]
    return [sketch.add_line(*((b.id, a.id) if flip else (a.id, b.id))) for (a, b), flip in zip(ends, reverse)]


def _box(sketch: Sketch, entities) -> tuple[float, float, float, float]:
    points = [sketch.points[i] for e in entities for i in (e.start_point_id, e.end_point_id)]
    xs, ys = [p.x for p in points], [p.y for p in points]
    return (min(xs), min(ys), max(xs), max(ys))


def test_offset_chain_moves_three_lines_drawn_in_mixed_directions_to_one_side():
    """The reported file: the right Line went inwards and the other two outwards. Left of the right Line (picked first) is inside."""
    for distance, box in ((20.0, (-45.0, 20.0, 45.0, 70.0)), (-20.0, (-85.0, -20.0, 85.0, 70.0))):
        sketch = Sketch(id="s", plane=Plane.XY)
        lines = _u_shape(sketch)
        result = sketch.offset_chain([line.id for line in lines], distance)
        assert _box(sketch, result) == pytest.approx(box)
        assert len({i for line in result for i in (line.start_point_id, line.end_point_id)}) == 4  # both corners joined


@pytest.mark.parametrize("order", list(itertools.permutations(range(3))))
@pytest.mark.parametrize("reverse", list(itertools.product((False, True), repeat=3)))
def test_offset_chain_is_one_side_however_it_was_drawn_and_picked(order, reverse):
    """Any drawing directions, any pick order: all inside or all outside, and which one is the first picked Line's own left."""
    inside, outside = (-45.0, 20.0, 45.0, 70.0), (-85.0, -20.0, 85.0, 70.0)
    left_is_inside = (True, False, False)  # right Line up: left is inwards; bottom Line going west and left Line up: outwards
    sketch = Sketch(id="s", plane=Plane.XY)
    lines = _u_shape(sketch, reverse=reverse)
    result = sketch.offset_chain([lines[i].id for i in order], 20.0)
    expected = inside if left_is_inside[order[0]] != reverse[order[0]] else outside
    assert _box(sketch, result) == pytest.approx(expected)


def test_offset_chain_keeps_a_rounded_corner_on_one_side_whatever_its_lines_directions():
    """A Line, a tangent fillet Arc and a Line, each Line drawn either way: radius 3 grows to 4 outside and shrinks to 2 inside."""
    for flip_a, flip_b in itertools.product((False, True), repeat=2):
        for distance in (1.0, -1.0):
            sketch = Sketch(id="s", plane=Plane.XY)
            centre = sketch.add_point(17.0, 7.0)
            t1, t2 = sketch.add_point(20.0, 7.0), sketch.add_point(17.0, 10.0)
            br, tl = sketch.add_point(20.0, 0.0), sketch.add_point(0.0, 10.0)
            right = sketch.add_line(*((t1.id, br.id) if flip_a else (br.id, t1.id)))
            arc = sketch.add_arc(centre.id, t1.id, t2.id)
            top = sketch.add_line(*((tl.id, t2.id) if flip_b else (t2.id, tl.id)))
            [r, a, t] = sketch.offset_chain([right.id, arc.id, top.id], distance)
            inwards = (distance > 0) != flip_a
            assert a.radius(sketch.points) == pytest.approx(2.0 if inwards else 4.0)
            assert sketch.points[r.start_point_id].x == pytest.approx(19.0 if inwards else 21.0)
            assert sketch.points[t.start_point_id].y == pytest.approx(9.0 if inwards else 11.0)


def test_offset_chain_refuses_an_arc_that_would_collapse_on_the_chains_side():
    """It used to put the Arc on the other side of its Lines without a word."""
    sketch = Sketch(id="s", plane=Plane.XY)
    centre = sketch.add_point(17.0, 7.0)
    t1, t2 = sketch.add_point(20.0, 7.0), sketch.add_point(17.0, 10.0)
    right = sketch.add_line(sketch.add_point(20.0, 0.0).id, t1.id)
    arc = sketch.add_arc(centre.id, t1.id, t2.id)
    before = (dict(sketch.points), dict(sketch.entities))
    with pytest.raises(ValueError, match="collapse or invert the radius"):
        sketch.offset_chain([right.id, arc.id], 5.0)
    assert (sketch.points, sketch.entities) == before


def test_offset_chain_joins_lines_held_together_by_a_coincident_constraint():
    """Two Lines whose ends are separate Points under a Coincident constraint are one chain, as they are one profile."""
    sketch = Sketch(id="s", plane=Plane.XY)
    line1 = _make_line(sketch, 10.0, 0.0, 0.0, 0.0)
    line2 = _make_line(sketch, 10.0, 0.0, 10.0, 10.0)
    sketch.add_coincident_constraint(line1.start_point_id, line2.start_point_id)
    [offset1, offset2] = sketch.offset_chain([line1.id, line2.id], 1.0)
    assert offset1.start_point_id == offset2.start_point_id
    joined = sketch.points[offset1.start_point_id]
    assert (joined.x, joined.y) == pytest.approx((11.0, -1.0))


def test_offset_chain_refuses_when_two_members_no_longer_meet():
    """The arc still has a radius left, but it is too small to reach the lines: refused, not an open chain that says it went well."""
    sketch = Sketch(id="s", plane=Plane.XY)
    a, b, c, d = (sketch.add_point(x, 0).id for x in (-10, -3, 3, 10))
    centre = sketch.add_point(0, -2).id
    left, right = sketch.add_line(a, b).id, sketch.add_line(c, d).id
    arc = sketch.add_arc(centre, c, b).id
    points, entities = len(sketch.points), len(sketch.entities)

    with pytest.raises(ValueError, match="no longer meet"):
        sketch.offset_chain([left, arc, right], -3)

    assert (len(sketch.points), len(sketch.entities)) == (points, entities)
    assert len(sketch.offset_chain([left, arc, right], 3)) == 3


def test_offset_chain_takes_lines_in_line():
    sketch = Sketch(id="s", plane=Plane.XY)
    a, b, c = (sketch.add_point(x, 0).id for x in (0, 10, 25))
    made = sketch.offset_chain([sketch.add_line(a, b).id, sketch.add_line(b, c).id], 2)
    assert made[0].end_point_id == made[1].start_point_id
