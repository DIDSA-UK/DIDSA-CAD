"""A converged solve is `result_code` 0 (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, part 4, the deletion step).

Until part 4 the solver accepted redundant answers (4 / 5, and some 1) through a residual check (`_residual_verified_convergence`) and the
Slot and Ellipse overrides. This file was that check's (`test_residual_verified_convergence.py`); its scenarios are kept, read by the new
rule: what the tools make solves at code 0 (a polygon's across-flats dimension sizes its provisional radius, a horizontal edge turns it,
a slot and a rectangle share a sketch), a wrong value is still not converged, and a restatement made directly on the model (bypassing the
create route, which refuses it: part 4a) is redundant, so it is not converged. The residual check's own unit tests went with it."""

import math

import pytest
from fastapi.testclient import TestClient

from app.main import app
from app.sketch.models import Plane, Sketch
from app.sketch.router import all_sketches
from app.sketch.solver import solve_sketch
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})


def _hexagon(reference_circles: bool = False, sides: int = 6, radius_confirmed: bool = False, start_radius: float = 10.0):
    sketch = Sketch(id="s", plane=Plane.XY)
    center = sketch.add_point(0.0, 0.0)
    first_vertex = sketch.add_point(start_radius, 0.0)
    polygon = sketch.add_polygon(center.id, first_vertex.id, sides, reference_circles=reference_circles)
    sketch.constraints[polygon.radius_constraint_id].provisional = not radius_confirmed
    assert solve_sketch(sketch).result_code == 0
    return sketch, center, polygon


def _radii(sketch, center, polygon):
    return [math.hypot(sketch.points[v].x - center.x, sketch.points[v].y - center.y) for v in polygon.vertex_point_ids]


@pytest.mark.parametrize("reference_circles", [False, True])
def test_polygon_across_flats_sizes_the_provisional_radius_at_code_0(reference_circles):
    """The polygon tool's radius is provisional (a shortcut, not a dimension), so an across-flats dimension is what sizes it: code 0, nothing
    named, every vertex at the radius the dimension implies (drawn at 12, dimensioned for 10)."""
    sketch, center, polygon = _hexagon(reference_circles, start_radius=12.0)
    across_flats = 2 * 10.0 * math.cos(math.pi / 6)
    sketch.add_line_distance_constraint(polygon.line_ids[0], polygon.line_ids[3], across_flats)
    result = solve_sketch(sketch)

    assert result.converged and result.result_code == 0
    assert result.solver_reported_failed_constraint_ids == []
    assert _radii(sketch, center, polygon) == pytest.approx([10.0] * 6, abs=1e-6)


@pytest.mark.parametrize("reference_circles", [False, True])
def test_polygon_across_flats_restating_a_confirmed_radius_is_redundant_and_not_converged(reference_circles):
    """With the radius confirmed, an across-flats dimension at the value it implies restates it: py-slvs answers 5, which is no longer
    converged (the residual check used to accept it). The create route refuses it (next test); made on the model directly it is not
    converged, with the geometry left where it was."""
    sketch, center, polygon = _hexagon(reference_circles, radius_confirmed=True)
    sketch.add_line_distance_constraint(polygon.line_ids[0], polygon.line_ids[3], 2 * 10.0 * math.cos(math.pi / 6))
    result = solve_sketch(sketch)

    assert (result.converged, result.result_code) == (False, 5)
    assert _radii(sketch, center, polygon) == pytest.approx([10.0] * 6, abs=1e-6)


def test_the_create_route_refuses_an_across_flats_dimension_restating_a_confirmed_radius():
    """Part 4a with the deletion: "before" at code 0, "after" at code 5 with nothing moved: refused as a dimension, by py-slvs's rank answer."""
    sketch_id = client.post("/sketch/sketches", json={"plane": "XY"}).json()["id"]
    sketch, _, polygon = _hexagon(radius_confirmed=True)
    sketch.id = sketch_id
    all_sketches()[sketch_id] = sketch
    response = client.post(
        f"/sketch/sketches/{sketch_id}/constraints",
        json={"type": "line_distance", "line1_id": polygon.line_ids[0], "line2_id": polygon.line_ids[3], "distance": 2 * 10.0 * math.cos(math.pi / 6)},
    )
    assert response.status_code == 422
    assert response.json()["detail"]["type"] == "redundant_constraint"
    assert response.json()["detail"]["kind"] == "dimension"


