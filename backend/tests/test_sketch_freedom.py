"""Exact DOF and per-Point freedom (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, part 1: `app/sketch/freedom.py`, the cheap
solve of 1a, and the API fields of 1c).

The three reports' sketches showed fully constrained while freedom was left; py-slvs's `Dof` cannot see it on a redundant system. The
probe must give the truth: circle 1, slot 3, the lost-diameter part's slot 3 and its other sketch 0 (it used to read 1 through the
provisional floor), and the rectangle with one line distance 1 with only the two corners on the free side free.
"""

import copy
import json
import math
import random
import time
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from py_slvs import slvs

from app.document.native_format import sketch_from_dict
from app.main import app
from app.sketch import freedom as freedom_module
from app.sketch.freedom import analyse_freedom, pinned_point_ids, unpinned_point_ids
from app.sketch.models import ExternalVertexReference, Plane, Sketch
from app.sketch.solver import _SOLVE_GROUP, _build_system, read_solved_positions, solve_is_accepted, solve_sketch
from app.sketch.store import all_sketches
from tests.conftest import TEST_API_KEY
from tests.timing import check_timing

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})

_DATA = Path(__file__).parent / "data" / "bug_report_2026_12_03"


def _file_sketches(name: str) -> list[Sketch]:
    with open(_DATA / name) as f:
        return [sketch_from_dict(data) for data in json.load(f)["sketches"]]


def _solved(sketch: Sketch):
    result = solve_sketch(sketch)
    assert result.converged, result.detail
    return result


# --- the three reports -------------------------------------------------------------------------------------------------


def test_circle_report_has_one_dof_the_radius_and_its_centre_is_fixed():
    """Exact in any process. It used to be exact only in a clean one: py-slvs 1.0.6 as published kept state between solves, and after one
    particular failed solve this circle failed from any nudge (plan section S; `test_py_slvs_state.py` makes that solve and checks this
    analysis right after it)."""
    (sketch,) = _file_sketches("Sketch_incorrectly_shows_fully_constrained_circle.didsa")
    result = _solved(sketch)
    # The file is regenerated without the user's Horizontal that restated two cardinal ties (plan part 4): no longer redundant.
    assert result.result_code == 0
    assert (result.dof, result.dof_is_lower_bound) == (1, False)
    circle = next(iter(sketch.circles()))
    assert circle.center_point_id not in result.free_point_ids
    assert set(circle.cardinal_point_ids) <= set(result.free_point_ids)


def test_slot_report_has_three_dof_length_angle_radius():
    (sketch,) = _file_sketches("Sketch_incorrectly_shows_fully_constrained_slot.didsa")
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound) == (3, False)
    # Everything but the origin geometry (the origin and, since origin O2, the X and Y axis tips) and the centre on the origin moves (5 of 9 Points).
    assert sketch.origin_point_id not in result.free_point_ids
    assert len(result.free_point_ids) == len(sketch.points) - len(sketch.origin_geometry_point_ids) - 1


def test_lost_diameter_part_slot_sketch_has_three_dof_and_the_other_sketch_none():
    sketches = _file_sketches("Sketch_circle_lost_diameter.didsa")
    by_dof = {}
    for sketch in sketches:
        result = _solved(sketch)
        assert not result.dof_is_lower_bound
        by_dof[result.dof] = (sketch, result)
    assert sorted(by_dof) == [0, 3]
    # The sketch with the two Ø30 circles on the converted slot's centres: fully constrained, though a provisional radius is still
    # in it (the old floor read 1); nothing in it is free.
    fixed_sketch, fixed_result = by_dof[0]
    assert any(getattr(c, "provisional", False) for c in fixed_sketch.constraints.values())
    assert fixed_result.free_point_ids == []


# --- rectangles --------------------------------------------------------------------------------------------------------


