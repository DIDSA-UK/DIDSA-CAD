"""Part 6 of docs/bug-report-2026-12-03-sketch-dof-plan.md: a code-0 solve's degrees of freedom and free Points from py-slvs's own count and
free-parameter test (the patch's `+didsa.2` items), with the freedom analysis's probes as the fallback (`app/sketch/freedom.py`, "From the
solver"). Each answer the flags give must be the probes' own: checked here on the sketches the freedom tests build, and by
`tests/freedom_side_by_side.py` on every analysis of the suite and every saved sketch."""

import copy
import itertools
import math
import random
import time

import pytest
from py_slvs import slvs

from app.sketch import freedom as freedom_module
from app.sketch.freedom import analyse_freedom
from app.sketch.models import Plane, Sketch
from app.sketch.solver import solve_sketch
from tests.test_sketch_freedom import (
    _file_sketches,
    _grid_of_rectangles,
    _hexagon_on_origin,
    _origin_rectangle,
    _random_sketch,
    _row_of_squares,
    _slot_on_origin,
)
from tests.timing import check_timing

# --- the patch, at py-slvs's own level ---------------------------------------------------------------------------------


def _line_system(verticals: int, *, find_free: bool = True) -> tuple[int, slvs.System, list[int]]:
    """A free Line (x1, y1, x2, y2) with `verticals` Vertical constraints; returns the result code, the solved system and the four params."""
    system = slvs.System()
    origin = system.addPoint3dV(0, 0, 0, group=1)
    normal = system.addNormal3dV(1, 0, 0, 0, group=1)
    workplane = system.addWorkplane(origin, normal, group=1)
    params = [system.addParamV(value, group=2) for value in (10.0, 10.0, 10.5, 30.0)]
    start = system.addPoint2d(workplane, params[0], params[1], group=2)
    end = system.addPoint2d(workplane, params[2], params[3], group=2)
    line = system.addLineSegment(start, end, group=2)
    for _ in range(verticals):
        system.addLineVertical(line, wrkpln=workplane, group=2)
    code = system.solve(group=2, findFreeParams=find_free)
    return code, system, params


def test_py_slvs_returns_each_parameters_free_flag_and_a_substituted_one_takes_its_partners():
    """The Vertical is "x1 = x2", which SolveSpace solves by substitution (x1 is replaced by x2). Unpatched, the flags never reached Python
    (`solve` copied back only `val`) and x1 read "not free" whatever x2's freedom."""
    code, system, params = _line_system(1)
    assert (code, system.Dof, system.Absorbed) == (0, 3, 0)
    assert [system.getParam(param).free for param in params] == [1, 1, 1, 1]
    assert system.getParam(params[0]).val == system.getParam(params[2]).val
    _, without, params = _line_system(1, find_free=False)
    assert [without.getParam(param).free for param in params] == [0, 0, 0, 0]  # only asked for


def test_py_slvs_counts_a_repeated_substitution_as_absorbed():
    """A Vertical given twice: the second is "x2 = x2" once the first is substituted. SolveSpace drops it and removes x2 anyway, so the
    system reads full rank (code 0) with `Dof` one short and both x's fixed. Unchanged by the patch, which only counts it."""
    code, system, params = _line_system(2)
    assert (code, system.Dof, system.Absorbed) == (0, 2, 1)
    assert [system.getParam(param).free for param in (params[0], params[2])] == [0, 0]
    assert slvs.System().Absorbed == -1  # before any solve


# --- the analysis: flags first, probes as the fallback -----------------------------------------------------------------


def _probes(sketch: Sketch) -> freedom_module.FreedomResult:
    result = analyse_freedom(sketch, solver_flags=False)
    assert result.answered_by in ("probes", "none")
    return result


