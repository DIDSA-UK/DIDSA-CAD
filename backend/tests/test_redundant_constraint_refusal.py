"""Part 4a of docs/bug-report-2026-12-03-sketch-dof-plan.md: a new constraint or dimension that does not lower the degrees of freedom of a sketch
that converges is refused (`422 redundant_constraint`, kind "dimension" or "relation"), not added. A conflicting one keeps the old path (created;
the clients take it back), and doubt (a lower bound on either side) creates it as before. 4b and 4c are the clients' (a refused inferred relation
is dropped, the line-to-line distance's companion Parallel is made only when not refused); the API sequences they send are checked here."""

import copy
import json
import math
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from app.document.native_format import sketch_from_dict
from app.main import app
from app.sketch import freedom as freedom_module
from app.sketch.freedom import FreedomResult, unpinned_point_ids
from app.sketch.models import Plane, Sketch
from app.sketch.redundancy import check_redundancy
from app.sketch.solver import solve_sketch
from app.sketch.store import add_sketch, all_sketches
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})

_DATA = Path(__file__).parent / "data"


def _new_sketch() -> str:
    return client.post("/sketch/sketches", json={"plane": "XY"}).json()["id"]


def _post_constraint(sketch_id: str, body: dict):
    return client.post(f"/sketch/sketches/{sketch_id}/constraints", json=body)


def _assert_refused(response, kind: str) -> None:
    assert response.status_code == 422, response.text
    detail = response.json()["detail"]
    assert detail["type"] == "redundant_constraint"
    assert detail["kind"] == kind
    assert detail["message"] == {"dimension": "Already defined by other dimensions or relations", "relation": "Already implied"}[kind]


def _solve(sketch_id: str) -> dict:
    return client.post(f"/sketch/sketches/{sketch_id}/solve").json()