def _rectangle(sketch: Sketch, x: float, y: float, w: float = 40.0, h: float = 25.0, *, on_origin: bool = False):
    """Four Lines p0 (bottom left) -> p1 -> p2 -> p3, Horizontal / Vertical on each, as the line tool's inferred relations make it."""
    p = [sketch.add_point(x, y), sketch.add_point(x + w, y), sketch.add_point(x + w, y + h), sketch.add_point(x, y + h)]
    lines = [sketch.add_line(p[i].id, p[(i + 1) % 4].id) for i in range(4)]
    sketch.add_horizontal_constraint(lines[0].id)
    sketch.add_vertical_constraint(lines[1].id)
    sketch.add_horizontal_constraint(lines[2].id)
    sketch.add_vertical_constraint(lines[3].id)
    if on_origin:
        sketch.add_coincident_constraint(p[0].id, sketch.origin_point().id)
    return [point.id for point in p], [line.id for line in lines]


def _origin_rectangle():
    sketch = Sketch(id="rect", plane=Plane.XY)
    sketch.origin_point()
    points, lines = _rectangle(sketch, 0.0, 0.0, on_origin=True)
    return sketch, points, lines


def test_rectangle_from_the_origin_has_two_dof():
    sketch, points, _ = _origin_rectangle()
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound) == (2, False)
    assert set(result.free_point_ids) == set(points[1:])  # p0 sits on the origin


def test_rectangle_with_one_line_distance_has_one_dof_and_only_the_free_side_moves():
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)  # the height
    result = _solved(sketch)
    assert result.result_code == 0
    assert (result.dof, result.dof_is_lower_bound) == (1, False)
    assert set(result.free_point_ids) == {points[1], points[2]}  # the right-hand corners: the width is free


def test_rectangle_with_a_redundant_companion_parallel_is_not_converged_and_its_count_unknown():
    """Report 1's sketch: the old line-to-line distance also made a Parallel between two lines already Horizontal. That is redundant (code
    5), which since the plan's part 4 is not converged, so the count is unknown (a lower bound, every unpinned Point free). The create route
    refuses that Parallel now (4a, 4c); this sketch is made on the model directly."""
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    sketch.add_parallel_constraint(lines[0], lines[2])
    result = solve_sketch(sketch)
    assert (result.converged, result.result_code, result.dof_is_lower_bound) == (False, 5, True)


def test_rectangle_with_both_line_distances_is_fully_constrained():
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    sketch.add_line_distance_constraint(lines[1], lines[3], 40.0)
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (0, False, [])


def test_a_floating_fully_dimensioned_rectangle_keeps_its_translation_and_every_point_is_free():
    sketch = Sketch(id="float", plane=Plane.XY)
    sketch.origin_point()
    points, lines = _rectangle(sketch, 10.0, 10.0)
    sketch.add_distance_constraint(points[0], points[1], 40.0)
    sketch.add_distance_constraint(points[1], points[2], 25.0)
    result = _solved(sketch)
    assert result.result_code == 0  # no redundancy: py-slvs's Dof is exact (2), the stale client comment said 0
    assert (result.dof, result.dof_is_lower_bound) == (2, False)
    assert set(result.free_point_ids) == set(points)


def _grid_of_rectangles() -> Sketch:
    """The plan's 1a sketch: 25 separate rectangles (5 x 5, 40 x 25), H / V sides, one LineDistance between the horizontal sides. Each keeps
    x, y and width: 75 DOF. (Part 1a's sketch also had the old companion Parallel on each, which made it redundant; since part 4 a redundant
    sketch does not converge, and 4c no longer makes that Parallel.)"""
    sketch = Sketch(id="grid", plane=Plane.XY)
    sketch.origin_point()
    for row in range(5):
        for col in range(5):
            _, lines = _rectangle(sketch, col * 60.0, row * 40.0)
            sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    return sketch


def test_25_rectangles_solve_fast_without_the_failed_search(monkeypatch):
    sketch = _grid_of_rectangles()
    solve_sketch(copy.deepcopy(sketch), freedom=False)  # warm up
    report_failed = []
    real_solve = slvs.System.solve

    def recording_solve(self, *args, **kwargs):
        report_failed.append(kwargs.get("reportFailed"))
        return real_solve(self, *args, **kwargs)

    monkeypatch.setattr(slvs.System, "solve", recording_solve)
    started = time.perf_counter()
    result = solve_sketch(sketch, freedom=False)
    elapsed = time.perf_counter() - started
    assert result.converged and result.result_code == 0
    assert report_failed == [False]  # a converged solve never runs py-slvs's "which constraint to remove" search
    check_timing(elapsed * 1000, 100.0, "25 rectangles, one solve (2,087 ms with reportFailed=True)", unit="ms")