@pytest.mark.parametrize("sides, opposite", [(6, 3), (12, 6)])
def test_polygon_on_the_origin_horizontal_edge_then_across_flats_is_fully_defined_at_code_0(sides, opposite):
    """On-device feedback ("a line to line (across flats) dimension combined with a horizontal constraint on an edge ... is a typical method
    for fully constraining a hex"): centre on the origin, reference circles on, one solve per step as the app does. Each step is code 0, the
    last one fully defines the polygon (DOF 0, exact) and nothing is named."""
    sketch, center, polygon = _hexagon(reference_circles=True, sides=sides, start_radius=11.0)
    sketch.add_coincident_constraint(center.id, sketch.origin_point().id)
    assert solve_sketch(sketch).result_code == 0

    sketch.add_horizontal_constraint(polygon.line_ids[0])
    result = solve_sketch(sketch)
    assert result.converged and result.result_code == 0

    across_flats = 2 * 10.0 * math.cos(math.pi / sides)
    sketch.add_line_distance_constraint(polygon.line_ids[0], polygon.line_ids[opposite], across_flats)
    result = solve_sketch(sketch)

    assert result.converged and result.result_code == 0
    assert result.solver_reported_failed_constraint_ids == []
    assert (result.dof, result.dof_is_lower_bound) == (0, False)
    line0 = sketch.entities[polygon.line_ids[0]]
    assert sketch.points[line0.end_point_id].y == pytest.approx(sketch.points[line0.start_point_id].y, abs=1e-6)
    assert _radii(sketch, sketch.points[center.id], polygon) == pytest.approx([10.0] * sides, abs=1e-6)


def test_a_restating_distance_made_on_the_model_is_not_converged():
    """A second centre Point made coincident with the polygon's (code 0: it only adds a Point and pins it), then a distance from it to a
    vertex at the confirmed radius: that restates the radius. Redundant, so not converged (the residual check used to accept the like)."""
    sketch, center, polygon = _hexagon(radius_confirmed=True)
    duplicate = sketch.add_point(center.x, center.y)
    sketch.add_coincident_constraint(center.id, duplicate.id)
    assert solve_sketch(sketch).result_code == 0
    sketch.add_distance_constraint(duplicate.id, polygon.vertex_point_ids[0], 10.0)
    result = solve_sketch(sketch)

    assert result.converged is False and result.result_code in (4, 5)


def test_polygon_with_reference_circles_across_flats_with_a_wrong_value_is_still_rejected():
    sketch = Sketch(id="s", plane=Plane.XY)
    center = sketch.add_point(0.0, 0.0)
    first_vertex = sketch.add_point(10.0, 0.0)
    polygon = sketch.add_polygon(center.id, first_vertex.id, 6, reference_circles=True)
    sketch.constraints[polygon.radius_constraint_id].provisional = False
    solve_sketch(sketch)

    sketch.add_line_distance_constraint(polygon.line_ids[0], polygon.line_ids[3], 99.0)
    result = solve_sketch(sketch)

    assert not result.converged


def test_polygon_edge_horizontal_constraint_converges_cleanly():
    """On-device feedback: "user places polygon > applies horizontal
    constraint to one side > polygon doesn't fully solve and looks wrong"
    (only fixing itself at some later, unrelated solve).

    Originally root-caused to a *different*, more subtle bug than the
    across-flats LineDistance tests above: py-slvs's own Newton solve used
    to empirically fail to actually rotate a Polygon's own already-
    redundant EqualLength/EqualRadius/Angle chain into a Horizontal-
    satisfying configuration in one pass, and this test used to assert
    that stuck, still-wrong result was at least *honestly* reported as
    `not converged` (see git history for that version) rather than a false
    `converged=True` positive.

    Superseded by the Polygon redesign (see that class's own docstring):
    switching the angle family from edge-to-edge to radial-line-to-radial-
    line (pinning each vertex's own central angle directly, rather than
    only the *average* of each neighbouring arc pair) turned out to fix
    this Newton-convergence-quality issue too, not just the redundancy it
    was actually aimed at - confirmed directly against the real solver:
    the exact same scenario that used to get stuck now converges cleanly,
    genuinely horizontal, `result_code == 0`, in one pass. This test now
    asserts the improved behaviour directly instead of merely the honest
    non-convergence report the old design was stuck with."""
    sketch = Sketch(id="s", plane=Plane.XY)
    center = sketch.add_point(0.0, 0.0)
    first_vertex = sketch.add_point(10.0, 0.0)
    polygon = sketch.add_polygon(center.id, first_vertex.id, 6)
    sketch.constraints[polygon.radius_constraint_id].provisional = False
    solve_sketch(sketch)

    sketch.add_horizontal_constraint(polygon.line_ids[0])
    result = solve_sketch(sketch)

    line0 = sketch.entities[polygon.line_ids[0]]
    point_a = sketch.points[line0.start_point_id]
    point_b = sketch.points[line0.end_point_id]
    assert abs(point_b.y - point_a.y) < 1e-6
    assert result.converged
    assert result.result_code == 0


