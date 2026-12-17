"""Wires a Sketch's Points + Constraints (Stage 2) to py-slvs (Stage 2a).

Solving is explicit and batched: solve_sketch() is only ever called from
the POST .../solve endpoint, never as a side effect of editing a Point or
adding/removing a Constraint. A Point's x/y at the time solve_sketch() is
called is used as py-slvs's initial guess for that Point.

Over-constrained/unsatisfiable systems are solved anyway, never rejected.
See SolveResult for how non-convergence is reported.
"""

import copy
import math
from dataclasses import dataclass, field

from py_slvs import slvs

from app.sketch.constraints import (
    ArcLengthConstraint,
    Constraint,
    MeasuredDimension,
    DistanceConstraint,
    EqualRadiusConstraint,
    FixedConstraint,
    TangentConstraint,
)
from app.sketch.models import Arc, Circle, Line, Point, Sketch

_RESIDUAL_TOLERANCE = 1e-4
# The least move `constraints_not_holding` counts as a constraint not holding: the scale of 4a's "nothing moved" (`redundancy._MOVED_MM`).
_HOLDS_FLOOR_MM = 1e-3


def angle_outward_ray_signs(
    line1_start: Point, line1_end: Point, line2_start: Point, line2_end: Point
) -> tuple[int, int] | None:
    """For each Line, +1 when its outward ray from the vertex (where the two infinite extensions meet) runs the same way as start to
    end, -1 when it runs the other way. The outward ray points from the vertex towards the Line's own segment (its midpoint) - the
    same rule the clients draw the angle dimension with (`angleRays` in the Flutter client). None for (near-)parallel Lines."""
    d1x, d1y = line1_end.x - line1_start.x, line1_end.y - line1_start.y
    d2x, d2y = line2_end.x - line2_start.x, line2_end.y - line2_start.y
    denom = d1x * d2y - d1y * d2x
    if abs(denom) < 1e-9 * max(1e-12, math.hypot(d1x, d1y) * math.hypot(d2x, d2y)):
        return None
    t = ((line2_start.x - line1_start.x) * d2y - (line2_start.y - line1_start.y) * d2x) / denom
    vx, vy = line1_start.x + t * d1x, line1_start.y + t * d1y

    def sign(start: Point, end: Point, dx: float, dy: float) -> int:
        mid_x, mid_y = (start.x + end.x) / 2 - vx, (start.y + end.y) / 2 - vy
        return 1 if dx * mid_x + dy * mid_y >= 0 else -1

    return sign(line1_start, line1_end, d1x, d1y), sign(line2_start, line2_end, d2x, d2y)


def _dimension_holds(constraint: MeasuredDimension, points: dict[str, Point], tolerance: float) -> bool:
    measured = constraint.measured_value(points)
    if measured is None:
        return False
    if constraint.angular():
        return abs(measured - constraint.value()) <= 1e-2
    return abs(measured - constraint.value()) <= tolerance


def _measured_dimensions_hold(sketch: Sketch) -> bool:
    """Every part D dimension measures its own value on the solved Points (see `MeasuredDimension`). False also when the solve put a
    helper point on the other side (a minimum distance solved as the maximum measures wrong here)."""
    dimensions = [c for c in sketch.constraints.values() if isinstance(c, MeasuredDimension)]
    if not dimensions:
        return True
    xs = [p.x for p in sketch.points.values()]
    ys = [p.y for p in sketch.points.values()]
    tolerance = max(math.hypot(max(xs) - min(xs), max(ys) - min(ys)) * _RESIDUAL_TOLERANCE, 1e-6)
    return all(_dimension_holds(c, sketch.points, tolerance) for c in dimensions)


def arc_entity_replaced_constraint_ids(sketch: Sketch) -> frozenset[str]:
    """The constraints the solver leaves out because a py-slvs ArcOfCircle entity already states them: for each Arc carrying an
    ArcLengthConstraint, the Arc's own end-radius EqualRadiusConstraint (end on the start's circle). Sending both makes the system
    redundant (py-slvs result 5). Only an EqualRadius that ties exactly this Arc's end to its start about its centre is left out."""
    arc_points = {
        (c.center_point_id, c.start_point_id, c.end_point_id) for c in sketch.constraints.values() if isinstance(c, ArcLengthConstraint)
    }
    if not arc_points:
        return frozenset()
    replaced: set[str] = set()
    for entity in sketch.entities.values():
        if not isinstance(entity, Arc) or (entity.center_point_id, entity.start_point_id, entity.end_point_id) not in arc_points:
            continue
        own = sketch.constraints.get(entity.end_radius_constraint_id)
        if (
            isinstance(own, EqualRadiusConstraint)
            and own.center1_point_id == own.center2_point_id == entity.center_point_id
            and {own.radius1_point_id, own.radius2_point_id} == {entity.start_point_id, entity.end_point_id}
        ):
            replaced.add(own.id)
    return frozenset(replaced)


def _solver_constraints(sketch: Sketch):
    """The constraints sent to py-slvs: all but the provisional dimensions (see `DistanceConstraint.provisional`) and those a solver
    entity already states (`arc_entity_replaced_constraint_ids`), then one `OffsetGroupSolverForm` per whole linked offset group (W1)."""
    groups = [OffsetGroupSolverForm(sketch, group) for group in sketch.live_offset_groups()]
    replaced = arc_entity_replaced_constraint_ids(sketch) | {cid for form in groups for cid in form.replaced_constraint_ids}
    for constraint in sketch.constraints.values():
        if isinstance(constraint, DistanceConstraint) and constraint.provisional:
            continue
        if constraint.id in replaced:
            continue
        yield _solver_form(sketch, constraint)
    yield from groups


