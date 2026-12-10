"""Shape tools emit independent constraint sets, and constraints between pinned Points leave the solver (plan
docs/bug-report-2026-12-03-sketch-dof-plan.md, parts 4d and 4e).

4d: every shape a tool makes solves with `result_code` 0 the moment it is made (no redundant equation), so py-slvs's own count is exact. The Slot
was the one that was not (three of its ten internal equations restated the others); its set is now the seven of `Slot`'s docstring.

4e: a constraint whose every Point is pinned (the origin, external references, Fixed Points, drag anchors) has no unknown to act on, so its
equations are rows of zeros that py-slvs reports as redundant (code 5) whether the constraint holds or not. `solver._build_system` leaves it out
and `solver.constraints_not_holding` checks it where the pins are: one that does not hold is a conflict, named in the failed list.
"""

import copy
import json
import math
from pathlib import Path

import pytest

from app.document.native_format import import_native
from app.sketch import solver
from app.sketch.constraints import FixedConstraint
from app.sketch.models import Plane, Sketch, SketchPatternDirection
from app.sketch.solver import solve_sketch

_DATA = Path(__file__).parent / "data"


def _sketch() -> Sketch:
    sketch = Sketch(id="s", plane=Plane.XY)
    sketch.origin_point()
    return sketch


def _slot(on_origin: bool = False):
    sketch = _sketch()
    center1 = sketch.origin_point_id if on_origin else sketch.add_point(5.0, 3.0).id
    center2 = sketch.add_point(45.0, 13.0).id
    return sketch, sketch.add_slot(center1, center2, 6.0)


def _raw_code(sketch: Sketch, anchors: frozenset[str] = frozenset()) -> tuple[int, int]:
    """py-slvs's own answer on the system the solver sends (result code, Dof), with nothing reinterpreted."""
    system, _, _, _ = solver._build_system(sketch, copy.deepcopy(sketch.points), anchors | frozenset(sketch.external_references))
    return system.solve(group=solver._SOLVE_GROUP, reportFailed=False), system.Dof


def _slot_is_a_slot(sketch: Sketch, slot) -> bool:
    """The four rim Points sit square to the centreline, a and d on its left at the radius, b and c on its right, with one radius."""
    points = sketch.points
    c1, c2 = points[slot.center1_point_id], points[slot.center2_point_id]
    a, b, c, d = (points[i] for i in (slot.a_point_id, slot.b_point_id, slot.c_point_id, slot.d_point_id))
    length = math.hypot(c2.x - c1.x, c2.y - c1.y)
    nx, ny = -(c2.y - c1.y) / length, (c2.x - c1.x) / length

    def offset(p, centre):
        return (p.x - centre.x) * nx + (p.y - centre.y) * ny, (p.x - centre.x) * -ny + (p.y - centre.y) * nx

    (sa, ta), (sb, tb), (sc, tc), (sd, td) = offset(a, c1), offset(b, c1), offset(c, c2), offset(d, c2)
    radius = sa
    return radius > 0.5 and all(abs(t) < 1e-6 for t in (ta, tb, tc, td)) and all(
        abs(value - expected) < 1e-6 for value, expected in ((sb, -radius), (sc, -radius), (sd, radius))
    )


# --- 4d: every shape tool's own set is independent ---------------------------------------------------------------------------------------


def _polygon(sides: int, reference_circles: bool) -> Sketch:
    sketch = _sketch()
    centre = sketch.add_point(5.0, 3.0).id
    vertex = sketch.add_point(25.0, 8.0).id
    sketch.add_polygon(centre, vertex, sides, reference_circles=reference_circles)
    return sketch


def _ellipse() -> Sketch:
    sketch = _sketch()
    sketch.add_ellipse(sketch.add_point(5.0, 3.0).id, major_radius=20.0, angle=0.3, minor_radius=8.0)
    return sketch


def _ellipse_arc() -> Sketch:
    sketch = _sketch()
    sketch.add_ellipse_arc(sketch.add_point(5.0, 3.0).id, sketch.add_point(25.0, 9.0).id, 8.0, 0.2, 2.0)
    return sketch