def test_polygon_across_flats_with_a_wrong_value_is_still_rejected():
    sketch = Sketch(id="s", plane=Plane.XY)
    center = sketch.add_point(0.0, 0.0)
    first_vertex = sketch.add_point(10.0, 0.0)
    polygon = sketch.add_polygon(center.id, first_vertex.id, 6)
    sketch.constraints[polygon.radius_constraint_id].provisional = False
    solve_sketch(sketch)

    sketch.add_line_distance_constraint(polygon.line_ids[0], polygon.line_ids[3], 99.0)
    result = solve_sketch(sketch)

    assert not result.converged
    # A genuine non-convergence must still surface py-slvs's own diagnostic -
    # the fix that clears this list only applies once `converged` is True.
    assert result.solver_reported_failed_constraint_ids


def test_a_fresh_slot_with_its_radius_confirmed_converges_at_code_0():
    """A Slot used to need its own override (its Tangent / Equal Radius set was redundant); since 4d it is an independent set."""
    sketch = Sketch(id="s", plane=Plane.XY)
    center1 = sketch.add_point(0.0, 0.0)
    center2 = sketch.add_point(20.0, 0.0)
    slot = sketch.add_slot(center1.id, center2.id, 5.0)
    sketch.constraints[slot.radius_constraint_id].provisional = False

    result = solve_sketch(sketch)

    assert result.converged


@pytest.mark.parametrize("sides", [8, 9, 10, 11, 12, 16, 20, 24, 32])
@pytest.mark.parametrize("edge_index", [0, 1, 2, 3])
def test_polygon_horizontal_edge_alone_converges_at_every_side_count_and_starting_edge(sides, edge_index):
    """Bug fix (follow-up to the on-device report above, which is
    specifically about a hexagon and was already fixed there): a lone
    Horizontal constraint on one edge of a Polygon with 8 or more sides
    used to fail to converge at all (`result_code` 2, not the ambiguous
    4/5 this module's own residual fallback targets) starting from the
    perfectly-symmetric as-created seed every `add_polygon` caller starts
    from - the shape never rotated at all. Confirmed directly (this
    module's own git history) that neither reference_circles nor an
    origin Coincidence was a contributing factor, and that the minimum
    symmetry-breaking nudge needed to escape the trap only grows with
    side count - probed up to a 20-gon, where even a nudge approaching
    half a vertex's own angular spacing still failed, ruling out any
    single fixed-magnitude nudge as a robust fix.

    Root-caused instead to a pure Newton-seeding gap with a closed-form
    answer: `Sketch._seed_polygon_edge_axis_rotation` (called from
    `add_horizontal_constraint`/`add_vertical_constraint` directly) now
    pre-seeds the Polygon's own vertices at the exact rotation Horizontal/
    Vertical needs before the solve ever runs, rather than leaving Newton
    to search for it - see that method's own doc comment for the full
    derivation. This drives the real end-to-end path (no Points ever set
    directly, unlike the doubly-redundant-case test above), parametrized
    across every side count 8-32 this bug reproduced at and every
    starting edge index, confirming both a clean `result_code == 0` (a
    real convergence, not one the residual fallback needed to rescue) and
    that the shape is genuinely horizontal, not just reported converged."""
    if edge_index >= sides:
        pytest.skip("edge_index only meaningful up to this Polygon's own side count")
    sketch = Sketch(id="s", plane=Plane.XY)
    center = sketch.add_point(0.0, 0.0)
    first_vertex = sketch.add_point(10.0, 0.0)
    polygon = sketch.add_polygon(center.id, first_vertex.id, sides)
    sketch.constraints[polygon.radius_constraint_id].provisional = False
    solve_sketch(sketch)

    sketch.add_horizontal_constraint(polygon.line_ids[edge_index])
    result = solve_sketch(sketch)

    line = sketch.entities[polygon.line_ids[edge_index]]
    point_a = sketch.points[line.start_point_id]
    point_b = sketch.points[line.end_point_id]
    assert result.converged and result.result_code == 0
    assert abs(point_b.y - point_a.y) < 1e-6