class OffsetGroupSolverForm:
    """A linked offset group (`SketchOffsetGroup`, bug report 2026-12-16 W1) as py-slvs is given it: the group's equations, built at solve time
    from the record, never stored as constraints, so the group has exactly one value (`distance`). It stands where a constraint stands in
    `_build_system` (an `id`, `point_ids`, `add_to_solver`), so the freedom analysis, the failed-list narrowing and the DOF count all see it as
    one more dimension. Per member, with `sd = side * distance` its own signed offset:

    - **Line:** each end Point at `point_line_distance = sd` from the source Line (py-slvs's sign: `-sd`, see `_signed_point_line_distance`).
      Both ends together imply parallel, so no Parallel is added. A free end (no other member meets it) also sits at the foot of the source
      end: no distance along the source Line between the two (`_PySlvsBuilder.foot_on_line`). The plan asked for a Perpendicular between the
      source Line and a solver-only segment from the source end to the offset end; py-slvs did not converge on that one (code 2 on an L whose
      end was pulled 5 mm along its own direction, even with the source held), while this states the same foot and does.
    - **Arc / Circle:** the centre Point is the source's own (shared when the offset was made). Radius: `r_off = r_src + sd`, one equation
      (`_PySlvsBuilder.concentric_radius_offset`), stated at the Arc's start / the Circle's radius Point; the Arc's own end-radius
      EqualRadius carries it to the end. A free Arc end sits on the ray from the centre through the source's matching end (`point_on_line`).
    - **A corner two members share:** held by the two members' own equations (two Line distances, a Line distance and a radius, two radii).
      Where they meet smoothly (`SketchOffsetGroup.tangent_point_ids`) those cross at a touch, not a crossing, which py-slvs reports as
      redundant; there one member places the corner as a free end would (an Arc's ray, preferred; else the first Line's foot) and
      the other states nothing there (a Line drops that end's distance; an Arc drops its radius equation, which the corner then implies).
      Smooth corners between Arcs are walked in order (`_plan`): along a path every Arc but the first gives its radius up once. Around a
      closed loop made only of smoothly joined Arcs (a four-centre oval) every Arc would give it up and the Arcs' own end-radius ties would
      be one too many (py-slvs result 5): the first Arc states its radius again at the corner that closes the loop, and its own stored
      end-radius EqualRadius is left out of the solve (`replaced_constraint_ids`, as `arc_entity_replaced_constraint_ids` does), since the
      loop implies it.
    """

    type = "offset_group"

    def __init__(self, sketch: Sketch, group):
        self.id = group.id
        self._sketch = sketch
        self._group = group
        self._plan()

    def point_ids(self) -> list[str]:
        ids: list[str] = []
        for entity_id in [*self._group.source_entity_ids, *self._group.offset_entity_ids]:
            entity = self._sketch.entities[entity_id]
            if isinstance(entity, Line):
                own = (entity.start_point_id, entity.end_point_id)
            elif isinstance(entity, Arc):
                own = (entity.center_point_id, entity.start_point_id, entity.end_point_id)
            else:  # Circle
                own = (entity.center_point_id, entity.radius_point_id)
            for point_id in own:
                if point_id not in ids:
                    ids.append(point_id)
        return ids

    def _plan(self) -> None:
        """Which member places each end Point, and what the other members leave out there (see the class docstring)."""
        sketch, group = self._sketch, self._group
        offsets = [sketch.entities[entity_id] for entity_id in group.offset_entity_ids]
        sources = [sketch.entities[entity_id] for entity_id in group.source_entity_ids]
        smooth = set(group.tangent_point_ids)
        self.free_ends: set[tuple[int, str]] = set()  # (member, "start" | "end"): placed as a free end
        self.skip_line_distance: set[tuple[int, str]] = set()
        skip_radius: set[int] = set()
        # member -> (source rim Point, member rim Point) its radius equation is stated at: an Arc's start unless a closing corner moves it.
        radius_at: dict[int, tuple[str, str]] = {}
        self.replaced_constraint_ids: set[str] = set()
        # Smooth corners between two Arcs: edges of a graph whose nodes are the Arcs (each Arc has two ends, so its parts are paths or loops).
        arc_corners: dict[int, list[tuple[str, tuple[int, str, str], tuple[int, str, str]]]] = {}
        for point_id, ends in sketch.offset_group_corners(group).items():
            if len(ends) == 1:
                index, which, _ = ends[0]
                self.free_ends.add((index, which))
                continue
            if len(ends) != 2 or point_id not in smooth:
                continue  # a corner both members' own equations hold
            (index_a, which_a, _), (index_b, which_b, _) = ends
            a_is_arc, b_is_arc = isinstance(offsets[index_a], Arc), isinstance(offsets[index_b], Arc)
            if a_is_arc and b_is_arc:
                corner = (point_id, ends[0], ends[1])
                arc_corners.setdefault(index_a, []).append(corner)
                arc_corners.setdefault(index_b, []).append(corner)
            elif a_is_arc or b_is_arc:
                arc_end = (index_a, which_a) if a_is_arc else (index_b, which_b)
                line_end = (index_b, which_b) if a_is_arc else (index_a, which_a)
                self.free_ends.add(arc_end)
                self.skip_line_distance.add(line_end)
            else:
                self.free_ends.add((index_a, which_a))
                self.skip_line_distance.add((index_b, which_b))

        # Two Arcs at a smooth corner: one places the corner on its ray (it drives), the other gives its radius equation up (the corner
        # implies it). Walking each path from one end, every Arc but the first gives it up once. Walking a loop from one Arc, every Arc gives
        # it up once, so the first states it again at the corner that closes the loop and its own end-radius tie is left out.
        done: set[str] = set()
        for start in sorted(arc_corners):
            if any(corner[0] in done for corner in arc_corners[start]):
                continue  # already walked from another Arc of this part
            # A path is walked from an Arc with one smooth corner (a loop has none: it is walked from `start`); find this part's Arcs first.
            seen_nodes, frontier = {start}, [start]
            while frontier:
                current = frontier.pop()
                for point_id, end_a, end_b in arc_corners[current]:
                    other = end_b[0] if end_a[0] == current else end_a[0]
                    if other not in seen_nodes:
                        seen_nodes.add(other)
                        frontier.append(other)
            path_ends = [index for index in sorted(seen_nodes) if len(arc_corners[index]) == 1]
            node = path_ends[0] if path_ends else start
            first = node
            while True:
                step = next((corner for corner in arc_corners[node] if corner[0] not in done), None)
                if step is None:
                    break
                point_id, end_a, end_b = step
                done.add(point_id)
                (driver_end, other_end) = (end_a, end_b) if end_a[0] == node else (end_b, end_a)
                self.free_ends.add((driver_end[0], driver_end[1]))
                if other_end[0] == first:
                    # The corner that closes a loop: the first Arc states its radius here; its own end-radius tie is implied by the loop.
                    radius_at[first] = (other_end[2], point_id)
                    own = sketch.constraints.get(offsets[first].end_radius_constraint_id)
                    if own is not None:
                        self.replaced_constraint_ids.add(own.id)
                    break
                skip_radius.add(other_end[0])
                node = other_end[0]

        self.radius_at: dict[int, tuple[str, str]] = {}
        for index, (source, offset) in enumerate(zip(sources, offsets)):
            if isinstance(offset, Arc) and index not in skip_radius:
                self.radius_at[index] = radius_at.get(index, (source.start_point_id, offset.start_point_id))
            elif isinstance(offset, Circle):
                self.radius_at[index] = (source.radius_point_id, offset.radius_point_id)

    def add_to_solver(self, builder: "_PySlvsBuilder") -> int | None:
        sketch, group = self._sketch, self._group
        sources = [sketch.entities[entity_id] for entity_id in group.source_entity_ids]
        offsets = [sketch.entities[entity_id] for entity_id in group.offset_entity_ids]
        free_ends, skip_line_distance = self.free_ends, self.skip_line_distance

        first_handle: int | None = None

        def keep(handle: int) -> None:
            nonlocal first_handle
            if first_handle is None:
                first_handle = handle

        for index, (source, offset) in enumerate(zip(sources, offsets)):
            signed = group.member_distance(index)
            if isinstance(offset, Line):
                source_line = builder.line_segment(builder.point2d(source.start_point_id), builder.point2d(source.end_point_id))
                for which, offset_end, source_end in (
                    ("start", offset.start_point_id, source.start_point_id),
                    ("end", offset.end_point_id, source.end_point_id),
                ):
                    if (index, which) not in skip_line_distance:
                        # py-slvs puts a Point at value v on the right of start-to-end; a positive offset is to the left.
                        keep(builder.point_line_distance(builder.point2d(offset_end), source_line, -signed))
                    if (index, which) in free_ends:
                        keep(builder.foot_on_line(source_end, offset_end, source_line))
            elif isinstance(offset, Arc):
                if index in self.radius_at:
                    source_rim, offset_rim = self.radius_at[index]
                    keep(builder.concentric_radius_offset(source.center_point_id, source_rim, offset_rim, signed))
                for which, offset_end, source_end in (
                    ("start", offset.start_point_id, source.start_point_id),
                    ("end", offset.end_point_id, source.end_point_id),
                ):
                    if (index, which) in free_ends:
                        ray = builder.line_segment(builder.point2d(source.center_point_id), builder.point2d(source_end))
                        keep(builder.point_on_line(builder.point2d(offset_end), ray))
            else:  # Circle
                source_rim, offset_rim = self.radius_at[index]
                keep(builder.concentric_radius_offset(source.center_point_id, source_rim, offset_rim, signed))
        return first_handle


def _solver_form(sketch: Sketch, constraint: Constraint) -> Constraint:
    """`constraint` as py-slvs is given it: a Tangent whose Line ends on its curve's rim is stated at that Point (`Sketch.tangent_solver_form`)."""
    if isinstance(constraint, TangentConstraint):
        return sketch.tangent_solver_form(constraint)
    return constraint


# Group 1 holds the fixed workplane (origin + normal); group 2 holds every
# Point/Constraint being solved. There is no need for finer-grained groups
# at this stage - the whole Sketch is solved as one batch.
_FIXED_GROUP = 1
_SOLVE_GROUP = 2


@dataclass
class SolveResult:
    """Outcome of solving one Sketch's constraints.

    `blamed_constraint_ids` is a *convention*, not a diagnosis: it names the
    most-recently-added constraint when the system fails to fully converge,
    on the simple heuristic that the last constraint added is the most
    likely culprit. py-slvs itself cannot attribute non-convergence to a
    single constraint - see `solver_reported_failed_constraint_ids` below,
    which is its own (real, but coarse) diagnostic, kept clearly separate
    from the convention. It's a list (not a single optional id) so a future
    subset-removal diagnosis (retrying with one constraint removed at a
    time) can populate it with more than one id without changing this
    shape.

    `solver_reported_failed_constraint_ids` is py-slvs's own `Failed` list,
    translated from its internal handles back to our Constraint ids.
    Empirically (see backend/tests/test_stage2b_solver_integration.py),
    py-slvs reports *every* constraint in an inconsistent system here, not
    a single root cause - it's surfaced for transparency, not used for
    blame.

    `result_code` is the raw return value of System.solve() (0 = success).

    `dof`, `dof_is_lower_bound` and `free_point_ids` describe the sketch's
    freedom with only its structural pins (the origin, external references,
    Fixed points; never the drag anchors of this solve). On a converged
    solve with the analysis on (`solve_sketch(freedom=True)`, the default)
    they come from `freedom.analyse_freedom`: `dof` is the exact count
    (`dof_is_lower_bound` False) unless the analysis hit its probe cap or
    could not decide, when `dof` is at least that and `dof_is_lower_bound`
    is True; `free_point_ids` names every Point that can still move. With
    the analysis off, or on a solve that did not converge, `dof` is
    py-slvs's raw `System.Dof`, with the drag anchors pinned if the solve
    kept them, and `dof_is_lower_bound` is True unless that count is exact:
    code 0 (no redundant equation), converged, and no drag anchor kept on
    a Point the sketch does not already pin.
    `free_point_ids` is then None (off: not computed) or every unpinned
    Point (not converged: nothing is known to be fixed).
    """

    converged: bool
    dof: int
    result_code: int
    blamed_constraint_ids: list[str] = field(default_factory=list)
    solver_reported_failed_constraint_ids: list[str] = field(default_factory=list)
    detail: str = ""
    dof_is_lower_bound: bool = False
    free_point_ids: list[str] | None = None