def _rectangle(axis_aligned: bool) -> Sketch:
    sketch = _sketch()
    corners = ((3.0, 1.0), (40.0, 1.0), (40.0, 26.0), (3.0, 26.0)) if axis_aligned else ((0.0, 0.0), (30.0, 10.0), (25.0, 25.0), (-5.0, 15.0))
    sketch.add_rectangle([sketch.add_point(x, y).id for x, y in corners], axis_aligned=axis_aligned)
    return sketch


def _circle() -> Sketch:
    sketch = _sketch()
    sketch.add_circle(sketch.add_point(5.0, 3.0).id, radius=10.0)
    return sketch


def _arc() -> Sketch:
    sketch = _sketch()
    sketch.add_arc(sketch.add_point(5.0, 3.0).id, sketch.add_point(15.0, 3.0).id, sketch.add_point(5.0, 13.0).id)
    return sketch


def _spline() -> Sketch:
    sketch = _sketch()
    sketch.add_spline([sketch.add_point(x, y).id for x, y in ((0.0, 0.5), (10.0, 5.0), (20.0, -3.0), (30.0, 2.0))])
    return sketch


_SHAPES = {
    "slot": lambda: _slot()[0],
    "slot on the origin": lambda: _slot(on_origin=True)[0],
    "triangle": lambda: _polygon(3, False),
    "hexagon": lambda: _polygon(6, False),
    "hexagon with reference circles": lambda: _polygon(6, True),
    "ellipse": _ellipse,
    "ellipse arc": _ellipse_arc,
    "rectangle": lambda: _rectangle(True),
    "three-point rectangle": lambda: _rectangle(False),
    "circle": _circle,
    "arc": _arc,
    "spline": _spline,
}

# Each shape's degrees of freedom as made (provisional sizes are free): the count py-slvs gives at code 0 and the freedom analysis agree on.
_FRESH_DOF = {
    "slot": 5,
    "slot on the origin": 3,
    "triangle": 4,
    "hexagon": 4,
    "hexagon with reference circles": 4,
    "ellipse": 5,
    "ellipse arc": 7,
    "rectangle": 4,
    "three-point rectangle": 5,
    "circle": 3,
    "arc": 5,
    "spline": 18,
}


@pytest.mark.parametrize("name", sorted(_SHAPES))
def test_a_freshly_made_shape_solves_with_result_code_0(name):
    sketch = _SHAPES[name]()
    code, dof = _raw_code(sketch)
    assert code == 0
    assert dof == _FRESH_DOF[name]
    result = solve_sketch(sketch)
    assert result.converged and result.result_code == 0
    assert (result.dof, result.dof_is_lower_bound) == (_FRESH_DOF[name], False)


@pytest.mark.parametrize("name", sorted(_SHAPES))
def test_a_fixed_shape_solves_with_result_code_0_and_no_freedom(name):
    """A Fix on the whole shape pins every Point, so each of its own constraints is between pinned Points (4e) and leaves the solver."""
    sketch = _SHAPES[name]()
    assert solve_sketch(sketch).converged  # the spline's control Points settle on the first solve
    shape = next(e for e in sketch.entities.values() if type(e).__name__ not in ("Line", "Circle", "Arc") or name in ("circle", "arc"))
    sketch.add_fixed_constraint(shape.id)
    assert _raw_code(sketch) == (0, 0)
    result = solve_sketch(sketch)
    assert result.converged and result.result_code == 0
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (0, False, [])


def test_pattern_and_mirror_instances_add_no_constraints_and_keep_code_0():
    """A pattern or mirror instance is derived geometry made on read (`expand_pattern_and_mirror_instances`), never a constraint."""
    sketch = _sketch()
    corners = [sketch.add_point(x, y).id for x, y in ((3.0, 1.0), (13.0, 1.0), (13.0, 6.0), (3.0, 6.0))]
    rectangle = sketch.add_rectangle(corners)
    axis = sketch.add_line(sketch.add_point(-5.0, -5.0).id, sketch.add_point(-5.0, 20.0).id, construction=True)
    before = set(sketch.constraints)
    sketch.add_pattern_instance(rectangle.line_ids, SketchPatternDirection(line_id=rectangle.line_ids[0]), 3, 15.0)
    sketch.add_mirror_instance(rectangle.line_ids, axis.id)
    assert set(sketch.constraints) == before
    result = solve_sketch(sketch)
    assert result.converged and result.result_code == 0