def test_25_rectangles_freedom_is_exact_and_affordable(monkeypatch):
    """The probes' cost on a sketch of many components. Since plan part 6 a code-0 sketch like this one is answered by py-slvs's own flags
    (`test_sketch_freedom_from_solver.py`); the probes remain the fallback, and this is what they cost here."""
    monkeypatch.setattr(freedom_module, "_SOLVER_FLAGS", False)  # the probes' own rule (plan part 6: they answer only past the flags)
    sketch = _grid_of_rectangles()
    builds = []
    real_build = freedom_module._build_system
    monkeypatch.setattr(freedom_module, "_build_system", lambda *a, **k: builds.append(1) or real_build(*a, **k))
    started = time.perf_counter()
    result = solve_sketch(sketch)
    elapsed = time.perf_counter() - started
    assert (result.dof, result.dof_is_lower_bound) == (75, False)
    assert len(result.free_point_ids) == 100
    # Probes are shared by the 25 independent rectangles (DOF 3 each): a few more than 3 + `_STABLE_PROBES`, not 75.
    assert len(builds) <= 1 + 3 * (3 + freedom_module._STABLE_PROBES)
    check_timing(elapsed * 1000, 1000.0, "25 rectangles, solve with freedom", unit="ms")


# --- slots, circles, polygons, ellipses, splines ------------------------------------------------------------------------


def _slot_on_origin():
    sketch = Sketch(id="slot", plane=Plane.XY)
    origin = sketch.origin_point()
    c1 = sketch.add_point(0.0, 0.0)
    c2 = sketch.add_point(30.0, 0.0)
    sketch.add_coincident_constraint(c1.id, origin.id)
    slot = sketch.add_slot(c1.id, c2.id, 8.0)
    return sketch, slot, c1, c2


def test_a_fresh_slot_has_three_dof_length_angle_radius():
    sketch, slot, _, _ = _slot_on_origin()
    assert sketch.constraints[slot.radius_constraint_id].provisional
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound) == (3, False)


def test_a_slot_with_length_angle_and_confirmed_radius_is_fully_constrained():
    sketch, slot, c1, c2 = _slot_on_origin()
    sketch.add_distance_constraint(c1.id, c2.id, 30.0)
    sketch.add_horizontal_constraint(slot.centerline_id)  # the angle (a Horizontal Angle is not in the Slot override's types yet)
    sketch.constraints[slot.radius_constraint_id].provisional = False
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (0, False, [])


def test_a_circle_on_the_origin_with_a_confirmed_radius_is_fully_constrained():
    sketch = Sketch(id="circle", plane=Plane.XY)
    circle = sketch.add_circle(sketch.origin_point().id, radius=5.0)
    provisional = _solved(copy.deepcopy(sketch))
    assert provisional.dof == 1  # the provisional radius is left out of the solve: free
    sketch.constraints[circle.radius_constraint_id].provisional = False
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (0, False, [])


def _hexagon_on_origin():
    sketch = Sketch(id="hex", plane=Plane.XY)
    origin = sketch.origin_point()
    first = sketch.add_point(10.0, 0.0)
    polygon = sketch.add_polygon(origin.id, first.id, 6)
    # Across flats: the distance between two opposite edges (lines 0 and 3).
    sketch.add_line_distance_constraint(polygon.line_ids[0], polygon.line_ids[3], 17.0)
    return sketch, polygon


def test_a_polygon_with_an_across_flats_dimension_keeps_only_its_rotation():
    sketch, polygon = _hexagon_on_origin()
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound) == (1, False)
    assert set(polygon.vertex_point_ids) <= set(result.free_point_ids)
    sketch.add_horizontal_constraint(polygon.line_ids[0])
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (0, False, [])


def test_an_ellipse_on_the_origin_frees_its_provisional_axes_and_its_angle():
    sketch = Sketch(id="ellipse", plane=Plane.XY)
    ellipse = sketch.add_ellipse(sketch.origin_point().id, major_radius=8.0, angle=0.0, minor_radius=4.0)
    result = _solved(copy.deepcopy(sketch))
    assert (result.dof, result.dof_is_lower_bound) == (3, False)  # major, minor, angle
    sketch.constraints[ellipse.major_constraint_id].provisional = False
    sketch.constraints[ellipse.minor_constraint_id].provisional = False
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound) == (1, False)  # the angle
    assert ellipse.center_point_id not in result.free_point_ids
    assert {ellipse.major_point_id, ellipse.minor_point_id} <= set(result.free_point_ids)