def _api_origin_rectangle(sketch_id: str, w: float = 40.0, h: float = 25.0) -> tuple[list[str], list[str]]:
    """A rectangle from the origin drawn as the line tool draws it: four Points, four Lines, each Line's inferred Horizontal / Vertical posted
    after it, the first corner coincident with the origin."""
    origin_id = all_sketches()[sketch_id].origin_point_id
    corners = [(0.0, 0.0), (w, 0.0), (w, h), (0.0, h)]
    points = [client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": x, "y": y}).json()["id"] for x, y in corners]
    assert _post_constraint(sketch_id, {"type": "coincident", "point_a_id": points[0], "point_b_id": origin_id}).status_code == 201
    lines = []
    for i in range(4):
        line_id = client.post(
            f"/sketch/sketches/{sketch_id}/lines", json={"start_point_id": points[i], "end_point_id": points[(i + 1) % 4]}
        ).json()["id"]
        lines.append(line_id)
        kind = "horizontal" if i % 2 == 0 else "vertical"
        assert _post_constraint(sketch_id, {"type": kind, "line_id": line_id}).status_code == 201, kind
    return points, lines


def _constraint_types(sketch_id: str) -> list[str]:
    return sorted(c.type for c in all_sketches()[sketch_id].constraints.values())


# --- the two reports 4b and 4c fix --------------------------------------------------------------------------------------


def test_the_rectangle_repro_ends_with_code_0_and_no_parallel():
    """Report 1 (4c): one line-to-line distance between the rectangle's horizontal sides, then its companion Parallel, as both clients send
    them. The Parallel restates the two Horizontals and is refused; the sketch solves without redundancy and keeps one DOF (the width)."""
    sketch_id = _new_sketch()
    points, lines = _api_origin_rectangle(sketch_id)
    made = _post_constraint(sketch_id, {"type": "line_distance", "line1_id": lines[0], "line2_id": lines[2], "distance": 25.0})
    assert made.status_code == 201, made.text
    before = copy.deepcopy(all_sketches()[sketch_id].constraints)

    _assert_refused(_post_constraint(sketch_id, {"type": "parallel", "line1_id": lines[0], "line2_id": lines[2]}), "relation")

    assert all_sketches()[sketch_id].constraints.keys() == before.keys()  # nothing left behind
    assert "parallel" not in _constraint_types(sketch_id)
    body = _solve(sketch_id)
    assert (body["converged"], body["result_code"], body["dof"], body["dof_is_lower_bound"]) == (True, 0, 1, False)
    assert set(body["free_point_ids"]) == {points[1], points[2]}


def test_drawing_the_circle_and_a_line_across_it_leaves_no_horizontal():
    """Report 2 (4b): a circle on the origin and a line from its W to its E cardinal Point; the line tool's inferred Horizontal restates what
    the cardinal Points already say and is refused, so the drawing solves with code 0 and the radius as its one freedom."""
    sketch_id = _new_sketch()
    origin_id = all_sketches()[sketch_id].origin_point_id
    centre = client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": 0.0, "y": 0.0}).json()["id"]
    assert _post_constraint(sketch_id, {"type": "coincident", "point_a_id": centre, "point_b_id": origin_id}).status_code == 201
    circle = client.post(f"/sketch/sketches/{sketch_id}/circles", json={"center_point_id": centre, "radius": 30.0}).json()
    north, east, south, west = circle["cardinal_point_ids"]
    line_id = client.post(f"/sketch/sketches/{sketch_id}/lines", json={"start_point_id": west, "end_point_id": east}).json()["id"]

    _assert_refused(_post_constraint(sketch_id, {"type": "horizontal", "line_id": line_id}), "relation")

    assert "horizontal" not in _constraint_types(sketch_id)
    body = _solve(sketch_id)
    assert (body["converged"], body["result_code"], body["dof"], body["dof_is_lower_bound"]) == (True, 0, 1, False)


# The line the circle report's user Horizontal was on. The file was regenerated without that Horizontal (plan part 4: it restated two
# of the Circle's cardinal ties, and a redundant sketch no longer converges).
_CIRCLE_REPORT_HORIZONTAL_LINE = "a98f58b1-ab5d-489b-87a5-6d50161bd792"


def test_the_circle_reports_own_horizontal_is_refused_when_made_again():
    """The attached file itself, without its user Horizontal: the sketch has no redundancy, and making the Horizontal again is refused."""
    sketch_id, sketch = _stored_file_sketch("bug_report_2026_12_03/Sketch_incorrectly_shows_fully_constrained_circle.didsa", "coincident")
    body = _solve(sketch_id)
    assert (body["result_code"], body["dof"], body["dof_is_lower_bound"]) == (0, 1, False)
    _assert_refused(_post_constraint(sketch_id, {"type": "horizontal", "line_id": _CIRCLE_REPORT_HORIZONTAL_LINE}), "relation")
    assert not any(c.type == "horizontal" for c in sketch.constraints.values())


# --- 4a: dimensions and relations ---------------------------------------------------------------------------------------


def test_a_redundant_dimension_is_refused():
    """A fully dimensioned rectangle: a plain distance between two corners the width already sets is refused as a dimension, even at the
    value it has (a value that differs would conflict instead)."""
    sketch_id = _new_sketch()
    points, lines = _api_origin_rectangle(sketch_id)
    for a, b, value in ((lines[0], lines[2], 25.0), (lines[1], lines[3], 40.0)):
        assert _post_constraint(sketch_id, {"type": "line_distance", "line1_id": a, "line2_id": b, "distance": value}).status_code == 201
    assert (_solve(sketch_id)["dof"], _solve(sketch_id)["result_code"]) == (0, 0)
    count = len(all_sketches()[sketch_id].constraints)

    _assert_refused(_post_constraint(sketch_id, {"point_a_id": points[0], "point_b_id": points[1], "distance": 40.0}), "dimension")
    _assert_refused(
        _post_constraint(sketch_id, {"type": "angle", "line1_id": lines[0], "line2_id": lines[1], "angle_degrees": 90.0}), "dimension"
    )
    assert len(all_sketches()[sketch_id].constraints) == count


def test_a_redundant_relation_is_refused_and_one_that_lowers_the_dof_is_kept():
    sketch_id = _new_sketch()
    _, lines = _api_origin_rectangle(sketch_id)
    _assert_refused(_post_constraint(sketch_id, {"type": "perpendicular", "line1_id": lines[0], "line2_id": lines[1]}), "relation")
    _assert_refused(_post_constraint(sketch_id, {"type": "vertical", "line_id": lines[1]}), "relation")  # the same Vertical again
    made = _post_constraint(sketch_id, {"type": "equal_length", "line1_id": lines[0], "line2_id": lines[1]})
    assert made.status_code == 201, made.text
    body = _solve(sketch_id)
    assert (body["converged"], body["result_code"], body["dof"]) == (True, 0, 1)


def test_a_conflicting_dimension_still_takes_the_old_path():
    """A value the sketch cannot meet is not redundant: it is created (201) and the solve does not converge, which is what the clients' take-back
    reads."""
    sketch_id = _new_sketch()
    points, lines = _api_origin_rectangle(sketch_id)
    assert _post_constraint(sketch_id, {"type": "line_distance", "line1_id": lines[0], "line2_id": lines[2], "distance": 25.0}).status_code == 201
    made = _post_constraint(sketch_id, {"point_a_id": points[0], "point_b_id": points[3], "distance": 30.0, "orientation": "vertical"})
    assert made.status_code == 201, made.text
    assert not _solve(sketch_id)["converged"]


def test_doubt_on_either_side_creates_the_constraint_as_before(monkeypatch):
    """Refuse only on an exact answer: with the analysis reporting a lower bound, a restatement that py-slvs solves at code 0 (a second
    Vertical on a free line: SolveSpace absorbs the repeat by substitution) is created as before. (A restatement py-slvs answers 4 / 5 for
    is refused on that answer, without the analysis: `test_a_restatement_py_slvs_cannot_probe_is_refused_by_its_rank_answer`.)"""
    sketch_id = _new_sketch()
    sketch = all_sketches()[sketch_id]
    line = sketch.add_line(sketch.add_point(1.0, 2.0).id, sketch.add_point(1.0, 9.0).id)
    assert _post_constraint(sketch_id, {"type": "vertical", "line_id": line.id}).status_code == 201

    def doubt(sketch):
        return FreedomResult(dof=1, dof_is_lower_bound=True, free_point_ids=unpinned_point_ids(sketch))

    monkeypatch.setattr(freedom_module, "analyse_freedom", doubt)
    made = _post_constraint(sketch_id, {"type": "vertical", "line_id": line.id})
    assert made.status_code == 201, made.text


def test_a_sketch_that_does_not_converge_is_not_checked():
    """Nothing to compare with: a sketch already in conflict takes a new constraint as before, even a redundant one."""
    sketch_id = _new_sketch()
    points, lines = _api_origin_rectangle(sketch_id)
    assert _post_constraint(sketch_id, {"type": "line_distance", "line1_id": lines[0], "line2_id": lines[2], "distance": 25.0}).status_code == 201
    assert _post_constraint(sketch_id, {"point_a_id": points[0], "point_b_id": points[3], "distance": 30.0, "orientation": "vertical"}).status_code == 201
    assert _post_constraint(sketch_id, {"type": "parallel", "line1_id": lines[0], "line2_id": lines[2]}).status_code == 201


def test_a_provisional_dimension_and_an_undo_that_puts_one_back_are_not_checked():
    """A provisional dimension never reaches the solver (a shape tool's placeholder), and a create carrying `number` is an undo re-creating what the
    user deleted: neither is refused."""
    sketch_id = _new_sketch()
    points, lines = _api_origin_rectangle(sketch_id)
    for a, b, value in ((lines[0], lines[2], 25.0), (lines[1], lines[3], 40.0)):
        assert _post_constraint(sketch_id, {"type": "line_distance", "line1_id": a, "line2_id": b, "distance": value}).status_code == 201
    made = _post_constraint(sketch_id, {"point_a_id": points[0], "point_b_id": points[2], "distance": 47.17, "provisional": True})
    assert made.status_code == 201, made.text
    made = _post_constraint(sketch_id, {"type": "parallel", "line1_id": lines[0], "line2_id": lines[2], "number": 40})
    assert made.status_code == 201, made.text


def test_errors_of_the_add_itself_are_unchanged():
    sketch_id = _new_sketch()
    _, lines = _api_origin_rectangle(sketch_id)
    assert _post_constraint(sketch_id, {"type": "horizontal", "line_id": "no-such-line"}).status_code == 404
    assert _post_constraint(sketch_id, {"type": "parallel", "line1_id": lines[0], "line2_id": lines[0]}).status_code == 400


def test_a_refused_constraint_leaves_every_point_where_it_was():
    """The check solves scratch copies: a sketch not yet solved (a corner dragged off square) keeps its Points exactly where they were when a
    constraint is refused."""
    sketch_id = _new_sketch()
    points, lines = _api_origin_rectangle(sketch_id)
    sketch = all_sketches()[sketch_id]
    sketch.points[points[2]].x += 3.0
    where = {pid: (p.x, p.y) for pid, p in sketch.points.items()}
    _assert_refused(_post_constraint(sketch_id, {"type": "vertical", "line_id": lines[1]}), "relation")
    assert {pid: (p.x, p.y) for pid, p in sketch.points.items()} == where


# --- the row of squares (found by part 1) -------------------------------------------------------------------------------


def test_a_redundant_height_on_a_row_of_squares_is_refused_and_the_row_reads_exact():
    """Each square's height restates the first one's through the shared vertical edges: the second square's height is refused, and the row,
    with every width dimensioned, reads exactly fixed with no redundancy."""
    from tests.test_sketch_freedom import _row_of_squares

    sketch, bottom, top = _row_of_squares(4, 5.0)
    sketch_id = _store(sketch)
    bottom_lines = [l for l in sketch.lines() if l.start_point_id in {p.id for p in bottom} and l.end_point_id in {p.id for p in bottom}]
    top_lines = [l for l in sketch.lines() if l.start_point_id in {p.id for p in top} and l.end_point_id in {p.id for p in top}]
    second_bottom = next(l for l in bottom_lines if l.start_point_id == bottom[1].id)
    second_top = next(l for l in top_lines if l.start_point_id == top[1].id)

    response = _post_constraint(
        sketch_id, {"type": "line_distance", "line1_id": second_bottom.id, "line2_id": second_top.id, "distance": 5.0}
    )
    _assert_refused(response, "dimension")
    body = _solve(sketch_id)
    assert (body["converged"], body["result_code"], body["dof"], body["dof_is_lower_bound"], body["free_point_ids"]) == (True, 0, 0, False, [])


# --- the saved files' user-made redundancy (the audit's list) -------------------------------------------------------------


def test_the_mitred_frame_members_restating_angle_is_refused_when_made_again():
    """`audit_sketch_redundancy.py` named two Angles and a Perpendicular in the mitred frame member, one restating the others: the sketch
    without the first Angle (as the files are now) has no redundancy, and making that Angle again is refused."""
    sketch_id, sketch = _stored_file_sketch("mitred_frame_member.didsa.json", "angle")
    # The files were regenerated without this Angle (plan part 4); its lines and value as they were.
    body = {
        "type": "angle",
        "line1_id": "24881fce-69d5-4080-bd66-06307fdf5cf9",
        "line2_id": "a989c04d-8c16-40c8-8890-901e3d2ad6cf",
        "angle_degrees": 45.0,
    }
    assert {body["line1_id"], body["line2_id"]} <= set(sketch.entities)
    assert _solve(sketch_id)["result_code"] == 0
    _assert_refused(_post_constraint(sketch_id, body), "dimension")


# --- the check itself ---------------------------------------------------------------------------------------------------


def _origin_line(b: tuple[float, float]) -> tuple[Sketch, str]:
    """A line from a Point coincident with the origin to `b`, not solved (the first Point sits off the origin)."""
    sketch = Sketch(id="untouched", plane=Plane.XY)
    origin = sketch.origin_point()
    a = sketch.add_point(3.0, 4.0)
    end = sketch.add_point(*b)
    line = sketch.add_line(a.id, end.id)
    sketch.add_coincident_constraint(a.id, origin.id)
    return sketch, line.id


def test_the_check_never_touches_the_sketches_it_is_given():
    for b in ((9.0, 1.0), (9.0, 4.0)):  # a Horizontal that moves the end, and one that already holds once the start is on the origin
        sketch, line_id = _origin_line(b)
        after = copy.deepcopy(sketch)
        after.add_horizontal_constraint(line_id)
        where = {pid: (p.x, p.y) for pid, p in sketch.points.items()}
        where_after = {pid: (p.x, p.y) for pid, p in after.points.items()}
        check_redundancy(sketch, after)
        assert {pid: (p.x, p.y) for pid, p in sketch.points.items()} == where
        assert {pid: (p.x, p.y) for pid, p in after.points.items()} == where_after


def test_a_constraint_that_moves_a_point_is_not_analysed_one_that_moves_nothing_is():
    sketch, line_id = _origin_line((9.0, 1.0))  # once the start is on the origin, the end is 1 mm above it: a Horizontal moves it
    after = copy.deepcopy(sketch)
    after.add_horizontal_constraint(line_id)
    check = check_redundancy(sketch, after)
    assert not check.analysed and check.moved > 0.5 and not check.redundant

    sketch, line_id = _origin_line((9.0, 0.0))  # the end already level with the origin: nothing moves, both counts are read (2 then 1)
    after = copy.deepcopy(sketch)
    after.add_horizontal_constraint(line_id)
    check = check_redundancy(sketch, after)
    assert check.analysed and check.moved <= 1e-3 and (check.before.dof, check.after.dof) == (2, 1) and not check.redundant

    sketch_id = _new_sketch()  # report 1: a rectangle from the origin with a line-to-line distance; its Parallel is implied, nothing moves
    _, lines = _api_origin_rectangle(sketch_id)
    assert _post_constraint(sketch_id, {"type": "line_distance", "line1_id": lines[0], "line2_id": lines[2], "distance": 25.0}).status_code == 201
    rectangle = all_sketches()[sketch_id]
    with_parallel = copy.deepcopy(rectangle)
    with_parallel.add_parallel_constraint(lines[0], lines[2])
    check = check_redundancy(rectangle, with_parallel)
    # Since the plan's deletion step: py-slvs answers 5 with it, nothing moved, so it is refused on that rank answer, without the analyses.
    assert check.implied_by_rank and not check.analysed and check.moved <= 1e-3 and check.after.result_code == 5 and check.redundant


def test_a_count_that_rose_at_one_solution_is_doubt_not_a_refusal(monkeypatch):
    """At one solution an added equation can only keep or lower the count; one that rose is a counting error, and nothing is refused on it."""
    sketch = Sketch(id="free", plane=Plane.XY)
    sketch.origin_point()
    line_id = sketch.add_line(sketch.add_point(1.0, 2.0).id, sketch.add_point(8.0, 2.0).id).id
    once = copy.deepcopy(sketch)
    once.add_horizontal_constraint(line_id)
    twice = copy.deepcopy(once)
    twice.add_horizontal_constraint(line_id)  # a free line: py-slvs absorbs the repeat at code 0, so the counts decide
    counts = iter([1, 2])

    def rising(solved):
        return FreedomResult(dof=next(counts), dof_is_lower_bound=False, free_point_ids=frozenset())

    monkeypatch.setattr(freedom_module, "analyse_freedom", rising)
    check = check_redundancy(once, twice)
    assert check.analysed and (check.before.dof, check.after.dof) == (1, 2) and not check.redundant


def test_an_implied_constraint_is_refused_even_when_the_stored_sketch_is_not_at_a_solution():
    """A Point edited with no solve since: the "after" solve starts where the "before" solve left the Points, so the implied Parallel still
    moves nothing and is refused."""
    sketch_id = _new_sketch()
    points, lines = _api_origin_rectangle(sketch_id)
    assert _post_constraint(sketch_id, {"type": "line_distance", "line1_id": lines[0], "line2_id": lines[2], "distance": 25.0}).status_code == 201
    corner = all_sketches()[sketch_id].points[points[2]]
    corner.x, corner.y = corner.x + 3.0, corner.y - 2.0  # off the rectangle, as a drag the client has not solved yet would leave it
    _assert_refused(_post_constraint(sketch_id, {"type": "parallel", "line1_id": lines[0], "line2_id": lines[2]}), "relation")


def test_a_constraint_the_solve_moves_geometry_for_is_never_refused():
    """Found by DIDSA-VR's e2e_sketch_dimension_types: two lines, an arc, two circles and a free point, dimensioned one by one with a solve after
    each (as the clients do). The Circle-Circle distance moves the circles to hold (so it is not implied), but its "after" count was read at the
    moved solution as 20 against 19 before, both exact, and it was refused. A constraint the solve has to move geometry for is now created
    without comparing counts read at two different solutions."""
    sketch_id = _new_sketch()

    def point(x: float, y: float) -> str:
        return client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": x, "y": y}).json()["id"]

    def line(a, b):
        start, end = point(*a), point(*b)
        line_id = client.post(f"/sketch/sketches/{sketch_id}/lines", json={"start_point_id": start, "end_point_id": end}).json()["id"]
        return line_id, start, end

    def circle(centre, rim) -> str:
        body = {"center_point_id": point(*centre), "radius_point_id": point(*rim)}
        return client.post(f"/sketch/sketches/{sketch_id}/circles", json=body).json()["id"]

    def solve() -> dict:
        response = client.post(f"/sketch/sketches/{sketch_id}/solve-and-refresh", json={})
        assert response.status_code == 200
        return response.json()["solve"]

    line_a, a_start, a_end = line((10, 10), (70, 50))
    line_b, b_start, _ = line((10, 110), (90, 110))
    arc_body = {"center_point_id": point(200, 0), "start_point_id": point(230, 0), "end_angle": math.pi / 2}
    arc = client.post(f"/sketch/sketches/{sketch_id}/arcs", json=arc_body).json()["id"]
    c1, c2, free = circle((200, 140), (210, 140)), circle((260, 140), (268, 140)), point(120, -40)
    solve()
    bodies = [
        {"type": "arc_length", "arc_id": arc, "length": 30 * math.pi / 2},
        {"type": "horizontal_angle", "line_id": line_a, "angle_degrees": math.degrees(math.atan2(40, 60)), "quadrant": 3},
        {"type": "point_angle", "vertex_point_id": a_start, "point1_id": a_end, "point2_id": b_start,
         "angle_degrees": math.degrees(math.atan2(100, 0) - math.atan2(40, 60))},
        {"type": "point_circle_distance", "point_id": free, "circle_or_arc_id": c2, "distance": 20.0, "side": "min"},
        {"type": "circle_distance", "entity1_id": c1, "entity2_id": c2, "distance": 42.0, "side": "min"},
        {"type": "line_circle_distance", "line_id": line_b, "circle_or_arc_id": c1, "distance": 20.0, "side": "min"},
    ]
    for body in bodies:
        response = _post_constraint(sketch_id, body)
        assert response.status_code == 201, (body["type"], response.json())
        assert solve()["converged"]


def test_a_plan_dimension_the_sketch_already_implies_is_skipped_not_a_failed_step():
    """The AI plan's dry run calls the create route directly and dimensions every two-point line at its drawn length. A braced rectangle's
    second diagonal is already set by the other five lines' lengths: its dimension is refused (4a), and the step goes on without it (4a's first
    commit failed the step, leaving the line drawn but unresolved for later steps)."""
    part = client.post("/document/parts", json={"name": "Braced"}).json()
    steps = [{"local_id": "sk1", "kind": "sketch", "plane": "XY"}]
    for i, (x, y) in enumerate([(0, 0), (60, 0), (60, 40), (0, 40)], 1):
        steps.append({"local_id": f"p{i}", "kind": "sketch_point", "sketch_feature_id": "sk1", "x": x, "y": y})
    for n, (a, b) in enumerate([(1, 2), (2, 3), (3, 4), (4, 1), (1, 3), (2, 4)], 1):
        steps.append({"local_id": f"l{n}", "kind": "sketch_line", "sketch_feature_id": "sk1", "start_point_id": f"p{a}", "end_point_id": f"p{b}"})
    response = client.post(f"/document/parts/{part['id']}/ai-plan/validate", json={"version": 1, "steps": steps})
    assert response.status_code == 200
    results = {r["local_id"]: r for r in response.json()["results"]}
    assert all(results[f"l{n}"]["ok"] for n in range(1, 7)), {k: r["error"] for k, r in results.items() if not r["ok"]}


# --- helpers ------------------------------------------------------------------------------------------------------------


def _store(sketch: Sketch) -> str:
    sketch_id = _new_sketch()  # a fresh id the store knows; the built sketch takes its place
    sketch.id = sketch_id
    add_sketch(sketch)
    return sketch_id


def _stored_file_sketch(relative: str, having: str) -> tuple[str, Sketch]:
    """The first sketch of the native file `relative` with a constraint of type `having`, solved, in the store under a fresh id."""
    with open(_DATA / relative) as f:
        data = json.load(f)
    sketches = [sketch_from_dict(sketch_data) for sketch_data in data["sketches"]]
    sketch = next(s for s in sketches if any(c.type == having for c in s.constraints.values()))
    sketch_id = _store(sketch)
    solve_sketch(sketch)
    return sketch_id, sketch


# --- 4a with the deletion step (plan part 4, "4a with the deletion"; found by 4a-4c) -----------------------------------------------


def test_a_restatement_py_slvs_cannot_probe_is_refused_by_its_rank_answer():
    """Found by 4a-4c (1): a second Horizontal on the bottom edge of a line-drawn rectangle with a line-to-line distance solves where it is at
    code 5, but from any nudge py-slvs answers code 1, so the freedom analysis could only answer doubt and the constraint was created. Since
    the deletion step "before" at code 0 and "after" at code 4 / 5 with nothing moved is refused without the analysis: "Already implied"."""
    sketch_id = _new_sketch()
    _, lines = _api_origin_rectangle(sketch_id)
    assert _post_constraint(sketch_id, {"type": "line_distance", "line1_id": lines[0], "line2_id": lines[2], "distance": 25.0}).status_code == 201
    count = len(all_sketches()[sketch_id].constraints)

    _assert_refused(_post_constraint(sketch_id, {"type": "horizontal", "line_id": lines[0]}), "relation")
    assert len(all_sketches()[sketch_id].constraints) == count
    body = _solve(sketch_id)
    assert (body["converged"], body["result_code"], body["dof"], body["dof_is_lower_bound"]) == (True, 0, 1, False)


def test_that_rectangle_drags_through_the_drag_route():
    """Found by 4a-4c: a drag of that sketch "probably fails (the main solve from a nudge answers code 1)". That was with the second Horizontal
    in it, which is now refused; the sketch the user has drags. A mid-drag solve (anchored, no analysis) and the drop's solve-and-refresh each
    keep the height and move the free side."""
    sketch_id = _new_sketch()
    points, lines = _api_origin_rectangle(sketch_id)
    assert _post_constraint(sketch_id, {"type": "line_distance", "line1_id": lines[0], "line2_id": lines[2], "distance": 25.0}).status_code == 201
    _assert_refused(_post_constraint(sketch_id, {"type": "horizontal", "line_id": lines[0]}), "relation")
    sketch = all_sketches()[sketch_id]

    for step, (x, y) in enumerate(((44.0, 26.0), (50.0, 28.0), (55.0, 30.0))):
        sketch.points[points[2]].x, sketch.points[points[2]].y = x, y  # where the hand has the top-right corner (PATCH, as the clients send)
        if step < 2:
            body = client.post(f"/sketch/sketches/{sketch_id}/solve", json={"anchor_point_ids": [points[2]], "freedom": False}).json()
        else:
            body = client.post(f"/sketch/sketches/{sketch_id}/solve-and-refresh", json={"anchor_point_ids": [points[2]]}).json()["solve"]
        assert (body["converged"], body["result_code"]) == (True, 0), (step, body["detail"])
        assert sketch.points[points[2]].y == pytest.approx(25.0, abs=1e-6)
        assert sketch.points[points[1]].x == pytest.approx(sketch.points[points[2]].x, abs=1e-6)
    assert sketch.points[points[2]].x == pytest.approx(55.0, abs=1e-6)


def test_a_consistent_restatement_beside_the_rectangle_tools_centre_is_refused_not_a_conflict():
    """Found by 4a-4c (2): a sketch holding the rectangle tool's centre `AtMidpoint` (outside the residual check's types) read a consistent
    restatement as not converged, so the create made it and the clients took it back with the conflict wording. With the residual check
    gone, "after" answers 5 with nothing moved: refused as a dimension, nothing added, the sketch still at code 0."""
    sketch_id = _new_sketch()
    corners = [client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": x, "y": y}).json()["id"] for x, y in ((0, 0), (40, 0), (40, 25), (0, 25))]
    rectangle = client.post(f"/sketch/sketches/{sketch_id}/rectangles", json={"corner_point_ids": corners}).json()
    assert rectangle["center_point_id"] is not None
    lines = rectangle["line_ids"]
    for a, b, value in ((lines[0], lines[2], 25.0), (lines[1], lines[3], 40.0)):
        assert _post_constraint(sketch_id, {"type": "line_distance", "line1_id": a, "line2_id": b, "distance": value}).status_code == 201
    assert _solve(sketch_id)["result_code"] == 0
    count = len(all_sketches()[sketch_id].constraints)

    diagonal = math.hypot(40.0, 25.0)
    _assert_refused(_post_constraint(sketch_id, {"point_a_id": corners[0], "point_b_id": corners[2], "distance": diagonal}), "dimension")
    assert len(all_sketches()[sketch_id].constraints) == count
    assert _solve(sketch_id)["result_code"] == 0