def test_polygon_vertical_edge_alone_converges_at_a_high_side_count():
    """[_seed_polygon_edge_axis_rotation]'s own Vertical-targeting branch -
    the sibling test above only ever exercises Horizontal."""
    sketch = Sketch(id="s", plane=Plane.XY)
    center = sketch.add_point(0.0, 0.0)
    first_vertex = sketch.add_point(10.0, 0.0)
    polygon = sketch.add_polygon(center.id, first_vertex.id, 16)
    sketch.constraints[polygon.radius_constraint_id].provisional = False
    solve_sketch(sketch)

    sketch.add_vertical_constraint(polygon.line_ids[0])
    result = solve_sketch(sketch)

    line0 = sketch.entities[polygon.line_ids[0]]
    point_a = sketch.points[line0.start_point_id]
    point_b = sketch.points[line0.end_point_id]
    assert result.converged and result.result_code == 0
    assert abs(point_b.x - point_a.x) < 1e-6


def test_stepped_rectangle_with_horizontal_vertical_and_collinear_converges():
    """Reproduces the reported screenshot's actual shape: a stepped/notched
    profile fully dimensioned with Horizontal/Vertical constraints on every
    edge (a completely ordinary dimensioning practice), plus a Collinear
    constraint tying an extra wall segment onto the same line as one of the
    profile's own edges - genuinely solvable (the Collinear is exactly
    satisfied by construction below), but its mere presence used to
    disqualify the whole Sketch from residual verification."""
    sketch = Sketch(id="s", plane=Plane.XY)
    p0 = sketch.add_point(0.0, 0.0)
    p1 = sketch.add_point(10.0, 0.0)
    p2 = sketch.add_point(10.0, 6.0)
    p3 = sketch.add_point(6.0, 6.0)
    p4 = sketch.add_point(6.0, 10.0)
    p5 = sketch.add_point(0.0, 10.0)

    bottom = sketch.add_line(p0.id, p1.id)
    right_lower = sketch.add_line(p1.id, p2.id)
    step = sketch.add_line(p2.id, p3.id)
    right_upper = sketch.add_line(p3.id, p4.id)
    top = sketch.add_line(p4.id, p5.id)
    left = sketch.add_line(p5.id, p0.id)

    for line in (bottom, top):
        sketch.add_horizontal_constraint(line.id)
    for line in (right_lower, right_upper, left):
        sketch.add_vertical_constraint(line.id)
    sketch.add_horizontal_constraint(step.id)

    sketch.add_distance_constraint(p0.id, p1.id, 10.0)
    sketch.add_distance_constraint(p5.id, p0.id, 10.0)
    sketch.add_distance_constraint(p4.id, p5.id, 6.0)
    sketch.add_distance_constraint(p1.id, p2.id, 6.0)

    # An extra wall segment, unconnected to the profile, deliberately built
    # exactly along the extension of the left edge's own line (x=0) - a
    # real Collinear use case (aligning a separate wall to an existing one)
    # that is exactly satisfied by construction, so the Sketch as a whole
    # must still converge once Collinear no longer disqualifies it.
    extra_a = sketch.add_point(0.0, -5.0)
    extra_b = sketch.add_point(0.0, -15.0)
    extra_wall = sketch.add_line(extra_a.id, extra_b.id)
    sketch.add_collinear_constraint(left.id, extra_wall.id)

    result = solve_sketch(sketch)

    assert result.converged


def test_slot_and_an_axis_aligned_rectangle_in_one_sketch_still_converge():
    """F8 finding (DIDSA-VR, 2026-11-20): a sketch holding a Slot and an axis-aligned Rectangle reported `converged=False` (result_code 5, nothing failed)
    though a Slot alone and a Rectangle alone each solve: the old Slot override needed every constraint to be redundancy-safe, and the Rectangle's
    centre AtMidpointConstraint was not. Since part 4 the Slot's own set is independent, so the pair solves at result_code 0 with no override."""
    for confirmed in (False, True):
        for axis_aligned in (True, False):
            sketch = Sketch(id="s", plane=Plane.XY)
            c1 = sketch.add_point(0.0, 0.0)
            c2 = sketch.add_point(20.0, 0.0)
            slot = sketch.add_slot(c1.id, c2.id, 5.0)
            if confirmed:
                sketch.constraints[slot.radius_constraint_id].provisional = False
            corners = [sketch.add_point(x, y) for x, y in ((40.0, 0.0), (70.0, 0.0), (70.0, 20.0), (40.0, 20.0))]
            sketch.add_rectangle([p.id for p in corners], axis_aligned=axis_aligned)

            result = solve_sketch(sketch)

            assert result.converged, (confirmed, axis_aligned, result.detail)
            assert not result.solver_reported_failed_constraint_ids