def test_a_spline_moves_with_its_points_and_one_tied_to_the_origin_does_not():
    sketch = Sketch(id="spline", plane=Plane.XY)
    origin = sketch.origin_point()
    through = [sketch.add_point(0.0, 10.0).id, sketch.add_point(10.0, 15.0).id, sketch.add_point(20.0, 10.0).id]
    sketch.add_spline(through)
    free = _solved(sketch)
    assert free.dof > 0 and not free.dof_is_lower_bound
    assert set(through) <= set(free.free_point_ids)
    sketch.add_coincident_constraint(through[0], origin.id)
    tied = _solved(sketch)
    assert (tied.dof, tied.dof_is_lower_bound) == (free.dof - 2, False)
    assert through[0] not in tied.free_point_ids
    assert set(through[1:]) <= set(tied.free_point_ids)


def test_external_references_and_fixed_points_are_pinned_and_never_free():
    sketch = Sketch(id="pins", plane=Plane.XY)
    sketch.origin_point()
    reference = sketch.add_external_vertex_reference(5.0, 5.0, ExternalVertexReference(body_id="b", vertex_index=0))
    tied = sketch.add_point(15.0, 5.0)
    line = sketch.add_line(reference.id, tied.id)
    sketch.add_horizontal_constraint(line.id)
    sketch.add_distance_constraint(reference.id, tied.id, 10.0)
    fixed = sketch.add_point(0.0, 20.0)
    sketch.add_fixed_constraint(fixed.id)
    loose = sketch.add_point(10.0, 20.0)
    sketch.add_line(fixed.id, loose.id)
    assert {reference.id, fixed.id} <= pinned_point_ids(sketch)
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound) == (2, False)  # only the loose end
    assert result.free_point_ids == [loose.id]


# --- rules ------------------------------------------------------------------------------------------------------------


def test_drag_anchors_do_not_change_the_freedom():
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    anchored = solve_sketch(sketch, anchor_point_ids=frozenset({points[1], points[2]}))
    assert anchored.converged
    assert (anchored.dof, set(anchored.free_point_ids)) == (1, {points[1], points[2]})


def test_opting_out_leaves_the_free_points_unknown_and_the_raw_count():
    (sketch,) = _file_sketches("Sketch_incorrectly_shows_fully_constrained_slot.didsa")
    result = solve_sketch(sketch, freedom=False)
    assert result.converged
    assert result.free_point_ids is None
    # Since plan 4d the slot's own set is independent (code 0), so py-slvs's own count is exact: length, angle and radius.
    assert result.result_code == 0
    assert not result.dof_is_lower_bound
    assert result.dof == 3


def test_a_solve_that_did_not_converge_reports_every_unpinned_point_free():
    sketch = Sketch(id="conflict", plane=Plane.XY)
    origin = sketch.origin_point()
    p = sketch.add_point(10.0, 0.0)
    sketch.add_line(origin.id, p.id)
    sketch.add_distance_constraint(origin.id, p.id, 10.0)
    sketch.add_distance_constraint(origin.id, p.id, 12.0)
    result = solve_sketch(sketch)
    assert not result.converged
    assert result.free_point_ids == [p.id]
    assert result.dof_is_lower_bound


def test_probes_that_never_solve_leave_every_point_free_never_fixed(monkeypatch):
    monkeypatch.setattr(freedom_module, "_SOLVER_FLAGS", False)  # the probes' own rule (plan part 6: they answer only past the flags)
    sketch, _, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    sketch.add_line_distance_constraint(lines[1], lines[3], 40.0)
    _solved(sketch)
    real_build = freedom_module._build_system
    calls = {"n": 0}

    def failing_probes(*args, **kwargs):
        system, builder, ids, touched = real_build(*args, **kwargs)
        calls["n"] += 1
        if calls["n"] > 1:  # the base solves, every probe "fails"
            system.solve = lambda **_: 1
        return system, builder, ids, touched

    monkeypatch.setattr(freedom_module, "_build_system", failing_probes)
    result = analyse_freedom(sketch)
    assert result.dof >= 1 and result.dof_is_lower_bound
    assert result.free_point_ids == unpinned_point_ids(sketch)