def _flags(sketch: Sketch, monkeypatch) -> tuple[freedom_module.FreedomResult, str | None, int]:
    """The default analysis, with why the flags declined (None when they answered) and how many systems it built. An observer already
    set (the calibration logger) still sees every event."""
    events, builds = [], []
    real_build = freedom_module._build_system
    previous = freedom_module._observer

    def observe(event, data):
        if event == "solver_flags":
            events.append(data)
        if previous is not None:
            previous(event, data)

    with monkeypatch.context() as patch:
        patch.setattr(freedom_module, "_observer", observe)
        patch.setattr(freedom_module, "_build_system", lambda *a, **k: builds.append(1) or real_build(*a, **k))
        result = analyse_freedom(sketch)
    (event,) = events
    assert result.answered_by == ("flags" if event["reason"] is None else "probes")
    return result, event["reason"], len(builds)


def test_a_code_0_sketch_is_answered_by_the_flags_with_one_system(monkeypatch):
    sketch, points, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    assert solve_sketch(sketch, freedom=False).result_code == 0
    result, declined, builds = _flags(sketch, monkeypatch)
    assert declined is None and builds == 1  # the base solve alone: no probe
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (1, False, {points[1], points[2]})


def test_the_repeated_vertical_falls_back_to_the_probes_and_is_counted_right(monkeypatch):
    """`test_a_repeated_vertical_is_counted_right_where_py_slvs_is_not`, through the flags: they decline (absorbed), the probes count 3."""
    sketch = Sketch(id="twice", plane=Plane.XY)
    sketch.origin_point()
    line = sketch.add_line(sketch.add_point(10.0, 10.0).id, sketch.add_point(10.0, 30.0).id)
    sketch.add_vertical_constraint(line.id)
    sketch.add_vertical_constraint(line.id)
    assert solve_sketch(sketch, freedom=False).converged
    result, declined, builds = _flags(sketch, monkeypatch)
    assert declined == "absorbed" and builds > 1
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (3, False, {line.start_point_id, line.end_point_id})


def test_a_sketch_with_nothing_free_needs_no_solve():
    sketch, _, lines = _origin_rectangle()
    sketch.add_line_distance_constraint(lines[0], lines[2], 25.0)
    sketch.add_line_distance_constraint(lines[1], lines[3], 40.0)
    for point_id in list(sketch.points):
        if point_id != sketch.origin_point_id:
            sketch.add_fixed_constraint(point_id)
    assert analyse_freedom(sketch) == freedom_module.FreedomResult(dof=0, dof_is_lower_bound=False, free_point_ids=frozenset())


# --- side by side: the same answer as the probes -----------------------------------------------------------------------


def _row(n: int, size: float, **kwargs) -> Sketch:
    return _row_of_squares(n, size, **kwargs)[0]


def _sketches() -> dict[str, Sketch]:
    cases = {
        "circle report": _file_sketches("Sketch_incorrectly_shows_fully_constrained_circle.didsa")[0],
        "slot report": _file_sketches("Sketch_incorrectly_shows_fully_constrained_slot.didsa")[0],
        "slot on the origin": _slot_on_origin()[0],
        "hexagon across flats": _hexagon_on_origin()[0],
        "25 rectangles": _grid_of_rectangles(),
        "row of ten squares": _row(10, 5.0),
        "row of ten squares, a width missing": _row(10, 0.5, skip_width=4),
    }
    for i, sketch in enumerate(_file_sketches("Sketch_circle_lost_diameter.didsa")):
        cases[f"lost-diameter sketch {i + 1}"] = sketch
    rng = random.Random(61206)
    for i in range(40):
        sketch = _random_sketch(rng)
        if solve_sketch(copy.deepcopy(sketch), freedom=False).converged:  # a random sketch can conflict: no analysis either way
            cases[f"random {i}"] = sketch
    return cases


_CASES = _sketches()


@pytest.mark.parametrize("name", sorted(_CASES))
def test_the_flags_give_the_probes_answer(name, monkeypatch):
    sketch = copy.deepcopy(_CASES[name])
    assert solve_sketch(sketch, freedom=False).converged
    probes = _probes(sketch)
    flags, declined, _ = _flags(sketch, monkeypatch)
    if declined is None:
        assert not flags.dof_is_lower_bound
        assert not probes.dof_is_lower_bound
    assert (flags.dof, flags.dof_is_lower_bound, flags.free_point_ids) == (probes.dof, probes.dof_is_lower_bound, probes.free_point_ids)