def test_a_slot_dimensioned_by_length_horizontal_angle_and_radius_is_fully_defined_at_code_0():
    """Found by part 1: a Horizontal Angle on a Slot's centreline was outside the Slot override's types, so a slot dimensioned that way did not
    converge. With the independent set there is no override to fall outside of."""
    sketch, slot = _slot(on_origin=True)
    sketch.add_distance_constraint(slot.center1_point_id, slot.center2_point_id, 40.0)
    sketch.add_horizontal_angle_constraint(slot.centerline_id, 30.0)
    sketch.constraints[slot.radius_constraint_id].provisional = False
    result = solve_sketch(sketch)
    assert result.converged and result.result_code == 0
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (0, False, [])
    c2 = sketch.points[slot.center2_point_id]
    assert math.degrees(math.atan2(c2.y, c2.x)) == pytest.approx(30.0, abs=1e-6)
    assert math.hypot(c2.x, c2.y) == pytest.approx(40.0, abs=1e-6)
    assert _slot_is_a_slot(sketch, slot)


def test_a_slot_with_a_horizontal_centreline_and_a_dimensioned_side_is_code_0():
    """Made as an app makes it, one constraint at a time with a solve after each: the radius first, then the centreline Horizontal (a 4
    degree turn), then a side length. Larger turns are not always kept: a Horizontal that turns the centreline by 15 to 30 degrees landed a
    proper slot in 14 of 24 probes (the set before 4d: none), so the solve can return a mirrored or stretched slot at code 0 (plan Progress,
    P4-II, for P6)."""
    sketch = _sketch()
    slot = sketch.add_slot(sketch.origin_point_id, sketch.add_point(45.0, 3.0).id, 6.0)
    sketch.constraints[slot.radius_constraint_id].provisional = False
    assert solve_sketch(sketch, freedom=False).result_code == 0
    sketch.add_horizontal_constraint(slot.centerline_id)
    assert solve_sketch(sketch, freedom=False).result_code == 0
    assert _slot_is_a_slot(sketch, slot)
    sketch.add_distance_constraint(slot.b_point_id, slot.c_point_id, 25.0)
    result = solve_sketch(sketch)
    assert result.converged and result.result_code == 0
    assert (result.dof, result.dof_is_lower_bound) == (0, False)
    assert _slot_is_a_slot(sketch, slot)
    assert sketch.points[slot.center2_point_id].x == pytest.approx(25.0, abs=1e-6)
    assert slot.radius(sketch.points) == pytest.approx(6.0, abs=1e-6)


@pytest.mark.parametrize("corner", ["a", "b", "c", "d", "center2"])
def test_dragging_a_slot_corner_or_centre_keeps_a_slot(corner):
    """Drag-solves (the corner anchored where it was dropped) from a few fixed offsets land on a proper slot at code 0. The set before 4d (four
    tangencies) could land a corner on its circle's near side (the on-device "wrong root on a tangent" report)."""
    for dx, dy in ((4.0, -3.0), (-6.0, 2.0), (3.0, 7.0)):
        sketch, slot = _slot()
        sketch.constraints[slot.radius_constraint_id].provisional = False
        point_id = getattr(slot, f"{corner}_point_id")
        point = sketch.points[point_id]
        point.x += dx
        point.y += dy
        result = solve_sketch(sketch, frozenset({point_id}), freedom=False)
        assert result.converged and result.result_code == 0, (corner, dx, dy)
        assert _slot_is_a_slot(sketch, slot), (corner, dx, dy)