def test_the_probe_cap_reports_a_lower_bound_and_every_point_of_the_unsettled_component_free(monkeypatch):
    monkeypatch.setattr(freedom_module, "_SOLVER_FLAGS", False)  # the probes' own rule (plan part 6: they answer only past the flags)
    sketch = Sketch(id="loose", plane=Plane.XY)
    sketch.origin_point()
    points = [sketch.add_point(float(i), float(i * i % 7)) for i in range(5)]
    for a, b in zip(points, points[1:]):
        sketch.add_line(a.id, b.id)
    sketch.add_distance_constraint(points[0].id, points[1].id, 1.0)
    sketch.add_distance_constraint(points[1].id, points[2].id, 4.0)
    sketch.add_distance_constraint(points[2].id, points[3].id, 9.0)
    sketch.add_distance_constraint(points[3].id, points[4].id, 16.0)  # one component of 5 points: DOF 10 - 4 = 6
    assert (_solved(copy.deepcopy(sketch)).dof, _solved(copy.deepcopy(sketch)).dof_is_lower_bound) == (6, False)
    for cap in (3, 8):  # still growing at 3; settled at 6 but not yet for 4 probes in a row at 8
        monkeypatch.setattr(freedom_module, "_MAX_PROBES", cap)
        result = analyse_freedom(sketch)
        assert result.dof_is_lower_bound
        assert 1 <= result.dof <= 6
        assert result.free_point_ids == frozenset(p.id for p in points)


def test_a_probe_py_slvs_calls_failed_is_not_solved_even_where_its_constraints_hold(monkeypatch):
    """Until the plan's part 4 a probe py-slvs answered 1 for counted as solved when the residual check found every constraint holding.
    Since part 4 only code 0 is solved, for the analysis as for the main solve: with py-slvs answering 1 everywhere (at a real solution),
    nothing settles, and the analysis answers doubt (a lower bound, every unpinned Point free), never a count."""
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    _solved(sketch)
    assert analyse_freedom(sketch).free_point_ids == {points[1], points[2]}
    real_solve = slvs.System.solve
    monkeypatch.setattr(slvs.System, "solve", lambda self, *a, **k: (real_solve(self, *a, **k), 1)[1])
    doubt = analyse_freedom(sketch)
    assert doubt.dof_is_lower_bound
    assert doubt.free_point_ids == unpinned_point_ids(sketch)


def test_a_probe_is_judged_by_the_main_solves_rule_not_by_its_code_alone():
    """Review fix: codes 4/5 used to count as solved outright. A probe at code 5 whose positions break a Horizontal is not a solution
    (the main solve would not accept it either), and a position that is not finite never is (a residual compared with NaN reads as
    satisfied)."""
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    _solved(sketch)
    at_solution = {point_id: (point.x, point.y) for point_id, point in sketch.points.items()}
    assert freedom_module._solved(sketch, 0, at_solution)
    broken = dict(at_solution)
    broken[points[1]] = (at_solution[points[1]][0], at_solution[points[1]][1] + 3.0)  # bottom edge no longer horizontal
    assert not freedom_module._solved(sketch, 5, broken)
    not_finite = dict(at_solution)
    not_finite[points[2]] = (math.nan, at_solution[points[2]][1])
    assert not freedom_module._solved(sketch, 0, not_finite)


def test_an_svd_that_does_not_converge_reports_doubt(monkeypatch):
    monkeypatch.setattr(freedom_module, "_SOLVER_FLAGS", False)  # the probes' own rule (plan part 6: they answer only past the flags)
    sketch, _, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    _solved(sketch)

    def failing_svd(*args, **kwargs):
        raise freedom_module.np.linalg.LinAlgError("SVD did not converge")

    monkeypatch.setattr(freedom_module.np.linalg, "svd", failing_svd)
    result = analyse_freedom(sketch)
    assert result.dof >= 1 and result.dof_is_lower_bound
    assert result.free_point_ids == unpinned_point_ids(sketch)