def test_a_free_helper_parameter_falls_back_to_the_probes(monkeypatch):
    """A Point-to-Circle distance adds a helper Point on the circle (`_PySlvsBuilder._point_on_circle_helper`) whose parameters are unknowns
    of their own: it moves with the circle, so it reads free, and `Dof` counts it. The flags cannot tell whether the count holds a freedom no
    sketch Point shows, so the probes answer."""
    sketch = Sketch(id="helper", plane=Plane.XY)
    origin = sketch.origin_point()
    circle = sketch.add_circle(origin.id, radius=10.0)
    point = sketch.add_point(30.0, 5.0)
    sketch.add_point_circle_distance_constraint(point.id, circle.id, 15.0)
    assert solve_sketch(sketch, freedom=False).result_code == 0
    result, declined, builds = _flags(sketch, monkeypatch)
    assert declined == "a helper parameter is free" and builds > 1
    assert (result.dof, result.dof_is_lower_bound) == (2, False)  # the radius, and the Point sliding round at its distance
    assert {point.id, circle.radius_point_id} <= result.free_point_ids  # (with the Circle's cardinal Points)
    assert origin.id not in result.free_point_ids


@pytest.mark.parametrize("length", [0.0001, 0.01, 0.1, 10.0])
def test_a_tiny_feature_is_counted_right_where_the_probes_were_not(length, monkeypatch):
    """Found by the side by side (`test_stage15_constraints.py`'s 0.0001 mm distance): two free Points and one distance have 4 - 1 = 3 DOF at
    any length. The probes' nudge (0.02 mm at least) is far larger than such a feature: they read 2 at 0.0001 mm and 4 at 0.01 and 0.1 mm."""
    sketch = Sketch(id="tiny", plane=Plane.XY)
    sketch.origin_point()
    a, b = sketch.add_point(0.0, 0.0), sketch.add_point(length, 0.0)
    sketch.add_distance_constraint(a.id, b.id, length)
    assert solve_sketch(sketch, freedom=False).result_code == 0
    result, declined, _ = _flags(sketch, monkeypatch)
    assert declined is None
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (3, False, {a.id, b.id})
    if length < 1.0:
        assert _probes(sketch).dof != 3  # what the flags replace here; if the probes improve, drop this line


def test_4a_reads_no_failed_list(monkeypatch):
    """Part 6's timing of 4a through the route: a refused implied Parallel on 25 rectangles spent 136 of its 141 ms in py-slvs's "which
    constraint to remove" search, made for the code-5 "after" and never read. The check solves without it (`solve_sketch(find_failed=False)`)."""
    from app.sketch.redundancy import check_redundancy

    before = _grid_of_rectangles()
    bottom, _, top, _ = list(before.entities)[:4]
    after = copy.deepcopy(before)
    after.add_parallel_constraint(bottom, top)
    report_failed = []
    real_solve = slvs.System.solve

    def recording_solve(self, *args, **kwargs):
        report_failed.append(kwargs.get("reportFailed"))
        return real_solve(self, *args, **kwargs)

    monkeypatch.setattr(slvs.System, "solve", recording_solve)
    check = check_redundancy(before, after)
    assert check.redundant and check.implied_by_rank
    assert True not in report_failed
    assert check.after.solver_reported_failed_constraint_ids == []