def test_a_slot_made_over_the_api_reports_its_chords():
    from fastapi.testclient import TestClient

    from app.main import app
    from tests.conftest import TEST_API_KEY

    client = TestClient(app)
    client.headers.update({"X-API-Key": TEST_API_KEY})
    sketch_id = client.post("/sketch/sketches", json={"plane": "XY"}).json()["id"]
    c1 = client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": 0.0, "y": 0.0}).json()["id"]
    c2 = client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": 30.0, "y": 0.0}).json()["id"]
    slot = client.post(f"/sketch/sketches/{sketch_id}/slots", json={"center1_point_id": c1, "center2_point_id": c2, "radius": 5.0}).json()
    lines = {line["id"]: line for line in client.get(f"/sketch/sketches/{sketch_id}/lines").json()}
    assert lines[slot["chord1_id"]]["start_point_id"] == slot["a_point_id"] and lines[slot["chord1_id"]]["construction"]
    assert lines[slot["chord2_id"]]["start_point_id"] == slot["c_point_id"] and lines[slot["chord2_id"]]["construction"]
    solved = client.post(f"/sketch/sketches/{sketch_id}/solve", json={}).json()
    assert solved["converged"] and solved["result_code"] == 0 and solved["dof"] == 5
    # The chords' own constraints are the slot's (hidden from a drag's user constraints like the rest of its set).
    constraints = client.get(f"/sketch/sketches/{sketch_id}/constraints").json()
    chord_constraints = {
        c["id"] for c in constraints if slot["chord1_id"] in (c.get("line_id"), c.get("line1_id"), c.get("line2_id"))
    }
    assert chord_constraints and chord_constraints <= set(slot["structural_constraint_ids"])
    # Deleting the slot takes its chords with it.
    assert client.delete(f"/sketch/sketches/{sketch_id}/slots/{slot['id']}").status_code == 200
    remaining = {line["id"] for line in client.get(f"/sketch/sketches/{sketch_id}/lines").json()}
    assert slot["chord1_id"] not in remaining and slot["chord2_id"] not in remaining


# --- 4e: constraints between pinned Points ------------------------------------------------------------------------------------------------


def _fixed_arc_with_a_tied_line():
    """A user Arc, Fixed whole, and a Line from its end to a free Point with a 20 mm length dimension the Point does not meet yet."""
    sketch = _sketch()
    centre = sketch.add_point(10.0, 10.0).id
    start = sketch.add_point(20.0, 10.0).id
    end = sketch.add_point(10.0, 20.0).id
    arc = sketch.add_arc(centre, start, end)
    sketch.constraints[arc.radius_constraint_id].provisional = False
    free = sketch.add_point(10.0, 35.0).id
    sketch.add_line(end, free)
    sketch.add_fixed_constraint(arc.id)
    sketch.add_distance_constraint(end, free, 20.0)
    return sketch, arc, free


def test_a_fixed_user_arc_leaves_its_own_constraints_out_and_moves_what_is_tied_to_it():
    """Found by part 5: Fixing a user Arc kept its end equal-radius (and its radius) next to the pins; py-slvs answered code 5 and the backend
    counted it converged without moving free geometry tied to the arc."""
    sketch, arc, free = _fixed_arc_with_a_tied_line()
    system, builder, _, _ = solver._build_system(sketch, copy.deepcopy(sketch.points), frozenset())
    assert set(builder.pinned_constraint_ids) == {arc.radius_constraint_id, arc.end_radius_constraint_id}
    result = solve_sketch(sketch)
    assert result.converged and result.result_code == 0
    end = sketch.points[arc.end_point_id]
    assert (end.x, end.y) == (10.0, 20.0)
    point = sketch.points[free]
    assert math.hypot(point.x - end.x, point.y - end.y) == pytest.approx(20.0, abs=1e-6)
    assert result.dof == 1 and free in result.free_point_ids


def test_a_constraint_between_pinned_points_that_does_not_hold_is_a_named_conflict():
    sketch, arc, _ = _fixed_arc_with_a_tied_line()
    sketch.points[arc.end_point_id].x += 1.0  # Fixed where it now is: off the arc's circle
    result = solve_sketch(sketch)
    assert not result.converged
    assert result.result_code == 0  # py-slvs never saw it: the conflict is found by the pinned check
    assert arc.end_radius_constraint_id in result.solver_reported_failed_constraint_ids
    assert result.dof_is_lower_bound


def test_a_fix_on_a_whole_spline_converges():
    """Found by part 1: a Fix on a whole Spline did not converge (its tangents sit between pinned points)."""
    sketch = _spline()
    assert solve_sketch(sketch).converged
    spline = next(iter(sketch.splines()))
    sketch.add_fixed_constraint(spline.id)
    result = solve_sketch(sketch)
    assert result.converged and result.result_code == 0
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (0, False, [])