def _row_of_squares(n: int, size: float, *, every_height: bool = False, skip_width: int | None = None):
    """n squares in a row sharing their vertical edges, every line Horizontal or Vertical, the first corner on the origin, each
    square's width dimensioned (but `skip_width`'s) and the first square's height (every square's with `every_height`: those restate
    each other through the shared edges, so the system is redundant)."""
    sketch = Sketch(id="row", plane=Plane.XY)
    origin = sketch.origin_point()
    bottom = [sketch.add_point(i * size, 0.0) for i in range(n + 1)]
    top = [sketch.add_point(i * size, size) for i in range(n + 1)]
    sketch.add_coincident_constraint(bottom[0].id, origin.id)
    bottom_lines = [sketch.add_line(bottom[i].id, bottom[i + 1].id) for i in range(n)]
    top_lines = [sketch.add_line(top[i].id, top[i + 1].id) for i in range(n)]
    sides = [sketch.add_line(bottom[i].id, top[i].id) for i in range(n + 1)]
    for line in bottom_lines + top_lines:
        sketch.add_horizontal_constraint(line.id)
    for line in sides:
        sketch.add_vertical_constraint(line.id)
    for i in range(n):
        if i == 0 or every_height:
            sketch.add_line_distance_constraint(bottom_lines[i].id, top_lines[i].id, size)
        if i != skip_width:
            sketch.add_line_distance_constraint(sides[i].id, sides[i + 1].id, size)
    return sketch, bottom, top


@pytest.mark.parametrize("size", [0.5, 5.0])
def test_a_row_of_ten_dimensioned_squares_is_exactly_fixed_and_one_missing_width_frees_only_the_squares_beyond_it(size):
    """Review: a large component (22 free Points) of small features reads exact, no false doubt and no false freedom."""
    sketch, _, _ = _row_of_squares(10, size)
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (0, False, [])

    sketch, bottom, top = _row_of_squares(10, size, skip_width=4)
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound) == (1, False)
    assert set(result.free_point_ids) == {p.id for p in bottom[5:] + top[5:]}


@pytest.mark.parametrize("size", [0.5, 5.0])
def test_a_redundant_row_of_squares_is_not_converged(size):
    """Every square's height dimensioned: the heights restate each other through the shared edges (redundant, code 5). Part 1 read this
    exactly fixed with the patched py-slvs (plan section S); since part 4 a redundant system is not converged, so its count is unknown. The
    create route refuses the extra heights (4a: `test_a_redundant_height_on_a_row_of_squares_is_refused_and_the_row_reads_exact`)."""
    sketch, _, _ = _row_of_squares(10, size, every_height=True)
    result = solve_sketch(sketch)
    assert (result.converged, result.result_code, result.dof_is_lower_bound) == (False, 5, True)


def test_the_raw_count_is_a_lower_bound_whenever_it_is_not_exact():
    """Review fix, the opt-out's contract: `dof_is_lower_bound` is False only for a converged code-0 solve with no drag anchor kept.
    An anchor takes away freedom the sketch keeps (a rectangle on the origin: DOF 2, but py-slvs counts 0 with its far corner
    anchored, at code 0)."""
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    sketch.add_line_distance_constraint(lines[1], lines[3], 40.0)
    plain = solve_sketch(copy.deepcopy(sketch), freedom=False)
    assert (plain.converged, plain.result_code, plain.dof, plain.dof_is_lower_bound) == (True, 0, 0, False)

    sketch, points, _ = _origin_rectangle()
    anchored = solve_sketch(sketch, anchor_point_ids=frozenset({points[2]}), freedom=False)
    assert (anchored.converged, anchored.result_code) == (True, 0)
    assert anchored.dof < 2 and anchored.dof_is_lower_bound

    # An anchor on a Point the sketch already pins (the origin) takes nothing away: the count stays exact.
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    sketch.add_line_distance_constraint(lines[1], lines[3], 40.0)
    on_origin = solve_sketch(sketch, anchor_point_ids=frozenset({sketch.origin_point_id}), freedom=False)
    assert (on_origin.converged, on_origin.result_code, on_origin.dof, on_origin.dof_is_lower_bound) == (True, 0, 0, False)