def test_4a_compares_counts_from_one_method(monkeypatch):
    monkeypatch.setattr(freedom_module, "_SOLVER_FLAGS", True)  # the default; the mixed case needs the flags on
    """Review of #463: the flags can answer "before" and the probes "after" (here the new constraint adds a free helper Point), and the probes
    read a 0.01 mm feature one high (`test_a_tiny_feature_is_counted_right_where_the_probes_were_not`), so the two counts read the same (6 and
    6) and a dimension that does take a freedom was refused. Mixed answers are now both the probes' (the old rule): 7 and 6, created."""
    from app.sketch.redundancy import check_redundancy

    before = Sketch(id="mixed", plane=Plane.XY)
    origin = before.origin_point()
    a, b = before.add_point(0.0, 0.0), before.add_point(0.01, 0.0)
    before.add_distance_constraint(a.id, b.id, 0.01)
    circle = before.add_circle(origin.id, radius=10.0)
    point = before.add_point(30.0, 5.0)
    assert solve_sketch(copy.deepcopy(before), freedom=False).converged
    after = copy.deepcopy(before)
    after.add_point_circle_distance_constraint(point.id, circle.id, math.hypot(30.0, 5.0) - 10.0)
    assert analyse_freedom(before, solver_flags=True).answered_by == "flags"
    assert analyse_freedom(after, solver_flags=True).answered_by == "probes"  # the helper Point
    check = check_redundancy(before, after)
    assert check.analysed and not check.redundant
    assert check.after.dof == check.before.dof - 1


def test_the_flags_stay_affordable_on_a_long_chain(monkeypatch):
    """Review of #463: upstream's free test re-wrote the Jacobian once per unknown (about n^4: 49 s for a chain of 400 free Points here); the
    patch's asks every column at once (O(m^2 n), the order of a Newton step). A chain of 200 free Points and 199 distances: DOF 201, every
    Point free, one system."""
    sketch = Sketch(id="chain", plane=Plane.XY)
    sketch.origin_point()
    points = [sketch.add_point(10.0 * i, 3.0 * math.sin(i)) for i in range(200)]
    for p, q in itertools.pairwise(points):
        sketch.add_distance_constraint(p.id, q.id, math.hypot(q.x - p.x, q.y - p.y))
    assert solve_sketch(sketch, freedom=False).result_code == 0
    started = time.perf_counter()
    result, declined, builds = _flags(sketch, monkeypatch)
    elapsed = time.perf_counter() - started
    assert declined is None and builds == 1
    assert (result.dof, result.dof_is_lower_bound, len(result.free_point_ids)) == (201, False, 200)
    check_timing(elapsed * 1000, 500.0, "chain of 200 free Points, freedom from the flags (2.7 s with upstream's free test)", unit="ms")


@pytest.mark.parametrize("scale", [0.001, 1.0, 1000.0])
def test_the_flags_do_not_depend_on_the_sketchs_scale(scale, monkeypatch):
    """Second review of #463: the patch's free test is not upstream's, which cut a rank at an absolute 1e-8 in the sketch's units; the patch
    asks whether a parameter's unit vector is outside the Jacobian's row space, whatever the rows' size. The rectangle of `_origin_rectangle`
    with its height, from 0.04 mm to 40 m wide: DOF 1 (the width), only the two right-hand corners free."""
    sketch = Sketch(id="scaled", plane=Plane.XY)
    origin = sketch.origin_point()
    width, height = 40.0 * scale, 25.0 * scale
    points = [sketch.add_point(x, y) for x, y in ((0.0, 0.0), (width, 0.0), (width, height), (0.0, height))]
    lines = [sketch.add_line(points[i].id, points[(i + 1) % 4].id) for i in range(4)]
    for line, kind in zip(lines, ("horizontal", "vertical", "horizontal", "vertical")):
        getattr(sketch, f"add_{kind}_constraint")(line.id)
    sketch.add_coincident_constraint(points[0].id, origin.id)
    sketch.add_line_distance_constraint(lines[0].id, lines[2].id, height)
    assert solve_sketch(sketch, freedom=False).result_code == 0
    result, declined, _ = _flags(sketch, monkeypatch)
    assert declined is None
    assert (result.dof, result.dof_is_lower_bound, result.free_point_ids) == (1, False, {points[1].id, points[2].id})