def test_two_fixed_lines_sharing_a_corner_pin_it_once():
    """The corner is in both Fixes; pinning it twice would be two more equations with no unknown left (code 5)."""
    sketch = _sketch()
    a, b, c = (sketch.add_point(x, y).id for x, y in ((0.0, 0.0), (10.0, 0.0), (10.0, 5.0)))
    first = sketch.add_line(a, b)
    sketch.add_line(b, c)
    sketch.add_fixed_constraint(first.id)
    fix = FixedConstraint(id="second-fix", fixed_point_ids=[b, c])  # what an older Fix could hold: a Point another Fix already pins
    sketch.constraints[fix.id] = fix
    assert _raw_code(sketch) == (0, 0)
    assert solve_sketch(sketch).converged


def test_a_fix_on_a_line_from_the_origin_does_not_pin_the_origin_again():
    sketch = _sketch()
    end = sketch.add_point(10.0, 4.0).id
    line = sketch.add_line(sketch.origin_point_id, end)
    fix = FixedConstraint(id="fix", fixed_point_ids=[sketch.origin_point_id, end])
    sketch.constraints[fix.id] = fix
    assert _raw_code(sketch) == (0, 0)
    result = solve_sketch(sketch)
    assert result.converged and result.result_code == 0
    assert line.id in sketch.entities


def test_a_dimension_between_the_origin_and_an_external_reference_is_checked_not_solved():
    from app.sketch.models import ExternalVertexReference

    sketch = _sketch()
    reference = sketch.add_external_vertex_reference(30.0, 40.0, ExternalVertexReference(body_id="b", vertex_index=0))
    dimension = sketch.add_distance_constraint(sketch.origin_point_id, reference.id, 50.0)
    assert _raw_code(sketch)[0] == 0
    assert solve_sketch(sketch).converged
    dimension.distance = 49.0
    result = solve_sketch(sketch)
    assert not result.converged
    assert result.solver_reported_failed_constraint_ids == [dimension.id]


def test_a_drag_of_a_point_onto_a_pinned_one_it_is_dimensioned_from_falls_back_to_the_unanchored_solve():
    """Anchors are pins too: a dimension between the dragged Point and the origin is checked, not solved, and a violated one sends the solve
    to its retry without anchors (as py-slvs's own non-convergence used to)."""
    sketch = _sketch()
    point = sketch.add_point(10.0, 0.0)
    sketch.add_line(sketch.origin_point_id, point.id)
    sketch.add_distance_constraint(sketch.origin_point_id, point.id, 10.0)
    point.x, point.y = 13.0, 1.0
    result = solve_sketch(sketch, frozenset({point.id}), freedom=False)
    assert result.converged and result.result_code == 0
    assert math.hypot(point.x, point.y) == pytest.approx(10.0, abs=1e-6)


def _every_saved_constraint():
    for path in sorted(_DATA.rglob("*")):
        if path.suffix not in (".didsa", ".DIDSAprt") and not path.name.endswith(".didsa.json"):
            continue
        try:
            _, sketches = import_native(json.loads(path.read_text()))
        except Exception:  # not every file under data/ is a whole native document
            continue
        for sketch in sketches.values():
            for constraint in sketch.constraints.values():
                yield sketch, constraint


def test_every_constraint_names_every_point_it_sends_to_the_solver():
    """4e decides "every Point pinned" from `Constraint.point_ids()`, so a constraint must name each Point its `add_to_solver` uses."""
    seen = set()
    for sketch, constraint in _every_saved_constraint():
        if isinstance(constraint, FixedConstraint):
            continue
        system, workplane = solver._new_system()
        builder = solver._PySlvsBuilder(system, workplane, sketch.points)
        builder.record_points()
        constraint.add_to_solver(builder)
        assert builder.recorded_points() <= set(constraint.point_ids()), constraint.type
        seen.add(constraint.type)
    assert len(seen) >= 10