class _PySlvsBuilder:
    """Adapts a Sketch's Points to py-slvs handles, creating each Point's
    py-slvs entity lazily (on first reference by a Constraint) using that
    Point's current x/y as the initial guess."""

    def __init__(
        self,
        system: "slvs.System",
        workplane: int,
        points: dict[str, Point],
        origin_point_ids: frozenset[str] = frozenset(),
        anchor_point_ids: frozenset[str] = frozenset(),
    ):
        self._system = system
        self._workplane = workplane
        self._points = points
        self._point_handles: dict[str, int] = {}
        self._line_handles: dict[tuple[int, int], int] = {}
        self._cubic_handles: dict[tuple[int, int, int, int], int] = {}
        self._horizontal_ref_line: int | None = None
        self._arc_handles: dict[tuple[int, int, int], int] = {}
        self._vertical_ref_line: int | None = None
        # The Sketch's origin Point (see Sketch.origin_point) is real,
        # addressable geometry - snappable and referenceable like any other
        # Point - but must never drift under the solver. Adding it (and only
        # it) to the fixed group rather than the solve group achieves this
        # the same way the workplane's own origin/normal are fixed: a point
        # added to a group never passed to system.solve(group=...) keeps
        # whatever initial value it was given. Since docs/origin-scope.md section 5 (O2) the origin sits at the part origin projected onto
        # the plane, and the world axis Lines' tips are pinned with it: `origin_point_ids` is `Sketch.origin_geometry_point_ids`.
        self._origin_point_ids = origin_point_ids
        # Stage: drag-solve semantics ("dragged Point stays put, others move
        # to accommodate"). A Point the client just dragged (or, for a
        # dragged Line, both its endpoints) is pinned into the fixed group
        # for this one solve call the same way the origin always is - not
        # persisted anywhere, just a per-call hint. A Constraint tying an
        # anchored Point to a *free* Point (e.g. a fixed-length dimension)
        # still converges normally - the free Point simply moves to satisfy
        # it. It's a Constraint tying an anchored Point to *another already-
        # fixed* position (the origin, or a second anchored Point) that
        # can't converge, since neither side is free to move to match the
        # other - see `solve_sketch`'s retry-without-anchors fallback for
        # how that case is resolved rather than left stuck.
        self._anchor_point_ids = anchor_point_ids
        # The free Points the Constraint being added touches, while `_solve_sketch_once` records them (see `record_points`).
        self._touched: set[str] | None = None
        # Points `fix_point` has pinned with `where_dragged` in this system.
        self._fixed_point_ids: set[str] = set()
        # Constraints `_build_system` left out because every Point they name is pinned (plan 4e; see `pinned_point_ids`).
        self.pinned_constraint_ids: list[str] = []

    def record_points(self) -> None:
        """Start collecting the free Points the next Constraint's `add_to_solver` touches (`recorded_points` ends it). Pinned
        Points (the origin, anchors) are left out: their params never move, so two Constraints that meet only there cannot
        affect each other, which is what `_independent_constraint_groups` relies on."""
        self._touched = set()

    def recorded_points(self) -> set[str]:
        touched, self._touched = self._touched or set(), None
        return touched

    def point2d(self, point_id: str) -> int:
        if self._touched is not None and point_id not in self._origin_point_ids and point_id not in self._anchor_point_ids:
            self._touched.add(point_id)
        if point_id not in self._point_handles:
            point = self._points[point_id]
            is_pinned = point_id in self._origin_point_ids or point_id in self._anchor_point_ids
            group = _FIXED_GROUP if is_pinned else _SOLVE_GROUP
            pu = self._system.addParamV(point.x, group=group)
            pv = self._system.addParamV(point.y, group=group)
            self._point_handles[point_id] = self._system.addPoint2d(
                self._workplane, pu, pv, group=group
            )
        return self._point_handles[point_id]

    def ephemeral_point2d(self, seed_from_point_id: str) -> int:
        # Deliberately not cached/memoized in self._point_handles (unlike
        # point2d) - every call gets a genuinely fresh py-slvs point, always
        # in the free-to-move solve group regardless of whether the seed
        # Point itself happens to be pinned, since an ephemeral point's own
        # position is never meant to be pinned to anything - only the seed
        # *value* is borrowed, not the seed Point's own pinned-ness.
        seed = self._points[seed_from_point_id]
        return self.ephemeral_point2d_at(seed.x, seed.y)

    def ephemeral_point2d_at(self, x: float, y: float) -> int:
        # [ephemeral_point2d]'s own raw-coordinate sibling, for a Constraint
        # that needs to seed its own scratch geometry at a *derived*
        # position (e.g. PointOnEllipseConstraint's trammel auxiliary
        # points, seeded at a computed trammel-rod position rather than any
        # single existing Point's own literal position) instead of directly
        # borrowing an existing Point's value.
        pu = self._system.addParamV(x, group=_SOLVE_GROUP)
        pv = self._system.addParamV(y, group=_SOLVE_GROUP)
        return self._system.addPoint2d(self._workplane, pu, pv, group=_SOLVE_GROUP)

    def seed_xy(self, point_id: str) -> tuple[float, float]:
        # The *current* (pre-solve) raw position backing `point_id` - for a
        # Constraint that needs to compute a derived initial guess for its
        # own scratch geometry (see [ephemeral_point2d_at]) from more than
        # one existing Point's position at once, the same raw values
        # [point2d]/[ephemeral_point2d] already read internally, exposed
        # here since a Constraint's own `add_to_solver` lives in a
        # different module and has no other way to reach them.
        point = self._points[point_id]
        return (point.x, point.y)

    def distance(self, point_a_handle: int, point_b_handle: int, value: float) -> int:
        return self._system.addPointsDistance(
            value, point_a_handle, point_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def _fixed_ref_point(self, u: float, v: float) -> int:
        pu = self._system.addParamV(u, group=_FIXED_GROUP)
        pv = self._system.addParamV(v, group=_FIXED_GROUP)
        return self._system.addPoint2d(self._workplane, pu, pv, group=_FIXED_GROUP)

    def _horizontal_ref_line_handle(self) -> int:
        """A fixed (never solved) line from (0, 0) to (1, 0) in workplane
        coordinates, used only as a direction reference for
        horizontal_distance below. py-slvs 1.0.6 has no
        addPointsHorizDistance/addPointsVertDistance primitive - the
        documented way to pin only one axis of separation between two
        points is addPointsProjectDistance (SLVS_C_PROJ_PT_DISTANCE)
        against a reference line in the desired direction. Lazily created
        and cached so at most one such line exists per solve, regardless of
        how many horizontal DistanceConstraints reference it."""
        if self._horizontal_ref_line is None:
            p0 = self._fixed_ref_point(0.0, 0.0)
            p1 = self._fixed_ref_point(1.0, 0.0)
            self._horizontal_ref_line = self._system.addLineSegment(p0, p1, group=_FIXED_GROUP)
        return self._horizontal_ref_line

    def _vertical_ref_line_handle(self) -> int:
        """Same as `_horizontal_ref_line_handle`, but a (0, 0)-(0, 1)
        reference line for vertical_distance."""
        if self._vertical_ref_line is None:
            p0 = self._fixed_ref_point(0.0, 0.0)
            p1 = self._fixed_ref_point(0.0, 1.0)
            self._vertical_ref_line = self._system.addLineSegment(p0, p1, group=_FIXED_GROUP)
        return self._vertical_ref_line

    def horizontal_distance(self, point_a_id: str, point_b_id: str, value: float) -> int:
        return self._project_distance(point_a_id, point_b_id, value, "x", self._horizontal_ref_line_handle())

    def vertical_distance(self, point_a_id: str, point_b_id: str, value: float) -> int:
        return self._project_distance(point_a_id, point_b_id, value, "y", self._vertical_ref_line_handle())

    def _project_distance(
        self, point_a_id: str, point_b_id: str, value: float, axis: str, ref_line_handle: int
    ) -> int:
        # Bug-fix round (on-device feedback, Phase 4.3): confirmed
        # empirically against the installed py-slvs build -
        # `addPointsProjectDistance` is a genuinely *signed* constraint,
        # not the unsigned magnitude `horizontal_distance`/`vertical_
        # distance`'s own doc comments used to assume (that assumption was
        # copied from `_fix_circle_cardinal_point_signs`'s finding, which
        # only holds there because it always uses a *zero* value - sign is
        # meaningless for `-0.0 == 0.0`). Confirmed via direct experiment:
        # for a positive `value`, `addPointsProjectDistance(value, a, b,
        # ref_line)` deterministically solves `proj(b - a) == -value`,
        # regardless of either Point's initial position (this is not a
        # Newton-branch-selection ambiguity - re-seeding the free Point's
        # initial guess, including seeding it exactly at the "expected"
        # answer, made no difference at all).
        #
        # Rather than hardcode a fixed sign convention (which would just
        # move the "which side does it land on" surprise from "always
        # wrong" to "deterministic but arbitrary, and still wrong half the
        # time depending on tap order" - confirmed by testing both), this
        # chooses the sign that preserves whichever side point_b *already*
        # sits on relative to point_a along this axis, before the solve -
        # the same "nudge the value, don't teleport the geometry" behaviour
        # a CAD user expects when refining a dimension, and the same
        # left-alone-if-already-satisfied default a Newton solver would
        # give if this primitive weren't seed-independent. Defaults to the
        # positive side only when the two Points start out exactly level
        # (or plumb) with each other, i.e. there is no existing side to
        # preserve.
        point_a = self._points[point_a_id]
        point_b = self._points[point_b_id]
        current_separation = getattr(point_b, axis) - getattr(point_a, axis)
        signed_value = -abs(value) if current_separation < 0 else abs(value)
        point_a_handle = self.point2d(point_a_id)
        point_b_handle = self.point2d(point_b_id)
        return self._system.addPointsProjectDistance(
            -signed_value, point_a_handle, point_b_handle, ref_line_handle, group=_SOLVE_GROUP
        )

    def vertical(self, point_a_handle: int, point_b_handle: int) -> int:
        return self._system.addPointsVertical(
            point_a_handle, point_b_handle, self._workplane, group=_SOLVE_GROUP
        )

    def horizontal(self, point_a_handle: int, point_b_handle: int) -> int:
        return self._system.addPointsHorizontal(
            point_a_handle, point_b_handle, self._workplane, group=_SOLVE_GROUP
        )

    def line_segment(self, point_a_handle: int, point_b_handle: int) -> int:
        key = (point_a_handle, point_b_handle)
        if key not in self._line_handles:
            self._line_handles[key] = self._system.addLineSegment(
                point_a_handle, point_b_handle, group=_SOLVE_GROUP
            )
        return self._line_handles[key]

    def cubic(
        self, p0_handle: int, p1_handle: int, p2_handle: int, p3_handle: int
    ) -> int:
        key = (p0_handle, p1_handle, p2_handle, p3_handle)
        if key not in self._cubic_handles:
            self._cubic_handles[key] = self._system.addCubic(
                self._workplane, p0_handle, p1_handle, p2_handle, p3_handle, group=_SOLVE_GROUP
            )
        return self._cubic_handles[key]

    def curves_tangent(
        self, at_end1: bool, at_end2: bool, curve1_handle: int, curve2_handle: int
    ) -> int:
        return self._system.addCurvesTangent(
            at_end1, at_end2, curve1_handle, curve2_handle, self._workplane, group=_SOLVE_GROUP
        )

    def angle(
        self,
        line_a_handle: int,
        line_b_handle: int,
        degrees: float,
        line_a_start_id: str,
        line_a_end_id: str,
        line_b_start_id: str,
        line_b_end_id: str,
        quadrant: int | None = None,
    ) -> int:
        supplement = self._angle_needs_supplement(
            degrees, line_a_start_id, line_a_end_id, line_b_start_id, line_b_end_id, quadrant
        )
        return self._system.addAngle(
            degrees, supplement, line_a_handle, line_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def _angle_needs_supplement(
        self,
        degrees: float,
        line_a_start_id: str,
        line_a_end_id: str,
        line_b_start_id: str,
        line_b_end_id: str,
        quadrant: int | None = None,
    ) -> bool:
        """py-slvs's addAngle takes a `supplement` flag choosing between
        constraining the angle to `degrees` or to its supplement
        (180 - degrees) - confirmed by direct experiment against the
        installed py-slvs build that this is a genuine, un-auto-resolved
        ambiguity (unlike the ordinary +/- sign of an angle/distance, which
        Newton's method already picks correctly to match whichever side the
        seed geometry is already on, from any seed, however far off).
        Always passing `False` here meant a Sketch already sitting near the
        *supplementary* configuration (e.g. one interior angle of a Polygon,
        mid-drag, while its neighbours hold the primary angle) would be
        forced to snap the ~135 degrees it already had to 45 - reported
        on-device as a dimension "flipping polarity" and, for a Polygon
        specifically, breaking its regular shape.

        Chooses whichever of `degrees`/`180 - degrees` is closer to the
        Lines' currently *measured* angle (the same "preserve what's
        already true" principle `_project_distance` below already uses for
        horizontal_distance/vertical_distance's sign) - a no-op returning
        False when either Line has zero current length, since there is no
        current angle to preserve in that case.

        With an explicit `quadrant` (`AngleConstraint.quadrant`) the choice is not a guess: the value is the angle between the two
        outward rays from the vertex, each flipped as the quadrant says, so the supplement is needed exactly when those rays and the
        Lines' own start-to-end directions disagree in sign an odd number of times. Parallel Lines (no vertex) fall back to the
        nearest rule."""
        a_start, a_end = self._points[line_a_start_id], self._points[line_a_end_id]
        b_start, b_end = self._points[line_b_start_id], self._points[line_b_end_id]
        a_dx, a_dy = a_end.x - a_start.x, a_end.y - a_start.y
        b_dx, b_dy = b_end.x - b_start.x, b_end.y - b_start.y
        a_len = math.hypot(a_dx, a_dy)
        b_len = math.hypot(b_dx, b_dy)
        if a_len == 0 or b_len == 0:
            return False
        if quadrant is not None:
            signs = angle_outward_ray_signs(a_start, a_end, b_start, b_end)
            if signs is not None:
                sign_a, sign_b = signs
                flip_a = -1 if quadrant & 1 else 1
                flip_b = -1 if quadrant & 2 else 1
                return sign_a * sign_b * flip_a * flip_b < 0
        cos_theta = max(-1.0, min(1.0, (a_dx * b_dx + a_dy * b_dy) / (a_len * b_len)))
        current_angle = math.degrees(math.acos(cos_theta))
        return abs((180.0 - degrees) - current_angle) < abs(degrees - current_angle)

    def coincident(self, point_a_handle: int, point_b_handle: int) -> int:
        return self._system.addPointsCoincident(
            point_a_handle, point_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def parallel(self, line_a_handle: int, line_b_handle: int) -> int:
        return self._system.addParallel(
            line_a_handle, line_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def perpendicular(self, line_a_handle: int, line_b_handle: int) -> int:
        return self._system.addPerpendicular(
            line_a_handle, line_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def equal_length(self, line_a_handle: int, line_b_handle: int) -> int:
        return self._system.addEqualLength(
            line_a_handle, line_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def equal_length_point_line_distance(
        self, point_handle: int, radius_line_handle: int, tangent_line_handle: int
    ) -> int:
        return self._system.addEqualLengthPointLineDistance(
            point_handle, radius_line_handle, tangent_line_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def point_on_line(self, point_handle: int, line_handle: int) -> int:
        return self._system.addPointOnLine(
            point_handle, line_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def point_line_distance(self, point_handle: int, line_handle: int, value: float) -> int:
        return self._system.addPointLineDistance(
            value, point_handle, line_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def at_midpoint(self, point_handle: int, line_handle: int) -> int:
        return self._system.addMidPoint(
            point_handle, line_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def arc_of_circle(self, center_handle: int, start_handle: int, end_handle: int) -> int:
        key = (center_handle, start_handle, end_handle)
        if key not in self._arc_handles:
            self._arc_handles[key] = self._system.addArcOfCircle(
                self._workplane, center_handle, start_handle, end_handle, group=_SOLVE_GROUP
            )
        return self._arc_handles[key]

    def horizontal_angle(self, line_start_id: str, line_end_id: str, degrees: float, quadrant: int | None) -> int:
        start, end = self._points[line_start_id], self._points[line_end_id]
        dx, dy = end.x - start.x, end.y - start.y
        if quadrant is not None:
            # The Line's own direction is start to end and the reference runs +x; each flipped ray turns the angle into its supplement.
            supplement = bool(quadrant & 1) != bool(quadrant & 2)
        else:
            length = math.hypot(dx, dy)
            current = math.degrees(math.acos(max(-1.0, min(1.0, dx / length)))) if length > 0 else degrees
            supplement = abs((180.0 - degrees) - current) < abs(degrees - current)
        line = self.line_segment(self.point2d(line_start_id), self.point2d(line_end_id))
        return self._system.addAngle(
            degrees, supplement, self._horizontal_ref_line_handle(), line, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def point_angle(self, vertex_id: str, point1_id: str, point2_id: str, degrees: float, quadrant: int | None) -> int:
        v, a, b = self._points[vertex_id], self._points[point1_id], self._points[point2_id]
        if quadrant is not None:
            # The segments run from the vertex, so they are the rays themselves: one flipped ray makes it the supplement.
            supplement = bool(quadrant & 1) != bool(quadrant & 2)
        else:
            ax, ay, bx, by = a.x - v.x, a.y - v.y, b.x - v.x, b.y - v.y
            na, nb = math.hypot(ax, ay), math.hypot(bx, by)
            if na > 0 and nb > 0:
                current = math.degrees(math.acos(max(-1.0, min(1.0, (ax * bx + ay * by) / (na * nb)))))
                supplement = abs((180.0 - degrees) - current) < abs(degrees - current)
            else:
                supplement = False
        vertex = self.point2d(vertex_id)
        line1 = self.line_segment(vertex, self.point2d(point1_id))
        line2 = self.line_segment(vertex, self.point2d(point2_id))
        return self._system.addAngle(degrees, supplement, line1, line2, wrkpln=self._workplane, group=_SOLVE_GROUP)

    def _point_on_circle_helper(self, center_id: str, radius_point_id: str, through_id: str, toward: float) -> int:
        """A solver-only point H on the line through `center_id` and `through_id`, at the circle's radius from the centre: two
        equations for its two unknowns. Seeded at centre + toward * radius along centre-to-`through` (toward +1: on `through`'s side,
        -1: the far side), which is the solution on that side when the shape is already right."""
        cx, cy = self.seed_xy(center_id)
        tx, ty = self.seed_xy(through_id)
        rx, ry = self.seed_xy(radius_point_id)
        radius = math.hypot(rx - cx, ry - cy)
        d = math.hypot(tx - cx, ty - cy)
        ux, uy = ((tx - cx) / d, (ty - cy) / d) if d > 1e-12 else (1.0, 0.0)
        helper = self.ephemeral_point2d_at(cx + toward * radius * ux, cy + toward * radius * uy)
        center = self.point2d(center_id)
        self.point_on_line(helper, self.line_segment(center, self.point2d(through_id)))
        self.equal_length(self.line_segment(center, helper), self.line_segment(center, self.point2d(radius_point_id)))
        return helper

    def point_circle_distance(self, point_id: str, center_id: str, radius_point_id: str, value: float, side: str) -> int:
        helper = self._point_on_circle_helper(center_id, radius_point_id, point_id, 1.0 if side == "min" else -1.0)
        return self.distance(self.point2d(point_id), helper, value)

    def circle_circle_distance(
        self, center1_id: str, radius1_id: str, center2_id: str, radius2_id: str, value: float, side: str
    ) -> int:
        toward = 1.0 if side == "min" else -1.0
        helper1 = self._point_on_circle_helper(center1_id, radius1_id, center2_id, toward)
        helper2 = self._point_on_circle_helper(center2_id, radius2_id, center1_id, toward)
        return self.distance(helper1, helper2, value)

    def line_circle_distance(
        self, line_start_id: str, line_end_id: str, center_id: str, radius_point_id: str, value: float, side: str
    ) -> int:
        sx, sy = self.seed_xy(line_start_id)
        ex, ey = self.seed_xy(line_end_id)
        cx, cy = self.seed_xy(center_id)
        rx, ry = self.seed_xy(radius_point_id)
        dx, dy = ex - sx, ey - sy
        length = math.hypot(dx, dy) or 1.0
        # The centre's signed distance from the line, in `point_line_distance`'s own convention ((p - s) x (e - s) / |e - s|).
        signed = ((cx - sx) * dy - (cy - sy) * dx) / length
        side_sign = -1.0 if signed < 0 else 1.0
        # Unit normal from the centre towards the line: the signed distance falls along (dy, -dx) / length.
        nx, ny = -side_sign * dy / length, side_sign * dx / length
        toward = 1.0 if side == "min" else -1.0
        radius = math.hypot(rx - cx, ry - cy)
        helper = self.ephemeral_point2d_at(cx + toward * radius * nx, cy + toward * radius * ny)
        center = self.point2d(center_id)
        line = self.line_segment(self.point2d(line_start_id), self.point2d(line_end_id))
        self.perpendicular(self.line_segment(center, helper), line)
        self.equal_length(self.line_segment(center, helper), self.line_segment(center, self.point2d(radius_point_id)))
        # Both sides of the circle are on the centre's side of the line while the line does not cut it: the value is signed alike.
        return self.point_line_distance(helper, line, side_sign * abs(value))

    def foot_on_line(self, line_point_id: str, point_id: str, line_handle: int) -> int:
        """`point_id` level with `line_point_id` along the line `line_handle`: zero projected distance between them, so `point_id` lies on the
        perpendicular to the line through `line_point_id` (a linked offset's free Line end at the foot of its source end, W1)."""
        return self._system.addPointsProjectDistance(
            0.0, self.point2d(line_point_id), self.point2d(point_id), line_handle, group=_SOLVE_GROUP
        )

    def concentric_radius_offset(self, center_id: str, source_rim_id: str, offset_rim_id: str, value: float) -> int:
        """`r(offset) = r(source) + value` for two circles about one centre Point (a linked offset's Arc / Circle, W1), `value` signed. A
        solver-only point H on the ray from the centre through the offset rim Point, at the source's radius (point on line + equal length,
        two equations for its two unknowns), then the signed distance from H to the offset rim along that ray (`addPointsProjectDistance`,
        which solves `proj(rim - H) = -v`). H is seeded on the rim's side of the centre, the solution there."""
        cx, cy = self.seed_xy(center_id)
        sx, sy = self.seed_xy(source_rim_id)
        ox, oy = self.seed_xy(offset_rim_id)
        source_radius = math.hypot(sx - cx, sy - cy)
        length = math.hypot(ox - cx, oy - cy)
        ux, uy = ((ox - cx) / length, (oy - cy) / length) if length > 1e-12 else (1.0, 0.0)
        helper = self.ephemeral_point2d_at(cx + source_radius * ux, cy + source_radius * uy)
        center = self.point2d(center_id)
        rim = self.point2d(offset_rim_id)
        ray = self.line_segment(center, rim)
        self.point_on_line(helper, ray)
        self.equal_length(self.line_segment(center, helper), self.line_segment(center, self.point2d(source_rim_id)))
        return self._system.addPointsProjectDistance(-value, helper, rim, ray, group=_SOLVE_GROUP)

    def equal_line_arc_length(self, arc_handle: int, length: float) -> int:
        helper = self._system.addLineSegment(
            self._fixed_ref_point(0.0, 0.0), self._fixed_ref_point(length, 0.0), group=_FIXED_GROUP
        )
        return self._system.addEqualLineArcLength(helper, arc_handle, wrkpln=self._workplane, group=_SOLVE_GROUP)

    def where_dragged(self, point_handle: int) -> int:
        return self._system.addWhereDragged(point_handle, wrkpln=self._workplane, group=_SOLVE_GROUP)

    def fix_point(self, point_id: str) -> int | None:
        if point_id in self._origin_point_ids or point_id in self._anchor_point_ids or point_id in self._fixed_point_ids:
            return None
        self._fixed_point_ids.add(point_id)
        return self.where_dragged(self.point2d(point_id))

    def solved_point_ids(self) -> list[str]:
        return list(self._point_handles)

    def handle_for_point(self, point_id: str) -> int:
        return self._point_handles[point_id]


def solve_sketch(
    sketch: Sketch, anchor_point_ids: frozenset[str] = frozenset(), *, freedom: bool = True, find_failed: bool = True
) -> SolveResult:
    """Build the py-slvs problem for `sketch`'s Points + Constraints, solve
    it, and write the resulting positions back onto `sketch.points` (best
    effort even when it doesn't fully converge). Does not mutate
    `sketch.constraints`.

    `anchor_point_ids` - drag-solve semantics: any Point id in this set
    holds exactly the x/y it already had (its position going into this
    solve, e.g. wherever the client just PATCHed it to mid-drag) rather
    than being free for the solver to move - see `_PySlvsBuilder`'s own
    doc comment for the fixed-group mechanism. Empty (the default)
    reproduces the previous behaviour exactly: nothing pinned beyond the
    sketch's own origin.

    If pinning those anchors leaves the system unable to converge (e.g. the
    dragged Point is Coincident with the fixed origin, or with another
    anchored Point - two fixed positions that a Constraint demands be
    equal, but aren't), the explicit Constraint wins: this retries once
    with no anchors at all and returns *that* result instead. Without this,
    the anchored attempt's non-convergence still writes back the anchored
    (dropped) position unchanged - since a Point pinned into the fixed
    group is never touched by the solve regardless of whether it
    converges - which looks like the drag "worked" until some unrelated
    later solve (with no anchor) finally pulls the Point back to satisfy
    the Constraint. Retrying immediately here gives the same end state
    without the confusing delay.

    Sketcher-roadmap Phase 4.3 v1: every id in `sketch.external_references`
    (a Point tracking a Body vertex from outside this Sketch) is pinned
    exactly like the origin already is, on *both* attempts - unlike
    `anchor_point_ids`, an external reference is never dropped on retry,
    since it represents fixed real-world geometry this Sketch has no
    business moving under any circumstance. This Sketch has no OCCT/Part
    access to *refresh* those positions from the Body's current topology
    (see `app.document.create_plane.refresh_external_references` for that
    half) - this only ever pins whatever `(x, y)` the Point already holds.

    On-device feedback ("converted edges... the converted entities should
    be projected onto the sketch plane and locked at that projection
    point"): a converted Arc/Circle's own centre (which OCCT gives no live
    vertex to track as an `external_references` entry) is pinned via a real
    `FixedConstraint` instead (see `app.document.router.convert_body_edge`)
    - that pins itself directly through `FixedConstraint.add_to_solver`
    (SolverBuilder.where_dragged), so unlike `external_references` it needs
    no entry in `locked_point_ids` here at all to stay immobile on both
    solve attempts.

    `freedom` (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, part 1):
    on a converged solve, `freedom.analyse_freedom` replaces `dof` with the
    exact count and fills `free_point_ids` / `dof_is_lower_bound` (see
    `SolveResult`). It costs one extra solve with py-slvs's free-parameter
    test (plan part 6), or a few when the analysis falls back to its
    probes, so a caller that only
    needs the positions (the throttled mid-drag solve) passes False and
    gets `free_point_ids` None. A solve that did not converge gets no
    analysis: every unpinned Point is reported free.

    `find_failed` False: a solve that is not converged gets no
    `solver_reported_failed_constraint_ids` (none of py-slvs's "which
    constraint to remove" search, the slow part of such a solve: 136 ms of
    141 on 25 rectangles), for a caller that reads only whether it
    converged (`redundancy.check_redundancy`, plan part 6).
    """

    locked_point_ids = frozenset(sketch.external_references)
    # A linked offset's smooth corners (W1) are a property of where its sources are, which a solve can change: two Lines in line by chance
    # pulled apart, an L dragged into line. They are measured again where the solve left the Points (not where they start: positions moved
    # before a solve, a reseeded radius say, are not a solution and can read a held tangent as broken). A change means the solve stated the
    # wrong equations at that corner (a converged one), or failed on them (a crossing stated at a touch is singular), so it is solved once
    # more from the same start with the corners as they now are. The second result is kept if it converges or the first did not; otherwise
    # the first one's positions, corners and result are put back. The second solve's own corners are not measured again (a corner flipping
    # back and forth would never settle): the group keeps the set the kept solve was made with. The cost: a sketch already in conflict pays
    # a second solve when the corners differ where its failed solve left them.
    start = {point_id: (point.x, point.y) for point_id, point in sketch.points.items()}
    result = _solve_sketch_anchored(sketch, anchor_point_ids, locked_point_ids, find_failed)
    corners_solved = sketch.offset_groups
    if sketch.remeasure_offset_corners():
        first = (result, {point_id: (point.x, point.y) for point_id, point in sketch.points.items()})
        _restore_positions(sketch, start)
        result = _solve_sketch_anchored(sketch, anchor_point_ids, locked_point_ids, find_failed)
        if first[0].converged and not result.converged:
            result, positions = first
            _restore_positions(sketch, positions)
            sketch.offset_groups = corners_solved
    if result.converged:
        _fix_circle_cardinal_point_signs(sketch)
    if freedom:
        # Imported here: `freedom` builds its probe systems with this module's `_build_system`.
        from app.sketch.freedom import analyse_freedom, unpinned_point_ids

        if result.converged:
            analysis = analyse_freedom(sketch)
            result.dof = analysis.dof
            result.dof_is_lower_bound = analysis.dof_is_lower_bound
            result.free_point_ids = sorted(analysis.free_point_ids)
        else:
            result.free_point_ids = sorted(unpinned_point_ids(sketch))
    return result


def _solve_sketch_anchored(
    sketch: Sketch, anchor_point_ids: frozenset[str], locked_point_ids: frozenset[str], find_failed: bool
) -> SolveResult:
    """`solve_sketch`'s solve: with the anchors, then without them (the locked Points always held) if that did not converge."""
    result = _solve_sketch_once(sketch, anchor_point_ids | locked_point_ids, find_failed=find_failed)
    if anchor_point_ids and not result.converged:
        result = _solve_sketch_once(sketch, locked_point_ids, find_failed=find_failed)
    return result


def _restore_positions(sketch: Sketch, positions: dict[str, tuple[float, float]]) -> None:
    for point_id, (x, y) in positions.items():
        sketch.points[point_id].x, sketch.points[point_id].y = x, y


def _fix_circle_cardinal_point_signs(sketch: Sketch) -> None:
    """Corrects a Circle's four cardinal Points (see `Circle.
    cardinal_point_ids`'s own doc comment) back onto their own designated
    side of centre, if this solve flipped one to its mirror position.

    Each cardinal Point is solver-pinned by an `EqualRadiusConstraint`
    (radius) plus a zero-value `DistanceConstraint` (same X or Y as
    centre) - together those admit *two* valid positions (e.g. "same X,
    radius away" is satisfied by both North and South). At this *zero*
    value, `addPointsProjectDistance` gives no way to rule the wrong one
    out at the constraint level - confirmed empirically: neither a
    negative `value` nor swapping the two Point arguments changes which
    side it converges to, since `-0.0 == 0.0` either way. (This is
    specific to the zero-value case here - for a *nonzero* value the same
    primitive is fully signed and deterministic, see `_PySlvsBuilder.
    _project_distance`'s own doc comment for the unrelated bug that
    surfaced there.) In practice this means a large jump in
    centre's position (typing new coordinates, or a big/fast drag) can
    converge to the mirrored solution instead of the nearer, correct one -
    Newton's method just finds *a* valid position close to the previous
    one, and "close" stops meaning "on the right side" once centre has
    moved far enough. Since both solutions are exact mirror images of each
    other through centre (this is a discrete 2-fold ambiguity, not a
    partial/approximate error), the fix is a cheap direct reflection
    rather than a re-solve: whichever coordinate the flipped Point's own
    constraint left unconstrained (X for North/South, Y for East/West) is
    checked against its expected sign relative to centre, and mirrored
    through centre if it's backwards.
    """
    for circle in sketch.circles():
        if len(circle.cardinal_point_ids) != 4:
            continue
        center = sketch.points.get(circle.center_point_id)
        if center is None:
            continue
        north_id, east_id, south_id, west_id = circle.cardinal_point_ids
        for point_id, expect_positive, axis in (
            (north_id, True, "y"),
            (east_id, True, "x"),
            (south_id, False, "y"),
            (west_id, False, "x"),
        ):
            point = sketch.points.get(point_id)
            if point is None:
                continue
            actual = point.y - center.y if axis == "y" else point.x - center.x
            is_positive = actual > 0
            if is_positive != expect_positive and actual != 0:
                point.x = 2 * center.x - point.x
                point.y = 2 * center.y - point.y


def _independent_constraint_groups(points_by_constraint: dict[str, set[str]]) -> list[list[str]]:
    """The constraints sent to py-slvs, split into groups that share no free Point (union-find over the Points each one touched,
    see `_PySlvsBuilder.record_points`). Constraints in different groups move disjoint parameters, so neither group can make
    the other fail. Each group keeps the constraints' own order."""
    parent: dict[str, str] = {}

    def find(key: str) -> str:
        while parent[key] != key:
            parent[key] = parent[parent[key]]
            key = parent[key]
        return key

    for constraint_id, point_ids in points_by_constraint.items():
        parent.setdefault(constraint_id, constraint_id)
        for point_id in point_ids:
            node = "p:" + point_id
            parent.setdefault(node, node)
            parent[find(constraint_id)] = find(node)

    groups: dict[str, list[str]] = {}
    for constraint_id in points_by_constraint:
        groups.setdefault(find(constraint_id), []).append(constraint_id)
    return list(groups.values())


def _failed_ids_in_conflicting_groups(
    sketch: Sketch,
    anchor_point_ids: frozenset[str],
    failed_ids: list[str],
    points_by_constraint: dict[str, set[str]],
    start_positions: dict[str, tuple[float, float]],
    pinned_constraint_ids: frozenset[str] = frozenset(),
) -> list[str]:
    """py-slvs's own failed list, narrowed to the groups (see `_independent_constraint_groups`) that cannot be solved on their own.

    Why: both apps keep a constraint made on a sketch that is already not converged (a conflict the user kept) unless this
    list names it (VR `SketchSession._taken_back`, the flat app's take-back). py-slvs's raw list is not reliable for that:
    on arm64 (the Pi 5 server) it named a Horizontal on a line with no connection to a kept 10-vs-12 distance conflict, so
    every new constraint anywhere in the sketch would be taken back (DIDSA-CAD PR #386,
    `tests/test_sketch_solver_answers.py`). Here each group holding a named constraint is re-solved alone, from the same
    starting positions and with the same rules (`_solve_sketch_once`, without this narrowing), and only the named
    constraints of groups that still do not converge are kept. Never narrows to nothing: if every group solves alone, py-slvs's
    list is returned unchanged."""
    groups = _independent_constraint_groups(points_by_constraint)
    if len(groups) < 2:
        return failed_ids
    group_of = {constraint_id: index for index, group in enumerate(groups) for constraint_id in group}
    # Constraints py-slvs never saw (provisional dimensions, those an arc entity already states) add no equations; every
    # re-solve keeps them so that the rules reading them see the same sketch. Not those left out because every Point they name is
    # pinned (`pinned_constraint_ids`): they are checked on their own, and one that does not hold is named whatever the groups do.
    unsent = {
        constraint_id
        for constraint_id in sketch.constraints
        if constraint_id not in points_by_constraint and constraint_id not in pinned_constraint_ids
    }

    conflicting: set[int] = set()
    for index in sorted({group_of[c] for c in failed_ids if c in group_of}):
        members = set(groups[index]) | unsent
        scratch = copy.copy(sketch)
        scratch.points = {}
        for point_id, point in sketch.points.items():
            scratch_point = copy.copy(point)
            scratch_point.x, scratch_point.y = start_positions[point_id]
            scratch.points[point_id] = scratch_point
        scratch.constraints = {c: constraint for c, constraint in sketch.constraints.items() if c in members}
        scratch.offset_groups = {g: group for g, group in sketch.offset_groups.items() if g in members}
        if not _solve_sketch_once(scratch, anchor_point_ids, narrow_failed=False, find_failed=False).converged:
            conflicting.add(index)

    narrowed = [c for c in failed_ids if group_of.get(c) in conflicting]
    return narrowed or failed_ids


def _build_system(
    sketch: Sketch, points: dict[str, Point], anchor_point_ids: frozenset[str]
) -> tuple["slvs.System", _PySlvsBuilder, dict[int, str], dict[str, set[str]]]:
    """A py-slvs system for `sketch`'s solver constraints (`_solver_constraints`), every Point seeded from `points` (the sketch's own,
    or scratch copies: the builder only reads them). Pinned: the origin and `anchor_point_ids`. Returns the system, its builder, the
    constraint id of each constraint handle, and the free Points each constraint touched (`_PySlvsBuilder.record_points`).

    A constraint whose every Point is pinned (`pinned_point_ids`: the origin, `anchor_point_ids`, Fixed Points) is left out
    (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, 4e): with no unknown to act on, its equations are rows of zeros, which
    py-slvs reports as a redundant system (result_code 5) every time, whether the constraint holds or not. Its id goes to
    `builder.pinned_constraint_ids`; `constraints_not_holding` checks it on the pinned positions instead."""
    system, workplane = _new_system()
    builder = _PySlvsBuilder(
        system,
        workplane,
        points,
        origin_point_ids=sketch.origin_geometry_point_ids,
        anchor_point_ids=anchor_point_ids,
    )

    constraint_id_by_handle: dict[int, str] = {}
    points_by_constraint: dict[str, set[str]] = {}
    pinned = pinned_point_ids(sketch, anchor_point_ids)
    # A provisional dimension is not yet confirmed by the user and contributes zero DOF-removal, exactly as if it didn't exist, until
    # confirmed (see DistanceConstraint.provisional's own doc comment); see `_solver_constraints` for the other ones left out.
    for constraint in _solver_constraints(sketch):
        if not isinstance(constraint, FixedConstraint) and all(point_id in pinned for point_id in constraint.point_ids()):
            # A linked offset group too: nothing of it can move, and it is checked where the pins hold it like any other.
            builder.pinned_constraint_ids.append(constraint.id)
            continue
        builder.record_points()
        handle = constraint.add_to_solver(builder)
        points_by_constraint[constraint.id] = builder.recorded_points()
        if handle is not None:  # a FixedConstraint all of whose Points something else already holds adds nothing
            constraint_id_by_handle[handle] = constraint.id

    # Register every Point - not just ones a Constraint happens to
    # reference - so its free parameters are counted toward `dof`.
    # `point2d` is idempotent (a no-op for a Point already registered by a
    # Constraint above), and the Sketch's own origin Point is still pinned
    # into the fixed group exactly as before (see _PySlvsBuilder.point2d).
    for point_id in sketch.points:
        builder.point2d(point_id)
    return system, builder, constraint_id_by_handle, points_by_constraint


def _new_system() -> tuple["slvs.System", int]:
    """An empty py-slvs system with the sketch's fixed workplane (group 1): the system and the workplane handle."""
    system = slvs.System()
    # The "V" suffix matters: addPoint3d (no V) takes existing param
    # *handles*, not raw coordinate values - passing literal 0/0/0 there
    # silently wires the origin to invalid param handle 0, which only
    # surfaces once a constraint dereferences a point's absolute (rather
    # than workplane-relative) position, e.g. AngleConstraint.
    origin = system.addPoint3dV(0, 0, 0, group=_FIXED_GROUP)
    normal = system.addNormal3dV(1, 0, 0, 0, group=_FIXED_GROUP)
    workplane = system.addWorkplane(origin, normal, group=_FIXED_GROUP)
    return system, workplane


def pinned_point_ids(sketch: Sketch, anchor_point_ids: frozenset[str] = frozenset()) -> frozenset[str]:
    """The Points a solve with these anchors cannot move: the origin and the axis Lines' tips, `anchor_point_ids` (the solve passes the external references
    among them) and every Point of a FixedConstraint the solve sends."""
    pinned = set(anchor_point_ids)
    pinned.update(sketch.origin_geometry_point_ids)
    for constraint in sketch.constraints.values():
        if isinstance(constraint, FixedConstraint):
            pinned.update(constraint.fixed_point_ids)
    return frozenset(pinned)


def constraints_not_holding(sketch: Sketch, constraint_ids: list[str]) -> list[str]:
    """Which of `constraint_ids` do not hold where `sketch`'s Points are: those `_build_system` left out because every Point they name
    is pinned (checked where the pins are), and the constraint 4a refuses by rank (`redundancy.check_redundancy`: it must hold where the
    sketch already is). Each is measured by py-slvs itself rather than by a residual formula of our own (one per constraint type would be
    a second set of equations to keep in step): the constraint alone, every Point it names free and starting where it is, is solved,
    and it holds when that solve settles (py-slvs's own convergence test, result 0, or 4 / 5 for a constraint that is degenerate on its
    own, such as a zero distance between coincident Points) with no Point moving further than 1e-4 of the diagonal of the constraint's
    own Points, and never less than `_HOLDS_FLOOR_MM`. The solve's step is the shortest one onto the constraint, so the distance moved is
    how far the geometry is from satisfying it, in millimetres whatever the constraint's type; scaled to the constraint's own size, not
    the sketch's, an angle between two short lines in a large sketch is judged as tightly (about 1e-2 degrees on a 10 mm line) as
    anywhere else. The floor keeps a constraint between Points that agree only to an earlier solve's convergence (a Coincident between
    two Fixed Points that solve made coincident) from reading as violated."""
    if not constraint_ids:
        return []
    violated = []
    for constraint_id in constraint_ids:
        # A linked offset group's id (W1) names no stored constraint: its solver form is built from the record.
        group = sketch.offset_groups.get(constraint_id)
        form = OffsetGroupSolverForm(sketch, group) if group is not None else _solver_form(sketch, sketch.constraints[constraint_id])
        own_points = [sketch.points[point_id] for point_id in form.point_ids() if point_id in sketch.points]
        xs = [point.x for point in own_points]
        ys = [point.y for point in own_points]
        diagonal = math.hypot(max(xs) - min(xs), max(ys) - min(ys)) if own_points else 0.0
        tolerance = max(diagonal * _RESIDUAL_TOLERANCE, _HOLDS_FLOOR_MM)
        system, workplane = _new_system()
        builder = _PySlvsBuilder(system, workplane, sketch.points)
        form.add_to_solver(builder)
        code = system.solve(group=_SOLVE_GROUP, reportFailed=False)
        solved = read_solved_positions(system, builder)
        holds = code in (0, 4, 5) and all(
            math.isfinite(x)
            and math.isfinite(y)
            and math.hypot(x - sketch.points[point_id].x, y - sketch.points[point_id].y) <= tolerance
            for point_id, (x, y) in solved.items()
        )
        if not holds:
            violated.append(constraint_id)
    return violated


def read_solved_positions(system: "slvs.System", builder: _PySlvsBuilder) -> dict[str, tuple[float, float]]:
    """Every sketch Point's (x, y) as `system` now holds it."""
    positions = {}
    for point_id in builder.solved_point_ids():
        handle = builder.handle_for_point(point_id)
        positions[point_id] = (
            system.getParam(system.getEntityParam(handle, 0)).val,
            system.getParam(system.getEntityParam(handle, 1)).val,
        )
    return positions


def solve_is_accepted(sketch: Sketch, result_code: int) -> bool:
    """Whether a solve whose positions are already written to `sketch.points` counts as converged: `result_code` 0 (py-slvs solved a
    full-rank system), every Point finite and every measured dimension holding. `_solve_sketch_once` and `freedom.analyse_freedom`'s
    probes both decide by this, so a probe is never trusted on a looser rule than the solve it measures.

    A redundant answer (4 / 5) is not converged (DOF plan part 4, the deletion step): every shape tool makes an independent set (4d),
    a constraint between pinned Points is checked outside the system (4e) and the create route refuses an implied one (4a), so a
    redundant system is a bug in whatever made the constraint, and py-slvs's DOF is exact only at code 0. The residual check, the
    Slot and Ellipse overrides and their type allowlists that used to accept 4 / 5 (and some 1) are gone with it.

    A Point that is not finite is never a solution (py-slvs can answer 0 with NaN positions on a degenerate system)."""
    if result_code != 0:
        return False
    if not all(math.isfinite(point.x) and math.isfinite(point.y) for point in sketch.points.values()):
        return False
    return _measured_dimensions_hold(sketch)


def _solve_sketch_once(
    sketch: Sketch, anchor_point_ids: frozenset[str], *, narrow_failed: bool = True, find_failed: bool = True
) -> SolveResult:
    """One py-slvs solve attempt - see `solve_sketch` for the retry-without-
    anchors fallback built on top of this.

    Always builds and solves the system - including every Point, even ones
    no Constraint references - rather than skipping straight to a canned
    "nothing to solve" result whenever `sketch.constraints` is empty. It
    used to skip (hardcoding `dof=0`), which was harmless before `dof` had
    any UI meaning, but is wrong once it does (see Bug-fix round item: the
    sketcher's "fully constrained" indicator/line colouring): a sketch with
    free, unconstrained geometry and zero Constraints is exactly the
    opposite of fully constrained, and must report a nonzero `dof`
    (verified directly against the installed py-slvs wheel - solving an
    otherwise-empty constraint set is safe and reports the correct free
    parameter count, not an error).
    """

    # Where every Point starts, for the diagnostic re-solve and `_failed_ids_in_conflicting_groups` (the solve below writes its
    # result over them).
    start_positions = {point_id: (point.x, point.y) for point_id, point in sketch.points.items()}
    system, builder, constraint_id_by_handle, points_by_constraint = _build_system(sketch, sketch.points, anchor_point_ids)

    # `reportFailed=False`: with it True, py-slvs runs SolveSpace's "which constraint to remove" search (one rank test per
    # constraint) on every redundant system, and this app's sketches are redundant all the time (plan
    # docs/bug-report-2026-12-03-sketch-dof-plan.md, part 1a: 2,087 ms against 15 ms on 25 dimensioned rectangles, same result
    # code). The failed list is only read when the solve is not converged, so it comes from a second solve on that path (below).
    result_code = system.solve(group=_SOLVE_GROUP, reportFailed=False)

    # Positions are written back whether or not the solve converged (best effort, as always): `solve_is_accepted` checks the
    # measured dimensions on them, and a caller that takes the solve back restores its own copy.
    for point_id in builder.solved_point_ids():
        handle = builder.handle_for_point(point_id)
        u_param = system.getEntityParam(handle, 0)
        v_param = system.getEntityParam(handle, 1)
        point = sketch.points[point_id]
        point.x = system.getParam(u_param).val
        point.y = system.getParam(v_param).val

    system_accepted = solve_is_accepted(sketch, result_code)
    # The constraints left out of the system because every Point they name is pinned (plan 4e): one that does not hold where the
    # pins are is a conflict like any other, named in the failed list below.
    pinned_violations = constraints_not_holding(sketch, builder.pinned_constraint_ids)
    converged = system_accepted and not pinned_violations

    # `system.Dof` is exact only when the system has no redundant equation (`result_code` 0): SolveSpace counts it after its rank
    # test passes. On a redundant system it is parameters minus equations, a lower bound (a redundant equation takes away a degree of
    # freedom it does not really remove: a Slot read 0 with 3 left). `solve_sketch` replaces it with `freedom.analyse_freedom`'s
    # exact count unless the caller opts out; this raw value is what is left on the opt-out and on a solve that did not converge.
    # (The provisional floor and `_has_free_motion` that used to patch it here went with part 1 of the plan: the analysis leaves
    # provisional dimensions out exactly as the solve does, so a radius nothing else fixes is free and one an Equal Radius fixes is
    # not.)
    dof = system.Dof

    # py-slvs's failed list, only for a solve the system did not accept: the clients
    # (`SketchController.backendFlaggedOverConstrainedPointIds`, VR's red) trust it to redden Points without a `converged` check
    # of their own, so nothing is named once the solve converged. A pinned constraint that does not hold (4e) is named too.
    #
    # It comes from a second solve, made only on that path (plan part 1a): the same system rebuilt from the same starting positions,
    # solved with `reportFailed=True`. Same Newton from the same start, so it ends where the first one did; its positions are not
    # written back (the first solve's already are), only `system.Failed` is read from it.
    solver_reported_failed_constraint_ids: list[str] = []
    if not system_accepted and find_failed:
        start_points = {point_id: Point(id=point_id, x=x, y=y) for point_id, (x, y) in start_positions.items()}
        diagnostic, _, diagnostic_ids_by_handle, _ = _build_system(sketch, start_points, anchor_point_ids)
        diagnostic.solve(group=_SOLVE_GROUP, reportFailed=True)
        solver_reported_failed_constraint_ids = [
            diagnostic_ids_by_handle[handle] for handle in diagnostic.Failed if handle in diagnostic_ids_by_handle
        ]
    if solver_reported_failed_constraint_ids and narrow_failed:
        solver_reported_failed_constraint_ids = _failed_ids_in_conflicting_groups(
            sketch,
            anchor_point_ids,
            solver_reported_failed_constraint_ids,
            points_by_constraint,
            start_positions,
            frozenset(builder.pinned_constraint_ids),
        )
    if find_failed:
        solver_reported_failed_constraint_ids += pinned_violations

    blamed_constraint_ids: list[str] = []
    if not converged:
        # The newest constraint, or (a sketch whose only equations are linked offset groups) the newest group.
        newest_ids = list(sketch.constraints) or [group.id for group in sketch.live_offset_groups()]
        blamed_constraint_ids = newest_ids[-1:]

    if not sketch.constraints and not sketch.live_offset_groups():
        detail = "No constraints to solve."
    elif converged:
        detail = "Solve converged."
    else:
        detail = (
            "Solve did not fully converge. blamed_constraint_ids names the "
            "most-recently-added constraint by convention only - it is not "
            "a diagnosed root cause. py-slvs's own failed-constraint report "
            "(solver_reported_failed_constraint_ids) tends to list every "
            "constraint in an inconsistent system rather than a single "
            "culprit, which is why it isn't used for blame."
        )

    return SolveResult(
        converged=converged,
        dof=dof,
        result_code=result_code,
        blamed_constraint_ids=blamed_constraint_ids,
        solver_reported_failed_constraint_ids=solver_reported_failed_constraint_ids,
        detail=detail,
        # A lower bound unless py-slvs certified a full-rank system (code 0) that converged with no drag anchor pinned: anchors take
        # away freedom the sketch itself does not (an anchor on a Point the sketch already pins, the origin, an external reference
        # or a Fixed Point, takes nothing, so it does not count), and a solve that did not converge (a measured dimension can fail at
        # code 0) has no meaningful count.
        dof_is_lower_bound=result_code != 0 or not converged or any(
            point_id not in sketch.origin_geometry_point_ids and not sketch.is_point_locked(point_id) for point_id in anchor_point_ids
        ),
    )