def test_the_main_solve_never_accepts_a_point_that_is_not_finite():
    """Review fix (pre-existing, from when a residual check compared with NaN read as satisfied): `solve_is_accepted`, the rule the main
    solve and the probes share, refuses non-finite Points whatever the code. Since the plan's part 4 it also refuses every code but 0, at a
    real solution too."""
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    _solved(sketch)
    assert solve_is_accepted(sketch, 0)
    assert not solve_is_accepted(sketch, 1)
    assert not solve_is_accepted(sketch, 5)
    sketch.points[points[2]].x = math.nan
    assert not solve_is_accepted(sketch, 0)


def test_the_same_sketch_always_gets_the_same_answer():
    (sketch,) = _file_sketches("Sketch_incorrectly_shows_fully_constrained_slot.didsa")
    _solved(sketch)
    assert analyse_freedom(sketch) == analyse_freedom(copy.deepcopy(sketch))


# --- property: the probe's count is py-slvs's own wherever py-slvs's own is exact ---------------------------------------


def _random_sketch(rng: random.Random) -> Sketch:
    """A small sketch of Lines and Circles with a random mix of the common constraints, some tied to the origin. Never the same
    constraint twice (see `test_a_repeated_vertical_is_counted_right_where_py_slvs_is_not`)."""
    sketch = Sketch(id="random", plane=Plane.XY)
    origin = sketch.origin_point()
    lines = []
    for _ in range(rng.randint(1, 3)):
        a = sketch.add_point(rng.uniform(-50, 50), rng.uniform(-50, 50))
        b = sketch.add_point(a.x + rng.uniform(5, 30), a.y + rng.uniform(-30, 30))
        lines.append(sketch.add_line(a.id, b.id))
    circles = [
        sketch.add_circle(sketch.add_point(rng.uniform(-50, 50), rng.uniform(-50, 50)).id, radius=rng.uniform(3, 10))
        for _ in range(rng.randint(0, 2))
    ]
    made = set()
    for _ in range(rng.randint(1, 6)):
        kind = rng.choice(["horizontal", "vertical", "length", "parallel", "perpendicular", "equal", "origin", "confirm", "fix"])
        line = rng.choice(lines)
        if (kind, line.id) in made:
            continue
        made.add((kind, line.id))
        if kind == "horizontal":
            sketch.add_horizontal_constraint(line.id)
        elif kind == "vertical":
            sketch.add_vertical_constraint(line.id)
        elif kind == "length":
            sketch.add_distance_constraint(line.start_point_id, line.end_point_id, rng.uniform(5, 40))
        elif kind in ("parallel", "perpendicular", "equal") and len(lines) > 1:
            other = rng.choice([l for l in lines if l is not line])
            {"parallel": sketch.add_parallel_constraint, "perpendicular": sketch.add_perpendicular_constraint,
             "equal": sketch.add_equal_length_constraint}[kind](line.id, other.id)
        elif kind == "origin":
            sketch.add_coincident_constraint(line.start_point_id, origin.id)
        elif kind == "confirm" and circles:
            sketch.constraints[rng.choice(circles).radius_constraint_id].provisional = False
        elif kind == "fix" and not sketch.is_point_locked(line.end_point_id):
            sketch.add_fixed_constraint(line.end_point_id)
    return sketch


def test_property_probe_count_equals_py_slvs_dof_whenever_the_system_is_not_redundant(monkeypatch):
    monkeypatch.setattr(freedom_module, "_SOLVER_FLAGS", False)  # the probes' own rule (plan part 6: they answer only past the flags)
    rng = random.Random(1203)
    checked = 0
    for _ in range(60):
        sketch = _random_sketch(rng)
        result = solve_sketch(sketch, freedom=False)
        if not result.converged:
            continue
        system, _, _, _ = _build_system(sketch, sketch.points, frozenset(sketch.external_references))
        if system.solve(group=_SOLVE_GROUP, reportFailed=False) != 0:
            continue
        probed = analyse_freedom(sketch)
        assert not probed.dof_is_lower_bound
        assert probed.dof == system.Dof, [c.type for c in sketch.constraints.values()]
        checked += 1
    assert checked >= 30