def _arc_and_a_line_from_its_end(tangent: bool) -> tuple[Sketch, str, str]:
    """A quarter Arc (centre (0, 0), (10, 0) to (0, 10)) and a Line from its end (0, 10) to (-15, 10): tangent there already."""
    sketch = _sketch()
    centre, start, end = (sketch.add_point(x, y).id for x, y in ((0.0, 0.0), (10.0, 0.0), (0.0, 10.0)))
    arc = sketch.add_arc(centre, start, end)
    line = sketch.add_line(end, sketch.add_point(-15.0, 10.0).id)
    if tangent:
        sketch.add_tangent_constraint(arc.id, line.id)
    return sketch, arc.id, line.id


def test_a_line_tangent_to_an_arc_at_the_end_they_share_is_code_0_and_takes_one_freedom():
    """Found by the review of P4-II: the Tangent's distance form (centre-to-line distance equal to the radius) is a double root where
    the Line touches the Arc at a Point they share (the tangent arc tool's case): its Jacobian row is zero, py-slvs answered code 5,
    which is not converged, and the create route refused it as implied by rank. At a shared rim Point it is now the radius to that
    Point perpendicular to the Line."""
    before = solve_sketch(_arc_and_a_line_from_its_end(tangent=False)[0])
    after = solve_sketch(_arc_and_a_line_from_its_end(tangent=True)[0])
    assert (before.converged, before.result_code, before.dof, before.dof_is_lower_bound) == (True, 0, 7, False)
    assert (after.converged, after.result_code, after.dof, after.dof_is_lower_bound) == (True, 0, 6, False)


def test_a_line_from_an_arcs_end_made_tangent_over_the_api_is_created_not_refused():
    from fastapi.testclient import TestClient

    from app.main import app
    from tests.conftest import TEST_API_KEY

    client = TestClient(app)
    client.headers.update({"X-API-Key": TEST_API_KEY})
    sketch_id = client.post("/sketch/sketches", json={"plane": "XY"}).json()["id"]

    def point(x: float, y: float) -> str:
        return client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": x, "y": y}).json()["id"]

    centre, start, end = point(0.0, 0.0), point(10.0, 0.0), point(0.0, 10.0)
    arc = client.post(f"/sketch/sketches/{sketch_id}/arcs", json={"center_point_id": centre, "start_point_id": start, "end_point_id": end})
    line = client.post(f"/sketch/sketches/{sketch_id}/lines", json={"start_point_id": end, "end_point_id": point(-15.0, 10.0)})
    created = client.post(
        f"/sketch/sketches/{sketch_id}/constraints", json={"type": "tangent", "circle_or_arc_id": arc.json()["id"], "line_id": line.json()["id"]}
    )
    assert created.status_code == 201, created.text
    solved = client.post(f"/sketch/sketches/{sketch_id}/solve", json={}).json()
    assert (solved["converged"], solved["result_code"]) == (True, 0)
    # Dragging the line's far end keeps it tangent: the arc's end moves round so the radius there stays square to the line.
    far = line.json()["end_point_id"]
    dragged = client.post(
        f"/sketch/sketches/{sketch_id}/solve", json={"anchor_point_ids": [far], "point_updates": [{"id": far, "x": -15.0, "y": 14.0}]}
    ).json()
    assert (dragged["converged"], dragged["result_code"]) == (True, 0)
    points = {p["id"]: p for p in client.get(f"/sketch/sketches/{sketch_id}/points").json()}
    cx, cy = points[centre]["x"], points[centre]["y"]
    ex, ey = points[end]["x"], points[end]["y"]
    fx, fy = points[far]["x"], points[far]["y"]
    assert (fx, fy) == pytest.approx((-15.0, 14.0))
    assert (ex - cx) * (fx - ex) + (ey - cy) * (fy - ey) == pytest.approx(0.0, abs=1e-6)
    assert math.hypot(ex - cx, ey - cy) == pytest.approx(math.hypot(points[start]["x"] - cx, points[start]["y"] - cy), abs=1e-6)


def test_an_angle_between_short_fixed_lines_in_a_large_sketch_is_checked_to_their_own_size():
    """Found by the review of P4-II: the pinned check's tolerance was 1e-4 of the whole sketch's diagonal, so a Perpendicular 2
    degrees out between two Fixed 10 mm lines read as holding once the sketch reached a metre or so. It is now scaled to the
    constraint's own Points."""
    for far_corner in (100.0, 1000.0, 10000.0):
        sketch = _sketch()
        a, b = sketch.add_point(0.0, 0.0).id, sketch.add_point(10.0, 0.0).id
        tilt = math.radians(92.0)
        c = sketch.add_point(10.0 * math.cos(tilt), 10.0 * math.sin(tilt)).id
        first, second = sketch.add_line(a, b), sketch.add_line(a, c)
        sketch.add_point(far_corner, far_corner)
        sketch.add_fixed_constraint(first.id)
        sketch.add_fixed_constraint(second.id)
        perpendicular = sketch.add_perpendicular_constraint(first.id, second.id)
        result = solve_sketch(sketch)
        assert not result.converged, far_corner
        assert perpendicular.id in result.solver_reported_failed_constraint_ids, far_corner


def test_a_tangent_stored_with_the_arcs_other_rim_point_is_solved_at_the_shared_one():
    """Found by the second review: a Tangent made before the shared-point form (its radius Point the Arc's start, its Line from the Arc's
    end), or joined to the Arc by a point merge since, is stated at the shared Point when solving (`Sketch.tangent_solver_form`)."""
    sketch, arc_id, line_id = _arc_and_a_line_from_its_end(tangent=True)
    arc = sketch.entities[arc_id]
    tangent = next(c for c in sketch.constraints.values() if c.type == "tangent")
    tangent.radius_point_id = arc.start_point_id  # as `main` stored it
    result = solve_sketch(sketch)
    assert (result.converged, result.result_code, result.dof, result.dof_is_lower_bound) == (True, 0, 6, False)
    assert sketch.tangent_solver_form(tangent).radius_point_id == arc.end_point_id


def test_a_chord_of_an_arc_cannot_be_made_tangent_to_it():
    sketch = _sketch()
    centre, start, end = (sketch.add_point(x, y).id for x, y in ((0.0, 0.0), (10.0, 0.0), (0.0, 10.0)))
    arc = sketch.add_arc(centre, start, end)
    chord = sketch.add_line(start, end)
    with pytest.raises(ValueError):
        sketch.add_tangent_constraint(arc.id, chord.id)


def test_a_coincident_between_fixed_points_that_agree_to_a_solves_convergence_holds():
    """Found by the second review: the pinned check's floor was 1e-6 mm, below what two Points an earlier solve made coincident may
    differ by. Its floor is now 4a's "nothing moved" scale (1e-3 mm); a real gap is still a conflict."""
    for gap, holds in ((1e-5, True), (1e-1, False)):
        sketch = _sketch()
        a, b = sketch.add_point(5.0, 5.0).id, sketch.add_point(5.0 + gap, 5.0).id
        sketch.add_fixed_constraint(a)
        sketch.add_fixed_constraint(b)
        coincident = sketch.add_coincident_constraint(a, b)
        result = solve_sketch(sketch)
        assert result.converged is holds, gap
        assert (coincident.id in result.solver_reported_failed_constraint_ids) is (not holds), gap


def test_a_constraint_that_does_not_hold_where_the_sketch_is_is_not_refused_by_rank():
    """Found by the second review: 4a's rank refusal takes a code 4 / 5 'after' with nothing moved as implied, but py-slvs answers
    4 / 5 for an inconsistent system too. The new constraint must hold where the sketch is, solved alone to its own size."""
    from app.sketch.solver import constraints_not_holding

    sketch = _sketch()
    a, b, c = (sketch.add_point(x, y).id for x, y in ((0.0, 0.0), (10.0, 0.0), (10.0 * math.cos(math.radians(30)), 10.0 * math.sin(math.radians(30)))))
    first, second = sketch.add_line(a, b), sketch.add_line(a, c)
    perpendicular = sketch.add_perpendicular_constraint(first.id, second.id)
    assert constraints_not_holding(sketch, [perpendicular.id]) == [perpendicular.id]
    sketch.points[c].x, sketch.points[c].y = 0.0, 10.0
    assert constraints_not_holding(sketch, [perpendicular.id]) == []