def test_a_repeated_vertical_is_counted_right_where_py_slvs_is_not():
    """Why the count never comes from `System.Dof`, even at `result_code` 0: SolveSpace absorbs a repeated "param = param" equation
    by substitution, with no redundancy flag, and undercounts. The API accepts the same Vertical twice."""
    sketch = Sketch(id="twice", plane=Plane.XY)
    sketch.origin_point()
    line = sketch.add_line(sketch.add_point(10.0, 10.0).id, sketch.add_point(10.0, 30.0).id)
    sketch.add_vertical_constraint(line.id)
    sketch.add_vertical_constraint(line.id)
    raw = solve_sketch(copy.deepcopy(sketch), freedom=False)
    assert (raw.result_code, raw.dof) == (0, 2)  # py-slvs: clean, and one short
    result = _solved(sketch)
    assert (result.dof, result.dof_is_lower_bound) == (3, False)
    assert set(result.free_point_ids) == {line.start_point_id, line.end_point_id}


# --- 1a: the cheap solve and the diagnostic re-solve ----------------------------------------------------------------


def test_a_conflict_still_names_its_failed_constraints_and_ends_where_a_reportfailed_solve_ends():
    sketch = Sketch(id="conflict", plane=Plane.XY)
    origin = sketch.origin_point()
    p = sketch.add_point(10.0, 3.0)
    line = sketch.add_line(origin.id, p.id)
    sketch.add_horizontal_constraint(line.id)
    first = sketch.add_distance_constraint(origin.id, p.id, 10.0)
    second = sketch.add_distance_constraint(origin.id, p.id, 12.0)

    # What the solve did before 1a: one solve with reportFailed=True.
    reference = copy.deepcopy(sketch)
    system, builder, ids_by_handle, _ = _build_system(reference, reference.points, frozenset())
    system.solve(group=_SOLVE_GROUP, reportFailed=True)
    expected = read_solved_positions(system, builder)
    expected_failed = [ids_by_handle[h] for h in system.Failed if h in ids_by_handle]
    assert set(expected_failed) & {first.id, second.id}

    result = solve_sketch(sketch)
    assert not result.converged
    assert result.solver_reported_failed_constraint_ids == expected_failed
    for point_id, (x, y) in expected.items():
        assert (sketch.points[point_id].x, sketch.points[point_id].y) == pytest.approx((x, y), abs=1e-12)


# --- 1c: the API -------------------------------------------------------------------------------------------------------


def _api_rectangle() -> tuple[str, list[str]]:
    sketch_id = client.post("/sketch/sketches", json={"plane": "XY"}).json()["id"]
    sketch = all_sketches()[sketch_id]
    points, lines = _rectangle(sketch, 0.0, 0.0, on_origin=True)
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    return sketch_id, points


def test_solve_endpoints_return_the_free_points_and_honour_the_opt_out():
    sketch_id, points = _api_rectangle()
    body = client.post(f"/sketch/sketches/{sketch_id}/solve").json()
    assert (body["dof"], body["dof_is_lower_bound"], set(body["free_point_ids"])) == (1, False, {points[1], points[2]})

    # Mid-drag: no analysis, the client keeps its last answer.
    body = client.post(f"/sketch/sketches/{sketch_id}/solve", json={"anchor_point_ids": [points[2]], "freedom": False}).json()
    assert body["converged"] and body["free_point_ids"] is None

    # Drag end: anchors as well, and the colours refresh, from the structural pins only.
    body = client.post(f"/sketch/sketches/{sketch_id}/solve-and-refresh", json={"anchor_point_ids": [points[2]]}).json()
    assert (body["solve"]["dof"], set(body["solve"]["free_point_ids"])) == (1, {points[1], points[2]})


def test_a_constraint_value_edit_returns_the_freedom_too():
    sketch_id, points = _api_rectangle()
    sketch = all_sketches()[sketch_id]
    distance = next(c for c in sketch.constraints.values() if c.type == "line_distance")
    body = client.patch(f"/sketch/sketches/{sketch_id}/constraints/{distance.id}", json={"value": 30.0}).json()
    assert body["converged"]
    assert (body["dof"], set(body["free_point_ids"])) == (1, {points[1], points[2]})
    assert math.isclose(sketch.points[points[3]].y, 30.0, abs_tol=1e-6)
